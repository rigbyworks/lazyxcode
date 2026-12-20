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
    /// Awaited before a run launches its app, such as to start streaming the app's unified log so it misses no
    /// startup messages.
    @ObservationIgnored public var beforeLaunch: (@MainActor (BuildRecord) async -> Void)?
    public init(store: ProjectStore, client: XcodeClient = XcodeClient()) throws {
        self.store = store
        self.client = client
        records = try store.load()
    }
    public var active: Bool { !tasks.isEmpty }
    public func log(_ id: String) -> ActivityLog? { logs[id] }
    /// Returns when the activity has finished, or at once if it isn't running in this process.
    public func wait(_ id: String) async { await tasks[id]?.value }
    /// Starts an activity and returns its ID.
    ///
    /// - Parameters:
    ///   - console: Receives the app's console output during a run, as it arrives. A Mac app then runs attached
    ///     to lazyxcode, so stopping the activity quits it, rather than opening on its own.
    ///   - onTests: Receives the test cases read from the retained result bundle, if available.
    ///   - onPhase: Called after each phase change of this activity, including the last.
    ///   - requester: Who started the activity from outside the TUI, such as `cli`.
    public func start(
        container: Container, scheme: String, destination: Destination, operation: Operation,
        targets: [String] = [], scope: String = "All tests", coverage: Bool = true, repetition: TestRepetition? = nil,
        requester: String? = nil,
        console: (@Sendable (Data) -> Void)? = nil, onTests: (@MainActor ([TestCase]) -> Void)? = nil,
        onPhase: (@MainActor (BuildRecord) -> Void)? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        let packages = operation.packageTitle != nil
        guard
            !records.contains(where: {
                $0.phase.active && (packages || $0.operation?.packageTitle != nil) && owned.contains($0.id)
            })
        else {
            throw AppError("Wait for the active project activity to finish before managing packages or building.")
        }
        // Activities of other lazyxcode processes use their own DerivedData slots and are never waited for.
        while let existing = records.first(where: {
            $0.scheme == scheme && $0.simulator.id == destination.id && $0.phase.active && owned.contains($0.id)
        }) {
            guard existing.phase == .running, let task = tasks[existing.id] else {
                throw AppError("An activity is already using this scheme and destination")
            }
            task.cancel()
            await task.value
            try Task.checkCancellation()
        }
        let lease = try store.leaseDerivedData()
        // Only the primary build slot contains the project's usual SourcePackages checkout.
        if packages
            && (lease.url.path != store.derivedData(slot: 0).path || !Store.contains(lease.url, in: store.cache))
        {
            lease.release()
            throw AppError("The project's package checkout is in use.")
        }
        let id = UUID().uuidString
        var record = BuildRecord(
            id: id, container: container, scheme: scheme, destination: destination,
            operation: operation, derivedData: lease.url.path, logPath: store.logURL(id: id).path)
        record.requester = requester
        let log: ActivityLog
        do {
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
            }
            log = try ActivityLog(url: store.logURL(id: id))
            owned.insert(id)
            records = try store.save([record] + records, owned: owned)
        } catch {
            owned.remove(id)
            lease.release()
            throw error
        }
        logs[id] = log
        leases[id] = lease
        phaseObservers[id] = onPhase
        tasks[id] = Task { await self.execute(record, log: log, console: console, onTests: onTests) }
        return id
    }
    private func execute(
        _ record: BuildRecord, log: ActivityLog, console: (@Sendable (Data) -> Void)?,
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
            setPhase(record.id, record.operation == .test || record.operation == .discoverTests ? .testing : .building)
            try await client.build(record, log: log)
            if record.operation == .run {
                let product = try await client.product(record)
                recordProduct(product, for: record.id)
                setPhase(record.id, .booting)
                try await client.boot(record.simulator)
                setPhase(record.id, .installing)
                try await client.install(product, on: record.simulator)
                setPhase(record.id, .launching)
                if let beforeLaunch, let current = records.first(where: { $0.id == record.id }) {
                    await beforeLaunch(current)
                }
                try Task.checkCancellation()
                setPhase(record.id, .running)
                let launchedAt = Date()
                let ending = try await client.launch(
                    product, on: record.simulator, log: log, console: console,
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
            let message = phase == .cancelled && !(error is MacAppLeftOpen) ? "Cancelled" : error.localizedDescription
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
