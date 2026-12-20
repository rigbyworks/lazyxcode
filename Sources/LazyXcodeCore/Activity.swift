import Foundation

/// A build, run, or test that something outside the TUI asked for: the command line, and later the control socket
/// or the MCP server. Nil choices fall back to the ones saved for the project.
public struct ActivityRequest: Codable, Hashable, Sendable {
    public var operation: Operation
    public var scheme: String?
    /// A destination UDID or name. A name matches `Destination.label`, such as `iPhone 16 (18.4)`, or the name alone.
    public var destination: String?
    /// Test identifiers for `-only-testing`, such as `AppTests/LoginTests/testSignIn()`. Tests only.
    public var only: [String]
    public var launch: LaunchOptions?
    public var repetition: TestRepetition?
    /// A build configuration, such as `Release`.
    public var configuration: String?
    public init(
        operation: Operation, scheme: String? = nil, destination: String? = nil, only: [String] = [],
        configuration: String? = nil
    ) {
        self.operation = operation
        self.scheme = scheme
        self.destination = destination
        self.only = only
        self.configuration = configuration
    }
}

/// Everything needed to start an activity, after saved choices and names are resolved.
public struct ActivityPlan: Sendable {
    public var container: Container
    public var scheme: String
    /// Nil to use the scheme's default without naming it, when its scheme file doesn't say which that is.
    public var configuration: String?
    public var destination: Destination
    public var operation: Operation
    public var targets: [String]
    public var scope: String
    public var coverage: Bool
    public var launch: LaunchOptions? = nil
    public var repetition: TestRepetition?
}

/// A request that can't start as given. The command line exits with status 2.
public struct ActivityUsageError: LocalizedError, Sendable {
    public var message: String
    /// Choices to offer instead, when the problem is a missing or unknown scheme, configuration, or destination.
    public var schemes: [String] = []
    public var configurations: [String] = []
    public var destinations: [Destination] = []
    public init(
        _ message: String, schemes: [String] = [], configurations: [String] = [], destinations: [Destination] = []
    ) {
        self.message = message
        self.schemes = schemes
        self.configurations = configurations
        self.destinations = destinations
    }
    public var errorDescription: String? {
        var text = message
        if !schemes.isEmpty { text += "\n\nSchemes:\n" + schemes.map { "  " + $0 }.joined(separator: "\n") }
        if !configurations.isEmpty {
            text += "\n\nConfigurations:\n" + configurations.map { "  " + $0 }.joined(separator: "\n")
        }
        if !destinations.isEmpty {
            text +=
                "\n\nAvailable destinations:\n"
                + Destination.rows(destinations).map { "  " + $0 }.joined(separator: "\n")
        }
        return text
    }
}

extension Destination {
    /// One aligned row per destination: label, kind, and UDID.
    public static func rows(_ destinations: [Destination]) -> [String] {
        let width = destinations.map(\.label.count).max() ?? 0
        return destinations.map {
            $0.label.padding(toLength: width, withPad: " ", startingAt: 0) + "  "
                + $0.kindLabel.padding(toLength: 9, withPad: " ", startingAt: 0) + "  " + $0.id
        }
    }
}

/// Why an activity couldn't start or finish, as `--json` and the control socket report it.
public struct ActivityFailure: LocalizedError, Codable, Sendable {
    /// `usage_error`, `cancelled`, or `error`.
    public var status: String
    /// 2 for a usage error, 130 when cancelled, otherwise 1.
    public var exitCode: Int32
    public var error: String
    public var schemes: [String]?
    public var configurations: [String]?
    public var destinations: [Destination]?

    public init(_ error: any Error) {
        if let failure = error as? ActivityFailure {
            self = failure
            return
        }
        let usage = error as? ActivityUsageError
        let cancelled = error is CancellationError
        status = usage != nil ? "usage_error" : cancelled ? "cancelled" : "error"
        exitCode = usage != nil ? 2 : cancelled ? 130 : 1
        self.error = usage?.message ?? (cancelled ? "Cancelled" : error.localizedDescription)
        schemes = usage.flatMap { $0.schemes.isEmpty ? nil : $0.schemes }
        configurations = usage.flatMap { $0.configurations.isEmpty ? nil : $0.configurations }
        destinations = usage.flatMap { $0.destinations.isEmpty ? nil : $0.destinations }
    }

    /// The message with any schemes or destinations to choose from.
    public var errorDescription: String? {
        ActivityUsageError(
            error, schemes: schemes ?? [], configurations: configurations ?? [], destinations: destinations ?? []
        ).errorDescription
    }

    public var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(self)) ?? Data("{}".utf8), as: UTF8.self)
    }
}

/// Turns a request into a plan, using the choices saved for the project the way the TUI does. It reads
/// preferences but never changes them.
public struct ActivityResolver: Sendable {
    public var client: XcodeClient
    public var preferences: Preferences
    public var stateRoot: URL
    public var cacheRoot: URL
    public init(
        client: XcodeClient = XcodeClient(), preferences: Preferences, stateRoot: URL = Store.stateRoot,
        cacheRoot: URL = Store.cacheRoot
    ) {
        self.client = client
        self.preferences = preferences
        self.stateRoot = stateRoot
        self.cacheRoot = cacheRoot
    }

    /// The project the TUI opens in `directory`: the one chosen there before, or else the first workspace or project.
    public func container(in directory: URL) throws -> Container {
        let containers = try Container.discover(in: directory)
        guard let first = containers.first else {
            throw ActivityUsageError("No .xcworkspace or .xcodeproj in the current directory.")
        }
        let key = URL(fileURLWithPath: first.path).deletingLastPathComponent().path
        return containers.first { $0.path == preferences.containers[key] } ?? first
    }

    /// The scheme saved for the project, if any. Xcode may have deleted it since.
    public func savedScheme(for container: Container) -> String? {
        preferences.schemes[container.path].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The destination UDID saved for the scheme, if any.
    public func savedDestination(for container: Container, scheme: String) -> String? {
        preferences.simulators[container.path + "\0" + scheme].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The configuration saved for the scheme, if any. Without one, the scheme's default is used.
    public func savedConfiguration(for container: Container, scheme: String) -> String? {
        preferences.configurations[container.path + "\0" + scheme].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The project's shared schemes, from Xcode. Updates the list the TUI shows while it starts.
    public func schemes(in container: Container) async throws -> [String] {
        let schemes = try await client.schemes(container)
        cache(container).saveSchemes(schemes)
        return schemes
    }

    /// The scheme a request without `--scheme` uses, or `requested` if the project has it.
    public func scheme(_ requested: String?, in container: Container) async throws -> String {
        try await scheme(requested, container: container, cache: cache(container))
    }

    /// The destinations Xcode offers for the scheme now. Updates the list the TUI shows while it starts.
    public func destinations(for scheme: String, in container: Container) async throws -> [Destination] {
        let destinations = try await client.destinations(container, scheme: scheme)
        if !destinations.isEmpty { cache(container).saveDestinations(destinations, scheme: scheme) }
        return destinations
    }

    private func cache(_ container: Container) -> DiscoveryCache {
        DiscoveryCache(store: ProjectStore(container: container, stateRoot: stateRoot, cacheRoot: cacheRoot))
    }

    public func plan(_ request: ActivityRequest, container: Container) async throws -> ActivityPlan {
        guard request.operation.isBuildRequest else { throw ActivityUsageError("Unsupported operation.") }
        guard request.only.isEmpty || request.operation == .test else {
            throw ActivityUsageError("--only applies to lazyxcode test.")
        }
        if let repetition = request.repetition {
            guard request.operation == .test else { throw ActivityUsageError("Only tests can repeat.") }
            switch repetition.mode {
            case .retry(let count), .fixed(let count):
                guard count > 0, count < Int.max else { throw ActivityUsageError("Invalid repetition count.") }
            case .untilFailure: break
            }
        }
        let cache = cache(container)
        let scheme = try await scheme(request.scheme, container: container, cache: cache)
        let configuration = try configuration(
            request.configuration, scheme: scheme, operation: request.operation, container: container)
        let destination = try await destination(request.destination, scheme: scheme, container: container, cache: cache)
        return ActivityPlan(
            container: container, scheme: scheme, configuration: configuration, destination: destination,
            operation: request.operation,
            targets: request.only, scope: request.only.isEmpty ? "All tests" : "Selected tests",
            coverage: preferences.coverageDisabled[container.path] != true, launch: request.launch,
            repetition: request.repetition)
    }

    private func scheme(_ requested: String?, container: Container, cache: DiscoveryCache) async throws -> String {
        // The TUI checked the saved scheme when it was chosen. Xcode reports one deleted since as a build failure.
        if requested == nil, let saved = savedScheme(for: container) { return saved }
        var schemes = cache.schemes() ?? []
        if let requested, schemes.contains(requested) { return requested }
        // Like the TUI, a project with one scheme needs no choice.
        if requested != nil || schemes.count != 1 {
            schemes = try await client.schemes(container)
            cache.saveSchemes(schemes)
        }
        if let requested {
            if schemes.contains(requested) { return requested }
            throw ActivityUsageError("\(container.name) has no scheme named “\(requested)”.", schemes: schemes)
        }
        if schemes.count == 1 { return schemes[0] }
        throw ActivityUsageError(
            schemes.isEmpty
                ? "\(container.name) has no shared schemes. Share a scheme in Xcode."
                : "No scheme is saved for \(container.name). Pass --scheme, or choose one in lazyxcode.",
            schemes: schemes)
    }

    /// The requested configuration, else the one saved for the scheme, else the scheme's default for `operation`. The
    /// saved one is for builds, runs, and tests, so an analysis uses the scheme's Analyze configuration unless asked.
    private func configuration(
        _ requested: String?, scheme: String, operation: Operation, container: Container
    ) throws -> String? {
        let saved = operation == .analyze ? nil : savedConfiguration(for: container, scheme: scheme)
        guard let wanted = requested?.trimmingCharacters(in: .whitespaces) ?? saved else {
            return client.schemeConfigurations(container, scheme: scheme).configuration(for: operation)
        }
        let (name, configurations) = configuration(named: wanted, in: container)
        if let name { return name }
        throw ActivityUsageError(
            requested != nil
                ? "\(container.name) has no build configuration named “\(wanted)”."
                : "The configuration saved for \(scheme), \(wanted), is no longer in \(container.name). Pass "
                    + "--configuration, or choose one in lazyxcode.",
            configurations: configurations)
    }

    /// The project's configuration named `name`, matched case-insensitively, or nil when the project has none by that
    /// name, and the project's configurations. xcodebuild quietly builds the default for a configuration that the
    /// project doesn't have, so check a name before passing it. The project files are read each time, so a
    /// configuration removed since, as by switching branches, is caught. When they can't be read, the name is kept.
    public func configuration(named name: String, in container: Container) -> (
        match: String?, configurations: [String]
    ) {
        let configurations = client.configurations(container)
        guard !configurations.isEmpty else { return (name, []) }
        let match =
            configurations.first { $0 == name }
            ?? configurations.first { $0.caseInsensitiveCompare(name) == .orderedSame }
        return (match, configurations)
    }

    private func destination(
        _ requested: String?, scheme: String, container: Container, cache: DiscoveryCache
    ) async throws -> Destination {
        let saved = savedDestination(for: container, scheme: scheme)
        let wanted = requested ?? saved
        // For a UDID, such as a saved choice, the TUI's last list for this scheme avoids a slow query to Xcode.
        // A simulator deleted since then is caught here. A physical device may have been unplugged, so Xcode
        // checks those. A name always asks Xcode, since a newer OS may have been installed since.
        if let wanted, let match = Self.match(wanted, in: cache.destinations(scheme: scheme) ?? []),
            match.id.caseInsensitiveCompare(wanted.trimmingCharacters(in: .whitespaces)) == .orderedSame
        {
            if match.isMac { return match }
            if match.isSimulator, (try? await client.availableSimulators().contains(match.id)) == true { return match }
        }
        let available: [Destination]
        do {
            available = try await client.destinations(container, scheme: scheme)
            if !available.isEmpty { cache.saveDestinations(available, scheme: scheme) }
        } catch {
            guard wanted == nil else { throw error }
            throw ActivityUsageError(
                "No destination is saved for \(scheme), and Xcode could not list destinations: "
                    + error.localizedDescription)
        }
        if let wanted, let match = Self.match(wanted, in: available) { return match }
        let message =
            requested != nil
            ? "No available destination matches “\(requested!)” for \(scheme)."
            : saved != nil
                ? "The destination saved for \(scheme) is no longer available. Pass --destination, or choose one in lazyxcode."
                : "No destination is saved for \(scheme). Pass --destination with a UDID or name, or choose one in lazyxcode."
        throw ActivityUsageError(
            available.isEmpty
                ? message + " Xcode lists no destinations. Install a simulator runtime or connect a device." : message,
            destinations: available)
    }

    /// Matches a UDID, then a label such as `iPhone 16 (18.4)`, then a name. A name shared by several OS versions
    /// picks the newest.
    public static func match(_ value: String, in destinations: [Destination]) -> Destination? {
        let value = value.trimmingCharacters(in: .whitespaces)
        func same(_ text: String) -> Bool { text.caseInsensitiveCompare(value) == .orderedSame }
        if let destination = destinations.first(where: { same($0.id) }) { return destination }
        if let destination = destinations.first(where: { same($0.label) }) { return destination }
        return destinations.filter { same($0.name) }.max {
            $0.os.compare($1.os, options: .numeric) == .orderedAscending
        }
    }
}

/// The outcome of an activity, for scripts and agents. The command line prints it as concise text or JSON.
public struct ActivityReport: Codable, Sendable {
    public struct Target: Codable, Sendable {
        public var id: String
        public var name: String
        public var os: String
        public var platform: String
    }
    public struct TestCounts: Codable, Sendable {
        public var passed = 0
        public var failed = 0
        public var skipped = 0
        public var total = 0
    }
    public struct FailedTest: Codable, Sendable {
        public var identifier: String
        public var name: String
        public var failures: [Diagnostic]
    }

    public var id: String
    public var operation: Operation
    /// The activity's final phase, such as `succeeded`, `build_failed`, `test_failed`, `run_failed`, or `cancelled`,
    /// or `running` while it is still in progress.
    public var status: Phase
    /// While the activity is in progress, its current phase, such as `building` or `running`. Nil once it finishes.
    public var phase: Phase?
    /// The exit status of the command that ran the activity. Null while the activity is in progress.
    @ExplicitNull public var exitCode: Int32?
    public var project: String
    public var scheme: String
    /// The build configuration, or nil when the scheme's default was used without knowing its name.
    public var configuration: String?
    public var destination: Target
    public var startedAt: Date
    public var durationSeconds: Double
    public var error: String?
    public var steps: [StepTiming]
    public var diagnostics: [Diagnostic]
    public var tests: TestCounts?
    public var repetition: String?
    public var flakyTests: [String]?
    public var failedTests: [FailedTest]
    public var logPath: String
    public var resultBundlePath: String?
    public var appPath: String?
    /// For an archive, the archive it made, and for an export, the archive it exported, while it exists.
    public var archivePath: String?
    /// For an export that succeeded, the file it wrote, such as `App.ipa`.
    public var exportedPath: String?
    /// For a run, whether the app started. Stopping a running app is how a run normally ends.
    public var appLaunched: Bool?
    /// For a run whose app crashed (`status` is `crashed`), why and where it crashed.
    public var crash: CrashSummary?
    /// For an analysis that succeeded, the static analyzer's issues, marked against the scheme's previous analysis.
    /// `diagnostics` then has only the compiler's. A failed analysis keeps the analyzer's warnings in `diagnostics`.
    public var analysis: AnalyzerResults?

    public init(
        record: BuildRecord, summary: BuildOutput, tests: [TestCase]? = nil, analysis: AnalyzerResults? = nil,
        appLaunched: Bool = false
    ) {
        id = record.id
        operation = record.operation ?? .build
        status = record.phase.active ? .running : record.phase
        phase = record.phase.active ? record.phase : nil
        project = record.container.path
        scheme = record.scheme
        configuration = record.configuration
        destination = Target(
            id: record.simulator.id, name: record.simulator.name, os: record.simulator.os,
            platform: record.simulator.platform)
        startedAt = record.startedAt
        durationSeconds = ((record.finishedAt ?? Date()).timeIntervalSince(record.startedAt) * 10).rounded() / 10
        steps = summary.stepTimings().map { StepTiming(name: $0.name, seconds: ($0.seconds * 1000).rounded() / 1000) }
        diagnostics = analysis == nil ? summary.diagnostics : summary.compilerDiagnostics
        self.analysis = analysis
        repetition = record.repetitionLabel
        if let tests {
            let flaky = tests.filter(\.flaky).map(\.name)
            if !flaky.isEmpty { flakyTests = flaky }
            var counts = TestCounts(total: tests.count)
            for test in tests {
                if test.failed {
                    counts.failed += 1
                } else if test.result.localizedCaseInsensitiveContains("skip") {
                    counts.skipped += 1
                } else {
                    counts.passed += 1
                }
            }
            self.tests = counts
        }
        failedTests = (tests ?? []).filter(\.failed).map {
            FailedTest(identifier: $0.identifier, name: $0.name, failures: $0.failures)
        }
        logPath = record.logPath
        resultBundlePath = record.resultBundlePath.flatMap {
            FileManager.default.fileExists(atPath: $0) ? $0 : nil
        }
        appPath = record.product?.appPath
        archivePath = record.archivePath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        exportedPath = record.export?.file
        if operation == .run { self.appLaunched = appLaunched }
        crash = record.crash
        error = Self.shorten(
            record.error,
            explained: !failedTests.isEmpty || diagnostics.contains { $0.file != nil && $0.severity != "warning" })
        exitCode =
            switch record.phase {
            case .succeeded: 0
            case .cancelled: appLaunched ? 0 : 130
            case let phase where phase.active: nil
            default: 1
            }
    }

    /// Command failures carry up to 16 KB of xcodebuild output. When errors in source files or failed tests already
    /// explain a failure, keep only a first line that says more than which command failed. Otherwise keep the last
    /// lines too, since a generic error such as a failed script phase leaves the cause in the output.
    static func shorten(_ error: String?, explained: Bool) -> String? {
        guard let error else { return nil }
        let lines = error.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let first = lines.first else { return nil }
        if explained {
            return first.range(of: #"^\S+ exited -?\d+:$"#, options: .regularExpression) == nil ? first : nil
        }
        guard lines.count > 1 else { return first }
        let tail = lines.dropFirst().suffix(20)
        return ([first] + (tail.count < lines.count - 1 ? ["…"] : []) + tail).joined(separator: "\n")
    }

    public var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: (try? encoder.encode(self)) ?? Data("{}".utf8), as: UTF8.self)
    }

    /// Build phase rows with timings, then diagnostics as `path:line:col: severity: message`.
    public static func buildText(steps: [StepTiming], diagnostics: [Diagnostic]) -> String {
        var lines = steps.map {
            "✓ " + $0.name.padding(toLength: 23, withPad: " ", startingAt: 0) + " " + BuildOutput.duration($0.seconds)
        }
        if !diagnostics.isEmpty {
            if !lines.isEmpty { lines.append("") }
            lines += diagnostics.map(\.compilerStyle)
        }
        return lines.joined(separator: "\n")
    }

    /// The concise text the command line prints. A run prints the build part when the app launches, so it can
    /// leave it out here.
    public func conciseText(includeBuild: Bool = true) -> String {
        var sections: [String] = []
        if includeBuild {
            let build = Self.buildText(steps: steps, diagnostics: diagnostics)
            if !build.isEmpty { sections.append(build) }
        }
        if let analysis { sections.append(analysis.text) }
        if !failedTests.isEmpty {
            sections.append(
                (["Failed tests (\(failedTests.count)):"]
                    + failedTests.flatMap { test in
                        ["✗ " + (test.identifier.isEmpty ? test.name : test.identifier)]
                            + test.failures.map { "    " + $0.compilerStyle }
                    }).joined(separator: "\n"))
        }
        if let flakyTests { sections.append("Flaky tests:\n" + flakyTests.joined(separator: "\n")) }
        var outcome = [headline]
        if let repetition { outcome.append(repetition) }
        if let crash {
            outcome += crash.detailLines
        } else if let error, status != .succeeded, status != .cancelled || !(appLaunched ?? false) {
            outcome.append(error)
        }
        outcome.append("Log: \(logPath)")
        if let resultBundlePath { outcome.append("Result: \(resultBundlePath)") }
        if let appPath { outcome.append("App: \(appPath)") }
        if let archivePath { outcome.append("Archive: \(archivePath)") }
        if let exportedPath { outcome.append("Exported: \(exportedPath)") }
        sections.append(outcome.joined(separator: "\n"))
        return sections.joined(separator: "\n\n")
    }

    private var headline: String {
        let noun =
            switch operation {
            case .test: "Tests"
            case .run: "Run"
            case .archive: "Archive"
            case .export: "Export"
            case .analyze: "Analysis"
            default: "Build"
            }
        let time = BuildOutput.duration(durationSeconds)
        let counts =
            tests.map { counts in
                ": \(counts.passed) passed, \(counts.failed) failed"
                    + (counts.skipped > 0 ? ", \(counts.skipped) skipped" : "")
            } ?? ""
        if let phase { return "\(noun) still in progress (\(phase.rawValue)) after \(time)" }
        switch status {
        case .succeeded:
            guard let analysis else { return "\(noun) succeeded in \(time)\(counts)" }
            let issues = analysis.counts
            return "\(noun) succeeded in \(time): \(issues.total) issue\(issues.total == 1 ? "" : "s")"
                + (analysis.baseline != nil ? ", \(issues.new) new" : "")
        case .buildFailed:
            return operation == .archive || operation == .export || operation == .analyze
                ? "\(noun) failed in \(time)" : "Build failed in \(time)"
        case .testFailed: return "Tests failed in \(time)\(counts)"
        case .runFailed: return "Run failed in \(time)"
        case .crashed:
            return "App crashed after \(time): "
                + (crash.map { $0.exceptionType ?? $0.exitStatus ?? "unknown reason" } ?? error ?? "unknown reason")
        case .cancelled where appLaunched == true && error == MacAppLeftOpen.message:
            return "Stopped recording the app after \(time). It is still open."
        case .cancelled: return appLaunched == true ? "App stopped after \(time)" : "\(noun) cancelled after \(time)"
        default: return "\(noun) \(status.rawValue) after \(time)"
        }
    }
}

/// Encodes nil as an explicit `null`, where a plain optional would leave the key out, so readers of a JSON document
/// can tell "not yet known" from a missing field.
@propertyWrapper
public struct ExplicitNull<Value: Codable & Sendable>: Codable, Sendable {
    public var wrappedValue: Value?
    public init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        wrappedValue = container.decodeNil() ? nil : try container.decode(Value.self)
    }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        if let wrappedValue { try container.encode(wrappedValue) } else { try container.encodeNil() }
    }
}

extension KeyedDecodingContainer {
    /// A missing key decodes as nil, like a plain optional.
    public func decode<Value>(_ type: ExplicitNull<Value>.Type, forKey key: Key) throws -> ExplicitNull<Value> {
        try decodeIfPresent(type, forKey: key) ?? ExplicitNull(wrappedValue: nil)
    }
}

/// Runs a plan to completion through a `BuildManager`, so the activity shares the project's DerivedData and
/// Activity history with the TUI.
@MainActor
public struct ActivityRunner {
    public let manager: BuildManager
    public init(manager: BuildManager) { self.manager = manager }

    /// Cancelling the calling task stops the activity. A run's app is quit when the run ends.
    ///
    /// - Parameters:
    ///   - requester: Who asked for the activity, such as `cli`, shown with it in the Activity pane.
    ///   - console: Receives a run's app console output as it arrives.
    ///   - includeProduct: Also find the built app's path after a build. This asks Xcode for build settings.
    ///   - onStart: Called with the activity's ID once it is in the Activity history.
    ///   - onLaunch: Called with the build summary when a run's app starts.
    public func perform(
        _ plan: ActivityPlan, requester: String? = nil, console: (@Sendable (Data) -> Void)? = nil,
        includeProduct: Bool = false, onStart: (@MainActor (String) -> Void)? = nil,
        onLaunch: (@MainActor (BuildOutput) -> Void)? = nil
    ) async throws -> ActivityReport {
        var launched = false
        var log: ActivityLog?
        var tests: [TestCase]?
        let id = try await manager.start(
            container: plan.container, scheme: plan.scheme, configuration: plan.configuration,
            destination: plan.destination, operation: plan.operation, targets: plan.targets, scope: plan.scope,
            coverage: plan.coverage, repetition: plan.repetition, requester: requester,
            launch: plan.launch, console: console,
            onTests: { tests = $0 },
            onPhase: { record in
                guard record.phase == .running, !launched else { return }
                launched = true
                onLaunch?(log?.summary() ?? BuildOutput())
            })
        log = manager.log(id)
        onStart?(id)
        let manager = manager
        await withTaskCancellationHandler {
            await manager.wait(id)
        } onCancel: {
            Task { @MainActor in manager.cancel(id) }
        }
        guard var record = manager.records.first(where: { $0.id == id }) else {
            throw AppError("The activity is missing from the history")
        }
        let client = manager.client
        // These steps run after Ctrl-C too, so they must not inherit the caller's cancellation.
        if plan.operation == .run, launched, let product = record.product {
            await Task { try? await client.terminate(product, on: plan.destination) }.value
        }
        if plan.operation == .build, includeProduct, record.phase == .succeeded, !Task.isCancelled,
            let product = try? await client.product(record)
        {
            manager.recordProduct(product, for: id)
            record.product = product
        }
        let summary = log?.summary() ?? BuildOutput()
        var analysis: AnalyzerResults?
        if plan.operation == .analyze, record.phase == .succeeded {
            let history = ActivityHistory(store: manager.store, client: client)
            let finished = record
            analysis = await Task { await history.analysis(of: finished, summary: summary) }.value
        }
        return ActivityReport(
            record: record, summary: summary, tests: tests, analysis: analysis, appLaunched: launched)
    }
}
