import Foundation
import Observation

@MainActor @Observable
public final class BuildManager {
    public private(set) var records: [BuildRecord]
    public private(set) var lastError = ""
    public let store: ProjectStore
    public let client: XcodeClient
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var logs: [String: ActivityLog] = [:]
    @ObservationIgnored private var leases: [String: SlotLease] = [:]
    @ObservationIgnored private var phaseObservers: [String: @MainActor (BuildRecord) -> Void] = [:]
    /// Activities this process started. Saving the history keeps other processes' activities as they are on disk.
    @ObservationIgnored private var owned: Set<String> = []
    /// Reports whether the settings read for this run include saved overrides from any window.
    @ObservationIgnored public var onLaunchSettings: (@MainActor (_ scheme: String, _ hasOverrides: Bool) -> Void)?
    /// Awaited before a run launches its app, such as to start streaming the app's unified log so it misses no
    /// startup messages.
    @ObservationIgnored public var beforeLaunch: (@MainActor (BuildRecord) async -> Void)?
    /// Destinations nothing may start on, such as a simulator being erased, by ID, with the reason to give.
    @ObservationIgnored public var unavailable: [String: String] = [:]
    public init(store: ProjectStore, client: XcodeClient = XcodeClient()) throws {
        self.store = store
        self.client = client
        records = try store.load()
    }
    public var active: Bool { !tasks.isEmpty }
    public func log(_ id: String) -> ActivityLog? { logs[id] }
    /// Returns when the activity has finished, or at once if it isn't running in this process.
    public func wait(_ id: String) async { await tasks[id]?.value }
    public typealias Debugger = @MainActor @Sendable (pid_t) async throws -> Void

    /// Starts an activity and returns its ID.
    ///
    /// - Parameters:
    ///   - debugger: Launch paused and hand the process ID to the terminal debugger before the app runs.
    ///   - console: Receives the app's console output during a run, as it arrives. A Mac app then runs attached
    ///     to lazyxcode, so stopping the activity quits it, rather than opening on its own.
    ///   - onTests: Receives the test cases read from the retained result bundle, if available.
    ///   - onPhase: Called after each phase change of this activity, including the last.
    ///   - configuration: The build configuration. Nil uses the scheme's default.
    ///   - requester: Who started the activity from outside the TUI, such as `cli`.
    ///   - launch: One-run additions to the selected scheme’s launch settings.
    ///   - reusing: For a run, an app an earlier activity built, to launch without building it again.
    ///   - archive: For an export, the archive to export.
    ///   - exportOptions: For an export, how to export it.
    public func start(
        container: Container, scheme: String, configuration: String? = nil, destination: Destination,
        operation: Operation, targets: [String] = [], scope: String = "All tests", coverage: Bool = true,
        repetition: TestRepetition? = nil, sanitizers: Sanitizers = Sanitizers(), requester: String? = nil,
        launch: LaunchOptions? = nil,
        reusing: (app: BuiltApp, kind: Reuse)? = nil,
        archive: String? = nil, exportOptions: ExportOptions? = nil,
        debugger: Debugger? = nil,
        console: (@Sendable (Data) -> Void)? = nil, onTests: (@MainActor ([TestCase]) -> Void)? = nil,
        onPhase: (@MainActor (BuildRecord) -> Void)? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        if let reason = unavailable[destination.id] { throw AppError(reason) }
        var options = LaunchOptions()
        if operation == .run {
            let settings = try store.launchSettings(for: scheme, client: client)
            onLaunchSettings?(scheme, settings.hasOverrides)
            options = settings.options
            if let launch {
                options.arguments += launch.arguments
                options.environment.merge(launch.environment) { _, value in value }
            }
        }
        // Reject unsupported debugger requests before stopping any run we own.
        guard debugger == nil || destination.isSimulator || destination.isMac else {
            throw AppError(XcodeClient.deviceDebuggingUnavailable)
        }
        // An export builds nothing, so it neither waits for nor holds up builds of its scheme and destination.
        let exporting = operation == .export
        // Activities of other lazyxcode processes use their own DerivedData slots and are never waited for.
        while !exporting,
            let existing = records.first(where: {
                $0.scheme == scheme && $0.simulator.id == destination.id && $0.phase.active && owned.contains($0.id)
                    && $0.operation != .export
            })
        {
            guard existing.phase == .running, let task = tasks[existing.id] else {
                throw AppError("An activity is already using this scheme and destination")
            }
            task.cancel()
            await task.value
            try Task.checkCancellation()
        }
        // Checked again, since the destination may have become unavailable while an earlier activity stopped.
        if let reason = unavailable[destination.id] { throw AppError(reason) }
        // Nor does an export use DerivedData, so a build at the same time needn't copy it to another slot.
        let lease =
            exporting
            ? nil
            : try leaseForActivity(
                operation, scheme: scheme, configuration: configuration, destination: destination, reusing: reusing)
        let id = UUID().uuidString
        var record = BuildRecord(
            id: id, container: container, scheme: scheme, destination: destination,
            operation: operation, derivedData: reusing?.app.derivedData ?? lease?.url.path ?? "",
            logPath: store.logURL(id: id).path)
        record.requester = requester
        record.configuration = configuration
        if let reusing, operation == .run {
            record.product = reusing.app.product
            record.reuse = reusing.kind
        } else if sanitizers != Sanitizers(), operation != .analyze, operation.packageTitle == nil,
            operation != .archive, operation != .export
        {
            // An archive is for distribution, so it is never sanitized.
            record.sanitizers = sanitizers
        }
        let log: ActivityLog
        var notes: [String] = []
        do {
            if operation == .archive {
                record.archivePath = store.archiveURL(scheme: scheme, date: record.startedAt, id: id).path
            }
            if exporting {
                guard let archive, let exportOptions else { throw AppError("Choose an archive and how to export it") }
                let directory = try store.resultDirectory(id: id)
                let plist = directory.appendingPathComponent("ExportOptions.plist")
                notes = try exportOptions.write(to: plist)
                record.archivePath = archive
                record.export = ExportDetails(
                    options: exportOptions.title, optionsPath: plist.path,
                    directory: directory.appendingPathComponent("Export").path)
            }
            if operation == .test || operation == .discoverTests {
                let directory = try store.resultDirectory(id: id)
                record.testScope = scope
                record.testTargets = targets
                record.coverage = coverage
                record.repetition = repetition
                if operation == .test {
                    record.resultBundlePath = directory.appendingPathComponent("TestResults.xcresult").path
                } else {
                    record.enumerationPath = directory.appendingPathComponent("tests.json").path
                }
            } else if operation == .analyze {
                let directory = try store.resultDirectory(id: id)
                record.resultBundlePath = directory.appendingPathComponent("Analysis.xcresult").path
            }
            log = try ActivityLog(url: store.logURL(id: id))
            owned.insert(id)
            records = try store.save([record] + records, owned: owned)
        } catch {
            owned.remove(id)
            lease?.release()
            throw error
        }
        for note in notes { log.append(Data("[lazyxcode] \(note)\n".utf8)) }
        logs[id] = log
        leases[id] = lease
        phaseObservers[id] = onPhase
        tasks[id] = Task {
            await self.execute(
                record, log: log, options: options, console: console, debugger: debugger, onTests: onTests)
        }
        return id
    }
    private func leaseForActivity(
        _ operation: Operation, scheme: String, configuration: String?, destination: Destination,
        reusing: (app: BuiltApp, kind: Reuse)?
    ) throws -> SlotLease? {
        let packages = operation.packageTitle != nil
        guard
            !records.contains(where: {
                $0.phase.active && (packages || $0.operation?.packageTitle != nil) && owned.contains($0.id)
            })
        else {
            throw AppError("Wait for the active project activity to finish before managing packages or building.")
        }
        let lease =
            try reusing.map {
                try leaseReused(
                    $0.app, kind: $0.kind, scheme: scheme, configuration: configuration, destination: destination)
            }
            ?? store.leaseDerivedData()
        // Package actions must use the primary build slot's SourcePackages checkout.
        if packages {
            guard reusing == nil, let lease, lease.url.path == store.derivedData(slot: 0).path,
                Store.contains(lease.url, in: store.cache)
            else {
                lease?.release()
                throw AppError("The project's package checkout is in use.")
            }
        }
        return lease
    }
    private func execute(
        _ record: BuildRecord, log: ActivityLog, options: LaunchOptions, console: (@Sendable (Data) -> Void)?,
        debugger: Debugger?,
        onTests: (@MainActor ([TestCase]) -> Void)?
    ) async {
        defer {
            tasks[record.id] = nil
            logs[record.id] = nil
            phaseObservers[record.id] = nil
            leases.removeValue(forKey: record.id)?.release()
            trimHistory()
        }
        var crash: CrashSummary?
        activity: do {
            try Task.checkCancellation()
            if record.operation?.packageTitle != nil {
                setPhase(record.id, .resolving)
                let summary = try await client.resolvePackages(record, log: log)
                log.append(Data("\n\(summary)\n".utf8))
                if let index = records.firstIndex(where: { $0.id == record.id }) {
                    records[index].packageSummary = summary
                }
                setPhase(record.id, .succeeded)
                break activity
            }
            if (record.operation == .test || record.operation == .discoverTests) && record.simulator.isSimulator {
                setPhase(record.id, .booting)
                try await client.boot(record.simulator)
            }
            if record.reuse == nil {
                setPhase(
                    record.id, record.operation == .test || record.operation == .discoverTests ? .testing : .building)
                if record.operation == .analyze {
                    let derivedData = record.derivedDataKey
                    await Task.detached { XcodeClient.removeAnalyzerResults(in: derivedData) }.value
                }
                if record.operation == .export {
                    let file = try await client.export(record, log: log)
                    if let index = records.firstIndex(where: { $0.id == record.id }) {
                        records[index].export?.file = file
                    }
                } else {
                    try await client.build(record, log: log)
                }
            }
            if record.operation == .archive, let path = record.archivePath {
                do {
                    try store.recordArchive(
                        path: path, scheme: record.scheme, destination: record.simulator, createdAt: record.startedAt)
                } catch { lastError = "Could not add the archive to the list: \(error.localizedDescription)" }
            }
            if record.operation == .run {
                let product: Product
                if record.reuse != nil, let built = record.product {
                    product = built
                } else {
                    product = try await client.product(record)
                    recordProduct(product, for: record.id)
                }
                setPhase(record.id, .booting)
                try await client.boot(record.simulator)
                // A relaunch launches the app that is installed.
                if record.reuse != .relaunch {
                    setPhase(record.id, .installing)
                    if record.reuse == .reinstall {
                        try await client.uninstall(product.bundleID, from: record.simulator)
                    }
                    try await client.install(product, on: record.simulator)
                }
                setPhase(record.id, .launching)
                if let beforeLaunch, let current = records.first(where: { $0.id == record.id }) {
                    await beforeLaunch(current)
                }
                try Task.checkCancellation()
                setPhase(record.id, .running)
                let launchedAt = Date()
                let ending = try await client.launch(
                    product, on: record.simulator, log: log, options: options, console: console, debugger: debugger,
                    onOpen: { [weak self] in
                        Task { @MainActor in self?.leases.removeValue(forKey: record.id)?.release() }
                    })
                let endedAt = Date()
                try Task.checkCancellation()
                if client.crashReports.directory != nil,
                    XcodeClient.mightHaveCrashed(on: record.simulator, ending: ending)
                {
                    log.append(Data("\n\(AppConsole.appExitedLine)\n".utf8))
                    crash = try await client.crash(
                        of: product, on: record.simulator, launchedAt: launchedAt, endedAt: endedAt, ending: ending)
                    log.append(Data(crash?.logText.utf8 ?? "[lazyxcode] No crash report found.\n".utf8))
                }
            }
            try Task.checkCancellation()
            if let crash {
                setPhase(record.id, .crashed, error: crash.headline, crash: crash)
            } else {
                setPhase(record.id, .succeeded)
            }
        } catch {
            let current = records.first { $0.id == record.id }?.phase
            // `xcodebuild test` builds first, so a test activity can fail to build before any test runs.
            let phase: Phase =
                Task.isCancelled || error is CancellationError
                ? .cancelled
                : current == .resolving
                    ? .packageFailed
                    : current == .testing
                        ? (log.summary().buildFailedBeforeTests ? .buildFailed : .testFailed)
                        : current == .building ? .buildFailed : .runFailed
            var message = phase == .cancelled && !(error is MacAppLeftOpen) ? "Cancelled" : error.localizedDescription
            if debugger != nil, current == .running, phase == .runFailed {
                message = options.redactingOptions(in: message)
            }
            setPhase(record.id, phase, error: message)
        }
        log.finish()
        if let error = log.snapshot().error { lastError = "Could not persist complete log: \(error)" }
        // The test command has ended. Reading its results must not turn a completed run into a cancellation.
        guard record.operation == .test, record.repetition != nil || onTests != nil,
            let phase = records.first(where: { $0.id == record.id })?.phase,
            phase == .succeeded || phase == .testFailed,
            let path = record.resultBundlePath, FileManager.default.fileExists(atPath: path),
            let tests = try? await Task(operation: { try await client.testResults(path) }).value
        else { return }
        // Only failed tests retry. Count rounds, not the sum of attempts across the suite.
        if record.repetition != nil, let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index].testIterations = tests.map { $0.iterations.last?.number ?? 1 }.max() ?? 0
            persist()
        }
        onTests?(tests)
    }
    private func setPhase(_ id: String, _ phase: Phase, error: String? = nil, crash: CrashSummary? = nil) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].phase = phase
        records[index].error = error
        if let crash { records[index].crash = crash }
        if !phase.active { records[index].finishedAt = Date() }
        // An installed app no longer needs DerivedData, so another build may use the slot.
        // A Mac app opens from DerivedData, so its lease is kept until it has opened, or while it runs attached.
        if !phase.active || phase == .running && !records[index].simulator.isMac {
            leases.removeValue(forKey: id)?.release()
        }
        let line = "\n[lazyxcode \(Date().formatted(.iso8601))] \(phase.rawValue)\(error.map { ": " + $0 } ?? "")\n"
        logs[id]?.append(Data(line.utf8))
        let record = records[index]
        persist()
        phaseObservers[id]?(record)
    }
    /// The error for a reused app that is no longer in DerivedData, or never was.
    public static func buildRequired(scheme: String, configuration: String? = nil, destination: Destination) -> AppError
    {
        AppError(
            "Build required: lazyxcode has no build of \(scheme)\(configuration.map { " in " + $0 } ?? "") for "
                + "\(destination.label). Press r to build and run it.")
    }
    /// Leases the slot a reused app was built in, and checks that the app is still there, before anything is
    /// uninstalled. Holding the slot keeps builds from rewriting the app and pruning from removing it while it is
    /// installed, or while a Mac app opens from it. A relaunch on a simulator or device reads nothing from the slot, so
    /// it doesn't hold it, and a build that starts meanwhile can still use it.
    private func leaseReused(
        _ app: BuiltApp, kind: Reuse, scheme: String, configuration: String?, destination: Destination
    ) throws -> SlotLease? {
        var lease: SlotLease?
        if kind == .reinstall || destination.isMac {
            lease = store.leaseDerivedData(at: app.derivedData)
            if lease == nil {
                guard FileManager.default.fileExists(atPath: app.derivedData) else {
                    throw Self.buildRequired(scheme: scheme, configuration: configuration, destination: destination)
                }
                throw AppError(
                    "Another activity is using the DerivedData of \(scheme)'s last build. Try again when it finishes."
                )
            }
        }
        guard FileManager.default.fileExists(atPath: app.product.appPath) else {
            lease?.release()
            throw Self.buildRequired(scheme: scheme, configuration: configuration, destination: destination)
        }
        return lease
    }
    /// The app the newest activity that built `scheme` for `destination` in `configuration` made, and where. A run
    /// records its app. For a build, Xcode is asked where it put the app, as a run does, which takes a few seconds. The
    /// app may have been removed since, with its DerivedData.
    /// - Parameter configuration: As the activity recorded it. Each configuration builds its own app, which may differ
    ///   in its bundle identifier too.
    public func lastBuiltApp(scheme: String, configuration: String?, destination: Destination) async -> BuiltApp? {
        for record in records
        where record.scheme == scheme && record.configuration == configuration && record.simulator.id == destination.id
        {
            // A run records its app only once its build has succeeded.
            if let product = record.product { return BuiltApp(product: product, derivedData: record.derivedDataKey) }
            guard record.operation ?? .build == .build, record.phase == .succeeded,
                let product = try? await client.product(record)
            else { continue }
            recordProduct(product, for: record.id)
            return BuiltApp(product: product, derivedData: record.derivedDataKey)
        }
        return nil
    }
    /// Records the app an activity built, saved with the activity's next phase change.
    public func recordProduct(_ product: Product, for id: String) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].product = product
        if !records[index].phase.active { persist() }
    }
    private func persist() {
        do { records = try store.save(records, owned: owned) } catch {
            lastError = "Could not save history: \(error.localizedDescription)"
        }
    }
    private func trimHistory() {
        records = records.enumerated().filter { $0.offset < 100 || $0.element.phase.active }.map(\.element)
    }
    public func cancel(_ id: String) { tasks[id]?.cancel() }
    public func shutdown() async {
        let running = Array(tasks.values)
        for task in running { task.cancel() }
        for task in running { await task.value }
    }
}
