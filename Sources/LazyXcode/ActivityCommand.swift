import Dispatch
import Foundation
import LazyXcodeCore

/// `lazyxcode build | run | test`: the TUI's build, run, and test from a plain shell, for scripts and coding agents.
/// The work happens in LazyXcodeCore's `ActivityResolver` and `ActivityRunner`, which the TUI shares.
enum ActivityCommand {
    static let operations: [String: LazyXcodeCore.Operation] = ["build": .build, "run": .run, "test": .test]

    static func help(_ operation: LazyXcodeCore.Operation) -> String {
        let test = operation == .test
        let summary =
            switch operation {
            case .run: "Build and run the app. App output streams until the app exits or you press Ctrl-C."
            case .test: "Build and run tests."
            default: "Build the scheme."
            }
        var lines = [
            "Usage: lazyxcode \(operation.rawValue) [--scheme <name>] [--destination <udid|name>]"
                + (test ? " [--only <test>]..." : "") + " [--json]",
            "",
            summary,
            "Uses the scheme and destination saved for the project in this directory, and shares its DerivedData",
            "and Activity history with lazyxcode, so a build after one in lazyxcode is incremental.",
            "",
            "  --scheme <name>             Use this scheme instead of the saved one",
            "  --destination <udid|name>   Use this destination instead of the saved one, by UDID or by name,",
            "                              such as \"iPhone 16\" or \"iPhone 16 (18.4)\"",
        ]
        if test {
            lines += [
                "  --only <test>               Run only this test target, class, or test, such as",
                "                              AppTests/LoginTests/testSignIn(). Repeat for more.",
            ]
        }
        lines += [
            "  --json                      Print one JSON document instead of concise text"
                + (operation == .run ? ". App output goes to stderr." : ""),
            "",
            "Flags apply to this command only. They don't change the saved choices.",
            "Exit status: 0 success, 1 build, test, or run failure, 2 usage error, 130 interrupted.",
        ]
        if operation == .run { lines.append("Stopping a running app with Ctrl-C or SIGTERM counts as success.") }
        return lines.joined(separator: "\n")
    }

    struct Options: Equatable {
        var request: ActivityRequest
        var json = false
        var help = false
    }

    struct UsageError: LocalizedError, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    static func parse(_ operation: LazyXcodeCore.Operation, _ arguments: [String]) throws(UsageError) -> Options {
        var options = Options(request: ActivityRequest(operation: operation))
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
                    guard index < arguments.endIndex, !arguments[index].hasPrefix("--") else {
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
            case "--only" where operation == .test: options.request.only.append(try value())
            case "--json" where inline == nil: options.json = true
            case "--help" where inline == nil, "-h": options.help = true
            default:
                throw UsageError(
                    flag == "--only"
                        ? "--only applies to lazyxcode test" : "unknown option \(arguments[index - 1])")
            }
        }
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
        /// The scheme and destination are chosen and the activity has started.
        case started(scheme: String, destination: Destination)
        /// A run's app has started.
        case launched
    }

    /// Runs the command and returns the exit status.
    @MainActor
    static func run(
        _ operation: LazyXcodeCore.Operation, _ arguments: [String], directory: URL,
        client: XcodeClient = XcodeClient(),
        stateRoot: URL = Store.stateRoot, cacheRoot: URL = Store.cacheRoot, output: Output = Output()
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
        func fail(_ error: any Error, status: Int32) -> Int32 {
            if json {
                output.standard(failureJSON(error, status: status))
            } else {
                output.error("lazyxcode \(operation.rawValue): \(error.localizedDescription)")
            }
            return status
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
            output.progress(.started(scheme: plan.scheme, destination: plan.destination))
            if !json {
                let verb = operation == .test ? "Testing" : operation == .run ? "Running" : "Building"
                output.standard("\(verb) \(plan.scheme) on \(plan.destination.label)...")
            }
            let report = try await ActivityRunner(manager: manager).perform(
                plan, console: { output.console($0, json) }, includeProduct: json,
                onLaunch: { summary in
                    output.progress(.launched)
                    guard !json else { return }
                    let build = ActivityReport.buildText(steps: summary.stepTimings(), diagnostics: summary.diagnostics)
                    output.standard((build.isEmpty ? "" : build + "\n\n") + "App console (Ctrl-C to stop):")
                })
            let launched = report.appLaunched == true
            output.standard(json ? report.json : (launched ? "\n" : "") + report.conciseText(includeBuild: !launched))
            return report.exitCode
        } catch let error as ActivityUsageError {
            return fail(error, status: 2)
        } catch is CancellationError {
            return fail(AppError("Cancelled"), status: 130)
        } catch {
            return fail(error, status: 1)
        }
    }

    static func failureJSON(_ error: any Error, status: Int32) -> String {
        struct Failure: Encodable {
            var status: String
            var exitCode: Int32
            var error: String
            var schemes: [String]?
            var destinations: [Destination]?
        }
        let usage = error as? ActivityUsageError
        let failure = Failure(
            status: status == 2 ? "usage_error" : status == 130 ? "cancelled" : "error", exitCode: status,
            error: usage?.message ?? error.localizedDescription,
            schemes: usage.flatMap { $0.schemes.isEmpty ? nil : $0.schemes },
            destinations: usage.flatMap { $0.destinations.isEmpty ? nil : $0.destinations })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(failure)) ?? Data("{}".utf8), as: UTF8.self)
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
