import Foundation
import LazyXcodeCore
import Synchronization

/// The tools `lazyxcode mcp` offers. Each one runs the matching command, such as `lazyxcode build --json`, through the
/// same code, and returns what that command prints. So results, exit status, history, and saved choices behave the
/// same as on the command line.
enum MCPTools {
    /// Where the commands run, and the state they share with lazyxcode.
    struct Context: Sendable {
        var directory: URL
        var client = XcodeClient()
        var stateRoot = Store.stateRoot
        var cacheRoot = Store.cacheRoot
        /// How often a long call reports that it's still working, when nothing else happened.
        var heartbeat: Duration = .seconds(5)
    }

    static func all(_ context: Context) -> [MCPServer.Tool] {
        let lock = ActivityLock()
        return [
            activity(.build, context, lock: lock), activity(.run, context, lock: lock),
            activity(.test, context, lock: lock), last(context), activities(context), schemes(context),
            destinations(context),
        ]
    }

    static let instructions = """
        lazyxcode builds, runs, and tests the Xcode project in one directory with the scheme and destination saved in \
        lazyxcode, and shares DerivedData and Activity history with it. Each tool returns the JSON document that the \
        matching `lazyxcode <tool> --json` command prints. Call build or test after changing code. Use last to read a \
        result again without rebuilding, and schemes or destinations when a call reports a usage_error.
        """

    // MARK: - Tools

    private static let schemeProperty: JSONValue = .object([
        "type": "string", "description": "A scheme to use instead of the saved one. List them with the schemes tool.",
    ])
    private static let destinationProperty: JSONValue = .object([
        "type": "string",
        "description": .string(
            "A destination UDID or name to use instead of the saved one, such as \"iPhone 16\" (the newest OS) or "
                + "\"iPhone 16 (18.4)\". List them with the destinations tool."),
    ])

    static func activity(_ operation: LazyXcodeCore.Operation, _ context: Context, lock: ActivityLock)
        -> MCPServer.Tool
    {
        var properties: [String: JSONValue] = ["scheme": schemeProperty, "destination": destinationProperty]
        let title: String
        let description: String
        switch operation {
        case .test:
            title = "Run tests"
            description =
                "Build the scheme and run its tests, like `lazyxcode test --json`. Returns the status, test counts, "
                + "failed tests with their failure messages and source locations, build diagnostics, and the paths "
                + "to the log and .xcresult. Pass only to run some tests."
            properties["only"] = .object([
                "type": "array", "items": .object(["type": "string"]),
                "description":
                    "Run only these test targets, classes, or tests, such as AppTests/LoginTests/testSignIn().",
            ])
        case .run:
            title = "Build and run"
            description =
                "Build the scheme, install and launch the app, and wait until it exits, like `lazyxcode run --json`. "
                + "Pass stopAfter to quit the app that many seconds after it starts; a run you stop counts as "
                + "success. Cancelling the call also quits the app. Returns the run's JSON document with the end of "
                + "the app's console output added as console."
            properties["stopAfter"] = .object([
                "type": "number", "exclusiveMinimum": 0, "maximum": 86_400,
                "description":
                    "Quit the app this many seconds after it starts (its first console output), and return.",
            ])
        default:
            title = "Build"
            description =
                "Build the scheme for the destination, like `lazyxcode build --json`. Returns the status, build "
                + "phases with timings, diagnostics with source locations, and the paths to the log and the app."
        }
        return MCPServer.Tool(
            name: operation.rawValue, title: title, description: description, inputSchema: schema(properties),
            readOnly: false
        ) { arguments, progress in
            var options = ActivityCommand.Options(request: ActivityRequest(operation: operation), json: true)
            options.requester = "mcp"
            let stopAfter: Double?
            do {
                let arguments = try Arguments(arguments, allowed: Set(properties.keys))
                options.request.scheme = try arguments.string("scheme")
                options.request.destination = try arguments.string("destination")
                options.request.only = try arguments.strings("only")
                stopAfter = try arguments.seconds("stopAfter")
            } catch {
                return usage(error)
            }
            return await perform(
                operation, options, context: context, lock: lock, progress: progress, stopAfter: stopAfter)
        }
    }

    static func last(_ context: Context) -> MCPServer.Tool {
        let properties: [String: JSONValue] = [
            "kind": .object([
                "type": "string", "enum": .array(["build", "run", "test"]),
                "description": "Show the most recent activity of this kind.",
            ]),
            "id": .object([
                "type": "string", "description": "Show this activity. A unique start of its ID is enough.",
            ]),
        ]
        return MCPServer.Tool(
            name: "last", title: "Latest result",
            description:
                "The latest build, run, or test of the project, whether lazyxcode, the command line, or this server "
                + "ran it, like `lazyxcode last --json`. Same document as build, run, and test return. While one is "
                + "still in progress, status is running, phase is its current phase, such as building, and exitCode is "
                + "null. When a run's app crashed, status is crashed and crash has the exception type, termination "
                + "reason, the crashed thread's frames (inApp marks the app's own, with file and line), and the crash "
                + "report's path.",
            inputSchema: schema(properties), readOnly: true
        ) { arguments, _ in
            var options = HistoryCommand.Options(json: true)
            do {
                let arguments = try Arguments(arguments, allowed: Set(properties.keys))
                if let kind = try arguments.string("kind") {
                    guard let operation = LazyXcodeCore.Operation(rawValue: kind.lowercased()),
                        operation != .discoverTests
                    else { throw UsageError("kind must be build, run, or test, not \(kind)") }
                    options.kind = operation
                }
                options.id = try arguments.string("id")
            } catch {
                return usage(error)
            }
            return await capture { output in
                await HistoryCommand.run(
                    .last, options, directory: context.directory, client: context.client,
                    stateRoot: context.stateRoot, cacheRoot: context.cacheRoot, output: output)
            }
        }
    }

    static func activities(_ context: Context) -> MCPServer.Tool {
        let properties: [String: JSONValue] = [
            "limit": .object(["type": "integer", "minimum": 1, "description": "List at most this many. Default 20."])
        ]
        return MCPServer.Tool(
            name: "activities", title: "Recent activities",
            description:
                "The project's recent builds, runs, and tests, newest first, with their IDs, status, scheme, "
                + "destination, times, and paths, like `lazyxcode activities --json`. Pass an ID to last for details.",
            inputSchema: schema(properties), readOnly: true
        ) { arguments, _ in
            var options = HistoryCommand.Options(json: true)
            do {
                let arguments = try Arguments(arguments, allowed: Set(properties.keys))
                options.limit = try arguments.count("limit") ?? options.limit
            } catch {
                return usage(error)
            }
            return await capture { output in
                await HistoryCommand.run(
                    .activities, options, directory: context.directory, client: context.client,
                    stateRoot: context.stateRoot, cacheRoot: context.cacheRoot, output: output)
            }
        }
    }

    static func schemes(_ context: Context) -> MCPServer.Tool {
        MCPServer.Tool(
            name: "schemes", title: "List schemes",
            description:
                "The project's shared schemes, and the saved one that build, run, and test use without a scheme, "
                + "like `lazyxcode schemes --json`.",
            inputSchema: schema([:]), readOnly: true
        ) { arguments, _ in
            do { _ = try Arguments(arguments, allowed: []) } catch { return usage(error) }
            return await capture { output in
                await DiscoveryCommand.run(
                    .schemes, DiscoveryCommand.Options(json: true), directory: context.directory,
                    client: context.client, stateRoot: context.stateRoot, cacheRoot: context.cacheRoot, output: output
                )
            }
        }
    }

    static func destinations(_ context: Context) -> MCPServer.Tool {
        let properties: [String: JSONValue] = ["scheme": schemeProperty]
        return MCPServer.Tool(
            name: "destinations", title: "List destinations",
            description:
                "The simulators, devices, and Macs Xcode can build the scheme for now, with the UDIDs and names the "
                + "destination argument accepts, and the saved one, like `lazyxcode destinations --json`. Asking "
                + "Xcode takes a few seconds.",
            inputSchema: schema(properties), readOnly: true
        ) { arguments, _ in
            var options = DiscoveryCommand.Options(json: true)
            do {
                let arguments = try Arguments(arguments, allowed: Set(properties.keys))
                options.scheme = try arguments.string("scheme")
            } catch {
                return usage(error)
            }
            return await capture { output in
                await DiscoveryCommand.run(
                    .destinations, options, directory: context.directory, client: context.client,
                    stateRoot: context.stateRoot, cacheRoot: context.cacheRoot, output: output)
            }
        }
    }

    // MARK: - Running commands

    /// Runs a build, run, or test, reporting progress while it works. Cancelling the call stops the activity and
    /// waits for it to end. One runs at a time, so two calls can't build into or launch on the same destination at
    /// once the way the TUI prevents.
    @MainActor
    private static func perform(
        _ operation: LazyXcodeCore.Operation, _ options: ActivityCommand.Options, context: Context,
        lock: ActivityLock, progress: MCPServer.Progress, stopAfter: Double?
    ) async -> MCPServer.ToolResult {
        if !lock.tryAcquire() {
            progress("Waiting for the build, run, or test that's running to finish")
            guard await lock.acquire() else {
                return result(status: 130, text: ActivityCommand.failureJSON(AppError("Cancelled"), status: 130))
            }
        }
        defer { lock.release() }
        let console = ConsoleTail()
        let ticker = ProgressTicker(operation, progress: progress)
        let command = Mutex<Task<Int32, Never>?>(nil)
        let stopper = stopAfter.map { StopTimer(after: .seconds($0)) { command.withLock { $0?.cancel() } } }
        let standard = Mutex("")
        var output = ActivityCommand.Output(
            standard: { line in standard.withLock { $0 += line + "\n" } },
            error: { line in FileHandle.standardError.write(Data(("lazyxcode mcp: " + line + "\n").utf8)) },
            console: { data, _ in
                console.append(data)
                ticker.console(data)
                stopper?.appPrinted()
            })
        output.progress = { event in
            ticker.update(event)
            if event == .launched { stopper?.launching() }
        }
        let task = Task { @MainActor [output] in
            await ActivityCommand.run(
                options, directory: context.directory, client: context.client, stateRoot: context.stateRoot,
                cacheRoot: context.cacheRoot, output: output)
        }
        command.withLock { $0 = task }
        let ticking = progress.enabled ? Task { await ticker.tick(every: context.heartbeat) } : nil
        let status = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        ticking?.cancel()
        ticker.flush(final: true)
        stopper?.cancel()
        var result = result(status: status, text: standard.withLock { $0 })
        if operation == .run, let tail = console.lines() {
            result.more.append(
                (tail.truncated ? "App console (last \(tail.lines.count) lines):\n" : "App console:\n")
                    + tail.lines.joined(separator: "\n"))
            // For clients that read only structured content.
            if case .object(var document) = result.structured {
                document["console"] = .string(tail.lines.joined(separator: "\n"))
                result.structured = .object(document)
            }
        }
        return result
    }

    /// Runs a quick command and returns what it printed.
    @MainActor
    private static func capture(_ body: (ActivityCommand.Output) async -> Int32) async -> MCPServer.ToolResult {
        let standard = Mutex("")
        let status = await body(
            ActivityCommand.Output(
                standard: { line in standard.withLock { $0 += line + "\n" } },
                error: { line in FileHandle.standardError.write(Data(("lazyxcode mcp: " + line + "\n").utf8)) },
                console: { _, _ in }))
        return result(status: status, text: standard.withLock { $0 })
    }

    private static func result(status: Int32, text: String) -> MCPServer.ToolResult {
        let text = text.trimmingCharacters(in: .newlines)
        let structured = (try? JSONValue.decode(Data(text.utf8))).flatMap { $0.object.isEmpty ? nil : $0 }
        return MCPServer.ToolResult(text: text, structured: structured, isError: status != 0)
    }

    /// A bad argument, reported like a command-line usage error so the agent can correct it.
    private static func usage(_ error: any Error) -> MCPServer.ToolResult {
        result(status: 2, text: ActivityCommand.failureJSON(error, status: 2))
    }

    private static func schema(_ properties: [String: JSONValue]) -> JSONValue {
        .object(["type": "object", "properties": .object(properties), "additionalProperties": .bool(false)])
    }

    // MARK: - Helpers

    typealias UsageError = ActivityCommand.UsageError

    /// Checks a call's arguments the way the command line checks its flags.
    struct Arguments {
        let values: [String: JSONValue]
        init(_ values: [String: JSONValue], allowed: Set<String>) throws(UsageError) {
            if let unknown = values.keys.sorted().first(where: { !allowed.contains($0) }) {
                throw UsageError("unknown argument \(unknown)")
            }
            self.values = values
        }
        func string(_ key: String) throws(UsageError) -> String? {
            switch values[key] ?? .null {
            case .null: return nil
            case .string(let text) where !text.trimmingCharacters(in: .whitespaces).isEmpty:
                return text.trimmingCharacters(in: .whitespaces)
            default: throw UsageError("\(key) must be a non-empty string")
            }
        }
        /// An array of strings, or one string.
        func strings(_ key: String) throws(UsageError) -> [String] {
            switch values[key] ?? .null {
            case .null: return []
            case .string: return try string(key).map { [$0] } ?? []
            case .array(let items):
                return try items.map { item throws(UsageError) in
                    guard case .string(let text) = item, !text.trimmingCharacters(in: .whitespaces).isEmpty else {
                        throw UsageError("\(key) must be an array of non-empty strings")
                    }
                    return text.trimmingCharacters(in: .whitespaces)
                }
            default: throw UsageError("\(key) must be an array of non-empty strings")
            }
        }
        func count(_ key: String) throws(UsageError) -> Int? {
            switch values[key] ?? .null {
            case .null: return nil
            case .number(let number) where number >= 1 && number.rounded() == number && number < 1e9:
                return Int(number)
            default: throw UsageError("\(key) must be a positive integer")
            }
        }
        func seconds(_ key: String) throws(UsageError) -> Double? {
            switch values[key] ?? .null {
            case .null: return nil
            case .number(let number) where number > 0 && number <= 86_400: return number
            default: throw UsageError("\(key) must be a number of seconds greater than 0 and at most 86400")
            }
        }
    }

    /// Quits a run's app `stopAfter` seconds after it starts. lazyxcode reports a launch before `simctl` or
    /// `devicectl` starts the app, and those block while it runs, so the app's first output, such as the PID they
    /// print, marks the start. An app that prints nothing gets `allowance` to start.
    final class StopTimer: Sendable {
        static let allowance: Duration = .seconds(30)
        private let duration: Duration
        private let stop: @Sendable () -> Void
        private let state = Mutex((launching: false, timers: [Task<Void, Never>](), started: false))

        init(after duration: Duration, stop: @escaping @Sendable () -> Void) {
            self.duration = duration
            self.stop = stop
        }

        func launching() {
            state.withLock { state in
                guard !state.launching else { return }
                state.launching = true
                state.timers.append(start(after: Self.allowance + duration))
            }
        }

        func appPrinted() {
            state.withLock { state in
                guard state.launching, !state.started else { return }
                state.started = true
                for timer in state.timers { timer.cancel() }
                state.timers = [start(after: duration)]
            }
        }

        func cancel() {
            state.withLock { state in
                for timer in state.timers { timer.cancel() }
            }
        }

        private func start(after delay: Duration) -> Task<Void, Never> {
            Task { [stop] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                stop()
            }
        }
    }

    /// The end of a run's app console, for the call's result.
    final class ConsoleTail: Sendable {
        static let maximumBytes = 64 * 1024
        static let maximumLines = 200
        private let state = Mutex((data: Data(), dropped: false))
        func append(_ chunk: Data) {
            state.withLock { state in
                state.data.append(chunk)
                if state.data.count > Self.maximumBytes {
                    state.data.removeFirst(state.data.count - Self.maximumBytes)
                    state.dropped = true
                }
            }
        }
        /// The last lines, and whether earlier ones were left out, or nil when the app printed nothing.
        func lines() -> (lines: [String], truncated: Bool)? {
            let (data, dropped) = state.withLock { ($0.data, $0.dropped) }
            var lines = String(decoding: data, as: UTF8.self).split(
                omittingEmptySubsequences: false, whereSeparator: \.isNewline
            ).map(String.init)
            if lines.last == "" { lines.removeLast() }
            // The oldest kept line was probably cut.
            if dropped, lines.count > 1 { lines.removeFirst() }
            guard !lines.isEmpty else { return nil }
            return (Array(lines.suffix(Self.maximumLines)), dropped || lines.count > Self.maximumLines)
        }
    }

    /// Turns an activity's milestones and app output into progress notifications, and says it's still working when
    /// nothing else happened for a while, so clients that time out idle calls keep waiting.
    final class ProgressTicker: Sendable {
        private struct State {
            var status: String
            var console = Data()
            var lastReport = ContinuousClock.now
        }
        private let progress: MCPServer.Progress
        private let started = ContinuousClock.now
        private let state: Mutex<State>
        private let noun: String

        init(_ operation: LazyXcodeCore.Operation, progress: MCPServer.Progress) {
            self.progress = progress
            noun = operation == .test ? "Testing" : operation == .run ? "Running" : "Building"
            state = Mutex(State(status: "Choosing the scheme and destination"))
        }

        func update(_ event: ActivityCommand.Progress) {
            guard progress.enabled else { return }
            let status =
                switch event {
                case .started(let scheme, let destination): "\(noun) \(scheme) on \(destination.label)"
                case .launched: "The app is running"
                }
            state.withLock { $0.status = status }
            report(status)
        }

        func console(_ data: Data) {
            guard progress.enabled else { return }
            state.withLock { $0.console.append(data) }
        }

        /// Sends pending app output every second, and the status after `interval` with nothing sent.
        func tick(every interval: Duration) async {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                let (status, quiet) = state.withLock {
                    ($0.status, $0.console.isEmpty && ContinuousClock.now - $0.lastReport >= interval)
                }
                if quiet {
                    let elapsed = Int((ContinuousClock.now - started).components.seconds)
                    report("\(status) (\(elapsed)s)")
                } else {
                    flush()
                }
            }
        }

        /// Sends app output that hasn't been sent yet. Until the `final` flush, a character split between two
        /// chunks waits for the rest of it.
        func flush(final: Bool = false) {
            let bytes = state.withLock { state in
                let end = final ? state.console.count : Self.completeUTF8Length(state.console)
                defer { state.console = Data(state.console.dropFirst(end)) }
                return Data(state.console.prefix(end))
            }
            let console = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
            guard !console.isEmpty else { return }
            // Keep notifications small. The result has the end of the output anyway.
            report(console.count > 4000 ? "…" + console.suffix(4000) : console)
        }

        /// The length of `data` without a UTF-8 sequence that is cut off at its end.
        static func completeUTF8Length(_ data: Data) -> Int {
            let bytes = [UInt8](data.suffix(4))
            for (offset, byte) in bytes.enumerated().reversed() where byte & 0b1100_0000 != 0b1000_0000 {
                let length = byte < 0xC0 ? 1 : byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : 4
                let cut = bytes.count - offset < length
                return data.count - (cut ? bytes.count - offset : 0)
            }
            return data.count
        }

        private func report(_ message: String) {
            state.withLock { $0.lastReport = .now }
            progress(message)
        }
    }
}

/// Lets one build, run, or test call run at a time. Later calls wait their turn, in order.
@MainActor
final class ActivityLock {
    private var busy = false
    private var waiters: [(id: Int, continuation: CheckedContinuation<Bool, Never>)] = []
    private var nextID = 0

    func tryAcquire() -> Bool {
        guard !busy else { return false }
        busy = true
        return true
    }

    /// Waits for the lock. Returns false, without the lock, if the calling task is cancelled while it waits.
    func acquire() async -> Bool {
        if tryAcquire() { return true }
        nextID += 1
        let id = nextID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { @MainActor in self.abandon(id) }
        }
    }

    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func abandon(_ id: Int) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}
