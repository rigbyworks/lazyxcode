import Dispatch
import Foundation
import LazyXcodeCore

/// `lazyxcode build | run | test | analyze`: the TUI's build, run, test, and analyze from a plain shell, for scripts
/// and coding agents.
/// The work happens in LazyXcodeCore's `ActivityResolver` and `ActivityRunner`, which the TUI shares.
enum ActivityCommand {
    static let operations: [String: LazyXcodeCore.Operation] = [
        "build": .build, "run": .run, "test": .test, "analyze": .analyze,
    ]

    static func help(_ operation: LazyXcodeCore.Operation) -> String {
        let test = operation == .test
        let watches = operation == .build || operation == .test
        let summary =
            switch operation {
            case .run: "Build and run the app. App output streams until the app exits or you press Ctrl-C."
            case .test: "Build and run tests."
            case .analyze:
                "Run the scheme's analyze action. Lists the static analyzer's issues apart from compiler warnings,\n"
                    + "each marked new, unchanged, or resolved since the scheme's previous analysis."
            default: "Build the scheme."
            }
        let analyze = operation == .analyze
        var lines = [
            "Usage: lazyxcode \(operation.rawValue) [--scheme <name>] [--destination <udid|name>] [--configuration <name>]",
            String(repeating: " ", count: 18 + operation.rawValue.count)
                + (test ? "[--only <test>]... [--repeat N | --until-failure | --retry N] [--relaunch] " : "")
                + (operation == .run ? "[--arg <value>]... [--env KEY=VALUE]... " : "")
                + (watches ? "[--json | --watch]" : "[--json]") + " [--standalone]",
            "",
            summary,
            analyze
                ? "Uses the scheme and destination saved for the project in this directory, and the scheme's Analyze"
                    + "\nconfiguration. Shares DerivedData and Activity history with lazyxcode."
                : "Uses the scheme, destination, and configuration saved for the project in this directory, and shares its"
                    + "\nDerivedData and Activity history with lazyxcode, so a build after one in lazyxcode is incremental.",
            "When lazyxcode is open in this directory, the \(operation.rawValue) runs there instead and shows live in its",
            "Activity pane, where x cancels it. Output and exit status are the same.",
            "",
            "  --scheme <name>             Use this scheme instead of the saved one",
            "  --destination <udid|name>   Use this destination instead of the saved one, by UDID or by name,",
            "                              such as \"iPhone 16\" or \"iPhone 16 (18.4)\"",
            analyze
                ? "  --configuration <name>      Use this build configuration, such as Release, instead of the scheme's"
                : "  --configuration <name>      Use this build configuration, such as Release, instead of the saved one",
        ]
        if operation == .run {
            lines += [
                "  --arg <value>               Append one launch argument. Repeat for more.",
                "  --env KEY=VALUE             Set or replace a launch variable. Repeat for more.",
            ]
        }
        if test {
            lines += [
                "  --only <test>               Run only this test target, class, or test, such as",
                "                              AppTests/LoginTests/testSignIn(). Repeat for more.",
                "  --repeat N                  Run each test N times",
                "  --until-failure             Run each test until it fails (Xcode defaults to 100 attempts)",
                "  --retry N                   Retry failed tests up to N more times",
                "  --relaunch                  Relaunch the app between repetitions",
            ]
        }
        lines += [
            "  --json                      Print one JSON document instead of concise text"
                + (operation == .run ? ". App output goes to stderr." : ""),
            "  --standalone                Run here even when lazyxcode is open in this directory",
        ]
        if watches {
            lines += [
                "  --watch                     \(test ? "Test" : "Build") now, then again 500 ms after files in this directory",
                "                              change, cancelling one still running. Ignores DerivedData, .git,",
                "                              .build, xcuserdata, and files git ignores. Runs until Ctrl-C.",
            ]
        }
        lines += [
            "",
            "Flags apply to this command only. They don't change the saved choices.",
            "Exit status: 0 success, 1 build, test, or run failure, 2 usage error, 130 interrupted or cancelled.",
        ]
        if operation == .analyze {
            lines += [
                "An issue is unchanged when the previous analysis found the same message in the same file, even",
                "on another line. JSON has the issues under analysis, with file, line, column, checker, message,",
                "and change.",
            ]
        }
        if operation == .run {
            lines += [
                "Stopping a running app with Ctrl-C or SIGTERM counts as success.",
                "When the app crashes on a simulator or the Mac, the status is crashed, with the exception, the",
                "crashed thread's stack, and the crash report's path. JSON has them under crash.",
            ]
        }
        return lines.joined(separator: "\n")
    }

    struct Options: Equatable {
        var request: ActivityRequest
        var json = false
        var standalone = false
        var help = false
        /// Repeat the activity after each change to the project's files, until interrupted.
        var watch = false
        /// Shown next to the activity in lazyxcode's Activity pane, such as `cli` or `mcp`.
        var requester = "cli"
    }

    struct UsageError: LocalizedError, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    static func parse(_ operation: LazyXcodeCore.Operation, _ arguments: [String]) throws(UsageError) -> Options {
        var options = Options(request: ActivityRequest(operation: operation))
        var relaunch = false
        var index = arguments.startIndex
        while index < arguments.endIndex {
            var flag = arguments[index]
            var inline: String?
            index += 1
            if flag.hasPrefix("--"), let equals = flag.firstIndex(of: "=") {
                inline = String(flag[flag.index(after: equals)...])
                flag = String(flag[..<equals])
            }
            func value() throws(UsageError) -> String {
                let value: String
                if let inline {
                    value = inline
                } else {
                    guard index < arguments.endIndex, flag == "--arg" || !arguments[index].hasPrefix("--") else {
                        throw UsageError("\(flag) needs a value")
                    }
                    value = arguments[index]
                    index += 1
                }
                guard !value.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw UsageError("\(flag) needs a value")
                }
                return value
            }
            switch flag {
            case "--scheme": options.request.scheme = try value()
            case "--destination": options.request.destination = try value()
            case "--configuration": options.request.configuration = try value()
            case "--arg" where operation == .run:
                if options.request.launch == nil { options.request.launch = LaunchOptions() }
                options.request.launch?.arguments.append(try value())
            case "--env" where operation == .run:
                guard let variable = LaunchSettings.Row.variable(try value()), let key = variable.key else {
                    throw UsageError("--env needs KEY=VALUE")
                }
                if options.request.launch == nil { options.request.launch = LaunchOptions() }
                options.request.launch?.environment[key] = variable.value
            case "--only" where operation == .test: options.request.only.append(try value())
            case "--repeat", "--retry", "--until-failure":
                guard operation == .test else { throw UsageError("\(flag) applies to lazyxcode test") }
                guard options.request.repetition == nil else {
                    throw UsageError("Choose only one of --repeat, --retry or --until-failure")
                }
                if flag == "--until-failure" {
                    guard inline == nil else { throw UsageError("--until-failure takes no value") }
                    options.request.repetition = TestRepetition(.untilFailure)
                } else {
                    guard let count = Int(try value()), count > 0, count < Int.max else {
                        throw UsageError("\(flag) needs a positive integer")
                    }
                    options.request.repetition = TestRepetition(flag == "--repeat" ? .fixed(count) : .retry(count))
                }
            case "--relaunch" where inline == nil: relaunch = true
            case "--json" where inline == nil: options.json = true
            case "--standalone" where inline == nil: options.standalone = true
            case "--watch" where inline == nil && (operation == .build || operation == .test): options.watch = true
            case "--help" where inline == nil, "-h": options.help = true
            default:
                throw UsageError(
                    flag == "--only"
                        ? "--only applies to lazyxcode test"
                        : flag == "--watch" && inline == nil
                            ? "--watch applies to lazyxcode build and test" : "unknown option \(arguments[index - 1])")
            }
        }
        if relaunch {
            guard options.request.repetition != nil else {
                throw UsageError("--relaunch requires --repeat, --retry or --until-failure")
            }
            options.request.repetition?.relaunch = true
        }
        if options.watch && options.json { throw UsageError("--watch can't be combined with --json") }
        return options
    }

    /// Where a command writes. The defaults are the process's standard output and error, written unbuffered so
    /// streamed app output and summaries stay in order.
    struct Output: Sendable {
        var standard: @Sendable (String) -> Void = { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) }
        var error: @Sendable (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
        var console: @Sendable (Data, _ toError: Bool) -> Void = { data, toError in
            (toError ? FileHandle.standardError : FileHandle.standardOutput).write(data)
        }
        /// Milestones of an activity, in JSON mode too, for the MCP server's progress notifications.
        var progress: @Sendable (Progress) -> Void = { _ in }
    }

    enum Progress: Equatable, Sendable {
        /// The scheme, destination, and configuration are chosen and the activity has started.
        case started(scheme: String, destination: Destination)
        /// A run's app has started.
        case launched
    }

    /// Prints an activity's progress and outcome the same way whether it runs here or in an open lazyxcode.
    struct Reporter: Sendable {
        let operation: LazyXcodeCore.Operation
        let json: Bool
        let output: Output

        func started(scheme: String, configuration: String?, destination: Destination) {
            output.progress(.started(scheme: scheme, destination: destination))
            guard !json else { return }
            let verb =
                switch operation {
                case .test: "Testing"
                case .run: "Running"
                case .analyze: "Analyzing"
                default: "Building"
                }
            output.standard("\(verb) \(scheme) on \(destination.label)\(configuration.map { " in " + $0 } ?? "")...")
        }
        func console(_ data: Data) { output.console(data, json) }
        func launched(steps: [StepTiming], diagnostics: [Diagnostic]) {
            output.progress(.launched)
            guard !json else { return }
            let build = ActivityReport.buildText(steps: steps, diagnostics: diagnostics)
            output.standard((build.isEmpty ? "" : build + "\n\n") + "App console (Ctrl-C to stop):")
        }
        func finished(_ report: ActivityReport) -> Int32 {
            let launched = report.appLaunched == true
            output.standard(json ? report.json : (launched ? "\n" : "") + report.conciseText(includeBuild: !launched))
            // The report of an activity that has finished always has an exit code.
            return report.exitCode ?? 1
        }
        func failed(_ failure: ActivityFailure) -> Int32 {
            if json {
                output.standard(failure.json)
            } else {
                output.error("lazyxcode \(operation.rawValue): \(failure.localizedDescription)")
            }
            return failure.exitCode
        }
    }

    /// Runs the command and returns the exit status. When lazyxcode is open in `directory`, the activity runs there
    /// unless `--standalone` is given.
    @MainActor
    static func run(
        _ operation: LazyXcodeCore.Operation, _ arguments: [String], directory: URL,
        client: XcodeClient = XcodeClient(),
        stateRoot: URL = Store.stateRoot, cacheRoot: URL = Store.cacheRoot, output: Output = Output(),
        watchEvents: @escaping @Sendable (URL) -> AsyncStream<[String]> = FileEvents.stream,
        watchDebounce: Duration = .milliseconds(500)
    ) async -> Int32 {
        let options: Options
        do { options = try parse(operation, arguments) } catch {
            output.error("lazyxcode \(operation.rawValue): \(error.message)\n\n\(help(operation))")
            return 2
        }
        if options.help {
            output.standard(help(operation))
            return 0
        }
        if options.watch {
            // Watching a directory without a project would only repeat this error.
            guard (try? Container.discover(in: directory).isEmpty) == false else {
                output.error("lazyxcode \(operation.rawValue): No .xcworkspace or .xcodeproj in the current directory.")
                return 2
            }
            let watcher = ProjectWatcher(
                root: directory, runner: client.runner, excluding: [stateRoot, cacheRoot], debounce: watchDebounce,
                events: watchEvents)
            return await watch(
                options, directory: directory, watcher: watcher, client: client, stateRoot: stateRoot,
                cacheRoot: cacheRoot, output: output)
        }
        return await run(
            options, directory: directory, client: client, stateRoot: stateRoot, cacheRoot: cacheRoot, output: output)
    }

    /// Runs parsed options, as the command line and the MCP server do, and returns the exit status.
    @MainActor
    static func run(
        _ options: Options, directory: URL, client: XcodeClient = XcodeClient(), stateRoot: URL = Store.stateRoot,
        cacheRoot: URL = Store.cacheRoot, output: Output = Output()
    ) async -> Int32 {
        let operation = options.request.operation
        let json = options.json
        let reporter = Reporter(operation: operation, json: json, output: output)
        let socket = ControlSocket.url(for: directory, stateRoot: stateRoot)
        // Checking for the file first keeps the usual case, with no window open, from waiting on another task.
        if !options.standalone, FileManager.default.fileExists(atPath: socket.path) {
            if let (connection, hello) = await Task.detached(operation: { ControlConnection.connect(to: socket) }).value
            {
                if options.request.repetition == nil || hello.supportsTestRepetition == true,
                    operation != .run || hello.supportsLaunchSettings == true
                {
                    return await runInSession(
                        options.request, requester: options.requester, json: json, connection: connection,
                        reporter: reporter)
                }
                // Run locally if an older window would ignore repetition or launch settings.
                connection.close()
            }
        }
        do {
            let resolver = ActivityResolver(
                client: client, preferences: try Preferences.load(root: stateRoot), stateRoot: stateRoot,
                cacheRoot: cacheRoot)
            let container = try resolver.container(in: directory)
            try await client.checkEnvironment()
            let plan = try await resolver.plan(options.request, container: container)
            let manager = try BuildManager(
                store: ProjectStore(container: container, stateRoot: stateRoot, cacheRoot: cacheRoot), client: client)
            reporter.started(scheme: plan.scheme, configuration: plan.configuration, destination: plan.destination)
            let report = try await ActivityRunner(manager: manager).perform(
                plan, requester: options.requester, console: reporter.console, includeProduct: json,
                onLaunch: { reporter.launched(steps: $0.stepTimings(), diagnostics: $0.diagnostics) })
            return reporter.finished(report)
        } catch {
            return reporter.failed(ActivityFailure(error))
        }
    }

    /// Runs the activity now and again after each change that `watcher` reports, cancelling one still running.
    /// Returns 130 once cancelled, as by Ctrl-C.
    @MainActor
    static func watch(
        _ options: Options, directory: URL, watcher: ProjectWatcher, client: XcodeClient, stateRoot: URL,
        cacheRoot: URL, output: Output
    ) async -> Int32 {
        var once = options
        once.watch = false
        let operation = options.request.operation.rawValue
        let running = RunningFlag()
        func start() -> Task<Int32, Never> {
            running.value = true
            return Task {
                // The directory as given, not resolved, so it finds the same open lazyxcode as a plain command.
                let status = await run(
                    once, directory: directory, client: client, stateRoot: stateRoot, cacheRoot: cacheRoot,
                    output: output)
                if !Task.isCancelled {
                    running.value = false
                    output.standard("\nWatching for changes. Press Ctrl-C to stop.")
                }
                return status
            }
        }
        output.standard("Watching \(watcher.root) for changes. Press Ctrl-C to stop.")
        let changes = watcher.changes()
        var current = start()
        for await paths in changes {
            let what = paths.count == 1 ? paths[0] : "\(paths.count) files"
            output.standard("\n\(what) changed. \(running.value ? "Restarting" : "Starting") the \(operation)...")
            current.cancel()
            _ = await current.value
            guard !Task.isCancelled else { break }
            current = start()
        }
        guard Task.isCancelled else {
            output.error("lazyxcode \(operation): could not watch \(watcher.root) for changes")
            return await current.value
        }
        current.cancel()
        _ = await current.value
        return 130
    }

    @MainActor private final class RunningFlag {
        var value = false
    }

    /// Runs the request in the lazyxcode at the other end of `connection` and prints what it streams back.
    /// Cancelling the calling task cancels the activity there, then still waits for its result.
    @MainActor
    static func runInSession(
        _ request: ActivityRequest, requester: String, json: Bool, connection: ControlConnection,
        reporter: Reporter
    ) async -> Int32 {
        connection.send(.start(request, requester: requester, includeProduct: json))
        // Not a child task, so Ctrl-C doesn't end the loop before the cancelled result arrives. Off the main actor,
        // so a stdout that blocks can't keep the signal handlers on the main queue from running.
        let session = Task.detached {
            defer { connection.close() }
            for await message in connection.messages {
                switch message.type {
                case .started:
                    if let scheme = message.scheme, let destination = message.destination {
                        reporter.started(
                            scheme: scheme, configuration: message.configuration, destination: destination)
                    }
                case .console: if let data = message.data { reporter.console(data) }
                case .launched:
                    reporter.launched(steps: message.steps ?? [], diagnostics: message.diagnostics ?? [])
                case .result: if let report = message.report { return reporter.finished(report) }
                case .failure: if let failure = message.failure { return reporter.failed(failure) }
                default: break
                }
            }
            return reporter.failed(
                ActivityFailure(AppError("lazyxcode closed before the \(request.operation.rawValue) finished")))
        }
        return await withTaskCancellationHandler {
            await session.value
        } onCancel: {
            connection.send(.cancel)
        }
    }

    /// The `--json` document for a command that fails with `status` before an activity starts.
    static func failureJSON(_ error: any Error, status: Int32) -> String {
        var failure = ActivityFailure(error)
        failure.exitCode = status
        failure.status = status == 2 ? "usage_error" : status == 130 ? "cancelled" : "error"
        return failure.json
    }

    /// Cancels `task` on the first Ctrl-C or SIGTERM, which stops the activity and quits a running app. A second
    /// signal exits at once. Keep the returned sources alive while the task runs.
    @MainActor
    static func cancelOnSignals(_ task: Task<Int32, Never>) -> [any DispatchSourceSignal] {
        var received = 0
        return [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                received += 1
                switch received {
                case 1:
                    FileHandle.standardError.write(Data("\nStopping...\n".utf8))
                    task.cancel()
                case 2:
                    // Stopping kills Xcode's processes within a few seconds. Exiting first would leave them
                    // building into DerivedData that another build could then lease.
                    FileHandle.standardError.write(Data("Still stopping. Press Ctrl-C again to exit now.\n".utf8))
                default: exit(130)
                }
            }
            source.resume()
            return source
        }
    }
}
