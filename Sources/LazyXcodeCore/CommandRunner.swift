import Darwin
import Foundation
import Synchronization

public protocol CommandRunning: Sendable {
    func debug(pid: pid_t) async throws
    func launchSuspended(_ executable: String, options: LaunchOptions, output: URL) throws -> pid_t

    @discardableResult
    func run(
        _ executable: String, _ arguments: [String],
        output: (@Sendable (Data) -> Void)?
    ) async throws -> Data

    @discardableResult
    func run(
        _ executable: String, _ arguments: [String], environment: [String: String],
        output: (@Sendable (Data) -> Void)?
    ) async throws -> Data

    /// Wait for `readyMessage` on stderr when provided. Interrupt on stop and wait for the file to finalize.
    func record(
        _ executable: String, _ arguments: [String], readyMessage: String?, until stop: AsyncStream<Void>,
        started: @escaping @Sendable () async -> Void) async throws
}

extension CommandRunning {
    public func debug(pid: pid_t) async throws { throw AppError("Interactive debugging unavailable") }
    public func launchSuspended(_ executable: String, options: LaunchOptions, output: URL) throws -> pid_t {
        throw AppError("Suspended launch unavailable")
    }

    public func run(
        _ executable: String, _ arguments: [String], environment: [String: String],
        output: (@Sendable (Data) -> Void)?
    ) async throws -> Data {
        guard environment.isEmpty else { throw AppError("This runner doesn't support a custom environment") }
        return try await run(executable, arguments, output: output)
    }

    public func record(
        _ executable: String, _ arguments: [String], readyMessage: String?, until stop: AsyncStream<Void>,
        started: @escaping @Sendable () async -> Void
    ) async throws {
        throw AppError("This runner does not support recording.")
    }

    @discardableResult
    public func run(_ executable: String, _ arguments: [String]) async throws -> Data {
        try await run(executable, arguments, output: nil)
    }
}

/// Owns one process across the launch/cancellation race. All process state is locked.
private final class ProcessHandle: Sendable {
    struct State {
        var process: Process?
        var processGroup: pid_t?
        var cancelled = false
    }
    let state = Mutex(State())
    static let running = Mutex<[ObjectIdentifier: ProcessHandle]>([:])

    func launch(_ process: Process) throws {
        Self.running.withLock { $0[ObjectIdentifier(self)] = self }
        try state.withLock { state in
            guard !state.cancelled else { throw CancellationError() }
            try process.run()
            state.process = process
            let pid = process.processIdentifier
            // Foundation gives subprocesses their own group. Never signal our own group.
            if getpgid(pid) == pid { state.processGroup = pid }
        }
    }

    func finish() {
        Self.running.withLock { $0[ObjectIdentifier(self)] = nil }
        state.withLock { state in
            state.process = nil
            state.processGroup = nil
        }
    }

    func interrupt() {
        state.withLock { state in
            if !state.cancelled { signal(state, SIGINT) }
        }
    }

    func cancel() {
        let descendants: [RunningProcesses.Identity]? = state.withLock { state in
            guard !state.cancelled else { return nil }
            state.cancelled = true
            guard let process = state.process else { return nil }
            // Find them first. Once their parent exits, nothing links them to it, and those in other process groups
            // would keep running, holding SwiftPM's locks and our pipes.
            let descendants = RunningProcesses.descendants(of: process.processIdentifier)
            signal(state, SIGTERM)
            for child in descendants where child.isRunning { _ = Darwin.kill(child.pid, SIGTERM) }
            return descendants
        }
        guard let descendants else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [self] in
            state.withLock { state in
                signal(state, SIGKILL)
            }
            for child in descendants where child.isRunning { _ = Darwin.kill(child.pid, SIGKILL) }
        }
    }

    private func signal(_ state: State, _ signal: Int32) {
        // Children can keep the pipes open after their parent exits.
        if let group = state.processGroup {
            _ = Darwin.kill(-group, signal)
        } else if let process = state.process, process.isRunning {
            _ = Darwin.kill(process.processIdentifier, signal)
        }
    }
}

public struct CommandRunner: CommandRunning {
    public init() {}

    /// Stops every xcodebuild, with the processes it started, without waiting for the tasks that run them. For when
    /// lazyxcode is ending and may not get to cancel those. Other commands, such as erasing a simulator, may have to
    /// finish.
    public static func stopXcodebuild() {
        for handle in ProcessHandle.running.withLock({ Array($0.values) }) {
            let executable = handle.state.withLock { $0.process?.executableURL?.lastPathComponent }
            if executable == "xcodebuild" { handle.cancel() }
        }
    }

    public static func childEnvironment(from base: [String: String] = ProcessInfo.processInfo.environment)
        -> [String: String]
    {
        var environment = base
        environment.removeValue(forKey: ProgramResume.tokenEnvironmentKey)
        environment.merge([
            "NSUnbufferedIO": "YES", "SIMCTL_CHILD_NSUnbufferedIO": "YES",
            "DEVICECTL_CHILD_NSUnbufferedIO": "YES",
        ]) { _, value in value }
        return environment
    }

    public func run(
        _ executable: String, _ arguments: [String],
        output: (@Sendable (Data) -> Void)?
    ) async throws -> Data {
        try await run(executable, arguments, output: output, recording: nil)
    }

    public func run(
        _ executable: String, _ arguments: [String], environment: [String: String],
        output: (@Sendable (Data) -> Void)?
    ) async throws -> Data {
        try await run(executable, arguments, environment: environment, output: output, recording: nil)
    }

    public func record(
        _ executable: String, _ arguments: [String], readyMessage: String?, until stop: AsyncStream<Void>,
        started: @escaping @Sendable () async -> Void
    ) async throws {
        let recording = Recording(readyMessage: readyMessage.map { Data($0.utf8) }, stop: stop, started: started)
        _ = try await run(executable, arguments, output: nil, recording: recording)
    }

    private struct Recording: Sendable {
        let readyMessage: Data?
        let stop: AsyncStream<Void>
        let started: @Sendable () async -> Void
    }

    private func run(
        _ executable: String, _ arguments: [String], environment: [String: String] = [:],
        output: (@Sendable (Data) -> Void)?, recording: Recording?
    ) async throws -> Data {
        let handle = ProcessHandle()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let data: Data = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { handle.finish() }
                    let process = Process()
                    process.executableURL = URL(
                        fileURLWithPath: executable.hasPrefix("/") ? executable : "/usr/bin/\(executable)")
                    process.arguments = arguments
                    process.environment = Self.childEnvironment().merging(environment) { _, value in value }
                    process.standardInput = FileHandle.nullDevice
                    let pipe = Pipe()
                    process.standardOutput = pipe
                    let errorPipe = output == nil ? Pipe() : nil
                    process.standardError = errorPipe ?? pipe
                    let errors = Mutex((first: Data(), tail: Data()))
                    let errorDrain = DispatchGroup()
                    do {
                        try handle.launch(process)
                        let ready = recording?.readyMessage.map { _ in AsyncStream<Void>.makeStream() }
                        let watcher = recording.map { recording in
                            Task {
                                if let ready {
                                    var signals = ready.stream.makeAsyncIterator()
                                    guard await signals.next() != nil else { return }
                                } else {
                                    // Give recorders without a readiness message time to install SIGINT handling.
                                    try await Task.sleep(for: .milliseconds(500))
                                }
                                try Task.checkCancellation()
                                await recording.started()
                                for await _ in recording.stop {
                                    handle.interrupt()
                                    try await Task.sleep(for: .seconds(15))
                                    handle.cancel()
                                    break
                                }
                            }
                        }
                        defer { watcher?.cancel() }
                        if let errorPipe {
                            errorDrain.enter()
                            DispatchQueue.global().async {
                                var waitingFor = recording?.readyMessage
                                defer {
                                    ready?.continuation.finish()
                                    errorDrain.leave()
                                    try? errorPipe.fileHandleForReading.close()
                                }
                                while true {
                                    let chunk = errorPipe.fileHandleForReading.availableData
                                    if chunk.isEmpty { break }
                                    errors.withLock { state in
                                        if state.first.count < 4096 {
                                            state.first.append(chunk.prefix(4096 - state.first.count))
                                        }
                                        state.tail.append(chunk)
                                        // The message can straddle reads. Check before trimming a large chunk.
                                        if let marker = waitingFor, state.tail.range(of: marker) != nil {
                                            waitingFor = nil
                                            ready?.continuation.yield()
                                        }
                                        if state.tail.count > 8192 { state.tail = state.tail.suffix(8192) }
                                    }
                                }
                            }
                        }
                        var captured = Data()
                        var tail = Data()
                        var overflow = false
                        while true {
                            let chunk = pipe.fileHandleForReading.availableData
                            if chunk.isEmpty { break }
                            if let output {
                                output(chunk)
                            } else if captured.count + chunk.count <= 32 * 1024 * 1024 {
                                captured.append(chunk)
                            } else {
                                overflow = true
                                handle.cancel()
                            }
                            tail.append(chunk)
                            if tail.count > 8192 { tail = tail.suffix(8192) }
                        }
                        process.waitUntilExit()
                        errorDrain.wait()
                        try pipe.fileHandleForReading.close()
                        if overflow { throw AppError("\(executable) output exceeded 32 MiB") }
                        if handle.state.withLock({ $0.cancelled }) { throw CancellationError() }
                        guard process.terminationStatus == 0 else {
                            let stderr = errors.withLock { state in
                                state.tail.starts(with: state.first)
                                    ? state.tail : state.first + Data("\n…\n".utf8) + state.tail
                            }
                            let output = String(decoding: tail + stderr, as: UTF8.self)
                            if process.terminationReason == .uncaughtSignal {
                                throw CommandSignaled(
                                    executable: executable, signal: process.terminationStatus, output: output)
                            }
                            throw AppError("\(executable) exited \(process.terminationStatus):\n\(output)")
                        }
                        continuation.resume(returning: captured)
                    } catch { continuation.resume(throwing: error) }
                }
            }
            try Task.checkCancellation()
            return data
        } onCancel: {
            handle.cancel()
        }
    }
}

/// A command that a signal stopped, such as an app that crashed.
public struct CommandSignaled: LocalizedError, Sendable {
    public var executable: String
    public var signal: Int32
    /// The end of the command's output.
    public var output: String
    public var errorDescription: String? {
        "\(executable) was stopped by \(CommandSignaled.describe(signal)):\n\(output)"
    }
    /// `signal 11 (SIGSEGV)`.
    public static func describe(_ signal: Int32) -> String {
        let names: [Int32: String] = [
            SIGHUP: "SIGHUP", SIGINT: "SIGINT", SIGQUIT: "SIGQUIT", SIGILL: "SIGILL", SIGTRAP: "SIGTRAP",
            SIGABRT: "SIGABRT", SIGEMT: "SIGEMT", SIGFPE: "SIGFPE", SIGKILL: "SIGKILL", SIGBUS: "SIGBUS",
            SIGSEGV: "SIGSEGV", SIGSYS: "SIGSYS", SIGPIPE: "SIGPIPE", SIGALRM: "SIGALRM", SIGTERM: "SIGTERM",
            SIGXCPU: "SIGXCPU", SIGXFSZ: "SIGXFSZ", SIGUSR1: "SIGUSR1", SIGUSR2: "SIGUSR2",
        ]
        return "signal \(signal)" + (names[signal].map { " (\($0))" } ?? "")
    }
}

/// Complete transcript on disk, bounded tail in memory. Producers never queue UI updates.
public final class ActivityLog: Sendable {
    struct State {
        var data = Data()
        var version = 0
        var failure: String?
        var handle: FileHandle
        var summary = BuildOutput()
    }
    private let state: Mutex<State>
    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            guard
                FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            else {
                throw AppError("Could not create activity log")
            }
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        state = Mutex(State(handle: handle))
    }
    deinit { state.withLock { try? $0.handle.close() } }
    public func append(_ data: Data) {
        state.withLock { state in
            var recorded = Data()
            var start = data.startIndex
            state.summary.append(data, at: Date()) { end, marker in
                recorded.append(data[start..<end])
                recorded.append(contentsOf: marker.utf8)
                start = end
            }
            recorded.append(data[start...])
            do { try state.handle.write(contentsOf: recorded) } catch { state.failure = error.localizedDescription }
            state.data.append(recorded)
            if state.data.count > 256 * 1024 { state.data = state.data.suffix(256 * 1024) }
            state.version += 1
        }
    }
    public var version: Int { state.withLock { $0.version } }
    public func finish() {
        state.withLock { state in
            var markers = state.summary.finish()
            if !markers.isEmpty && state.data.last != 10 { markers.insert(10, at: 0) }
            do { try state.handle.write(contentsOf: markers) } catch { state.failure = error.localizedDescription }
            state.data.append(markers)
            state.version += 1
        }
    }
    public func snapshot() -> (text: String, version: Int, error: String?) {
        state.withLock { (String(decoding: $0.data, as: UTF8.self), $0.version, $0.failure) }
    }
    public func summary() -> BuildOutput { state.withLock { $0.summary } }
}

extension CommandRunner {
    /// A terminal child stays in the foreground process group. A suspended app starts in its own group with
    /// both output streams going to the run's console file.
    static func spawn(
        _ argv: [String], name: String, environment: [String: String], terminal: Bool, suspendedOutput: URL? = nil
    ) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var flags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        if suspendedOutput != nil { flags |= POSIX_SPAWN_START_SUSPENDED }
        if !terminal {
            flags |= POSIX_SPAWN_SETPGROUP
            posix_spawnattr_setpgroup(&attributes, 0)
        }
        posix_spawnattr_setflags(&attributes, Int16(flags))
        var defaults = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for descriptor in Int32(0)...2 {
            if terminal {
                posix_spawn_file_actions_addinherit_np(&actions, descriptor)
            } else if let suspendedOutput, descriptor != STDIN_FILENO {
                posix_spawn_file_actions_addopen(&actions, descriptor, suspendedOutput.path, O_WRONLY | O_APPEND, 0)
            } else {
                posix_spawn_file_actions_addopen(
                    &actions, descriptor, "/dev/null", descriptor == 0 ? O_RDONLY : O_WRONLY, 0)
            }
        }

        let arguments = argv.map { strdup($0) } + [nil]
        let variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for pointer in arguments + variables { free(pointer) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, argv[0], &actions, &attributes, arguments, variables)
        guard result == 0 else {
            throw AppError("Could not start \(name): \(String(cString: strerror(result)))")
        }
        return pid
    }

    /// Waits for the process to exit without holding a thread, since a GUI editor such as `code -w` can stay open
    /// for hours. Returns its exit status, or 128 plus the signal that ended it.
    static func wait(_ pid: pid_t, terminateOnCancel: Bool = false) async -> Int32 {
        final class Watch: @unchecked Sendable {
            // Touched only on `queue`.
            var cancelled = false
            var source: (any DispatchSourceProcess)?
            var continuation: CheckedContinuation<Int32, Never>?
        }
        let queue = DispatchQueue(label: "lazyxcode.child-exit")
        let watch = Watch()
        // LLDB shares our foreground group. Signal only the child, serialized with waitpid so a
        // late cancellation cannot reach a reused PID.
        @Sendable func terminate() {
            guard watch.continuation != nil else { return }
            kill(pid, SIGTERM)
            queue.asyncAfter(deadline: .now() + 2) {
                if watch.continuation != nil { kill(pid, SIGKILL) }
            }
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    watch.continuation = continuation
                    @Sendable func reap(_ options: Int32) {
                        guard let continuation = watch.continuation else { return }
                        var status: Int32 = 0
                        var result = waitpid(pid, &status, options)
                        while result < 0 && errno == EINTR { result = waitpid(pid, &status, options) }
                        guard result != 0 else { return }
                        watch.continuation = nil
                        watch.source?.cancel()
                        watch.source = nil
                        let signal = status & 0x7F
                        continuation.resume(
                            returning: result < 0 ? -1 : signal == 0 ? (status >> 8) & 0xFF : 128 + signal)
                    }
                    let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
                    // Cover exits before registration, including cancellation before the wait started.
                    source.setRegistrationHandler { reap(WNOHANG) }
                    source.setEventHandler { reap(0) }
                    watch.source = source
                    source.activate()
                    if watch.cancelled { terminate() }
                }
            }
        } onCancel: {
            guard terminateOnCancel else { return }
            queue.async {
                watch.cancelled = true
                terminate()
            }
        }
    }
}
