import Darwin
import Foundation
import Synchronization

public protocol CommandRunning: Sendable {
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

    func launch(_ process: Process) throws {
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
        let shouldEscalate = state.withLock { state in
            guard !state.cancelled else { return false }
            state.cancelled = true
            guard state.process != nil else { return false }
            signal(state, SIGTERM)
            return true
        }
        guard shouldEscalate else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [self] in
            state.withLock { state in
                signal(state, SIGKILL)
            }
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
