import Darwin
import Dispatch
import Foundation
import Synchronization

/// A per-user Unix domain socket through which other processes start builds, runs, and tests in an open lazyxcode,
/// so the activity shows live in its Activity pane and either side can cancel it. The command line uses it, and the
/// MCP server can too.
///
/// The protocol is newline-delimited JSON, one `ControlMessage` per line:
/// 1. The server sends `hello` when it accepts a connection.
/// 2. The client sends `start` with an `ActivityRequest`.
/// 3. The server sends `started` once the activity is in the Activity history, `console` with a run's app output as
///    it arrives, and `launched` with the build summary when a run's app starts. It ends with one `result` or
///    `failure`, then closes the connection.
/// 4. The client cancels the activity by sending `cancel`, or by closing the connection. A `result` with status
///    `cancelled` still follows a `cancel`.
public enum ControlSocket {
    /// The protocol version in `hello`. A client that doesn't support it runs on its own instead.
    /// Version 2 added a request's configuration, which a version 1 window would quietly ignore.
    public static let version = 2

    /// The socket of a lazyxcode open in `directory`: `sockets/<hash>.sock` under the state root. `sun_path` holds
    /// only 103 bytes, so a deep state root falls back to a private directory in the per-user temporary directory.
    public static func url(for directory: URL, stateRoot: URL = Store.stateRoot) -> URL {
        let key = canonicalPath(directory)
        let preferred = stateRoot.appendingPathComponent("sockets/\(Store.shortHash(key)).sock")
        if preferred.path.utf8.count < maximumPathBytes { return preferred }
        return userTemporaryDirectory.appendingPathComponent(
            "lazyxcode-\(getuid())/\(Store.shortHash(stateRoot.standardizedFileURL.path + "\0" + key)).sock")
    }

    /// The directory as both sides of the socket name it, with symbolic links resolved.
    public static func canonicalPath(_ directory: URL) -> String {
        directory.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static var maximumPathBytes: Int { MemoryLayout.size(ofValue: sockaddr_un().sun_path) }

    /// The per-user temporary directory from the system, not `TMPDIR`, which agents and sandboxes often change.
    static var userTemporaryDirectory: URL {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        guard length > 1, length <= buffer.count else { return FileManager.default.temporaryDirectory }
        let path = String(decoding: buffer.prefix(length - 1).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Calls `body` with a socket address for `path`, or returns nil if the path is too long for one.
    static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count < maximumPathBytes else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func errorText() -> String { String(cString: strerror(errno)) }
}

/// One line of the control protocol. `type` says which of the optional fields are set.
public struct ControlMessage: Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case hello, start, cancel, started, console, launched, result, failure
    }
    public var type: Kind
    /// `hello`: the protocol version, the directory the server serves, and its process.
    public var version: Int?
    public var supportsLaunchSettings: Bool?
    public var supportsTestRepetition: Bool?
    public var directory: String?
    public var processID: Int32?
    /// `start`: what to run, who asks, shown next to the activity, and whether to find a build's app path.
    public var request: ActivityRequest?
    public var requester: String?
    public var includeProduct: Bool?
    /// `started`: the activity in the Activity history, and the scheme, configuration, and destination it resolved
    /// to.
    public var activityID: String?
    public var scheme: String?
    public var configuration: String?
    public var destination: Destination?
    /// `console`: app output during a run, base64 in JSON.
    public var data: Data?
    /// `launched`: the build's phases and diagnostics when a run's app starts.
    public var steps: [StepTiming]?
    public var diagnostics: [Diagnostic]?
    /// `result`: the finished activity, the same report `--json` prints.
    public var report: ActivityReport?
    /// `failure`: why the activity couldn't start or finish.
    public var failure: ActivityFailure?

    public init(_ type: Kind) { self.type = type }

    public static func hello(directory: String) -> ControlMessage {
        var message = ControlMessage(.hello)
        message.version = ControlSocket.version
        message.supportsLaunchSettings = true
        message.supportsTestRepetition = true
        message.directory = directory
        message.processID = ProcessInfo.processInfo.processIdentifier
        return message
    }
    public static func start(_ request: ActivityRequest, requester: String, includeProduct: Bool = false)
        -> ControlMessage
    {
        var message = ControlMessage(.start)
        message.request = request
        message.requester = requester
        message.includeProduct = includeProduct
        return message
    }
    public static let cancel = ControlMessage(.cancel)
    public static func started(
        activityID: String, scheme: String, configuration: String? = nil, destination: Destination
    ) -> ControlMessage {
        var message = ControlMessage(.started)
        message.activityID = activityID
        message.scheme = scheme
        message.configuration = configuration
        message.destination = destination
        return message
    }
    public static func console(_ data: Data) -> ControlMessage {
        var message = ControlMessage(.console)
        message.data = data
        return message
    }
    public static func launched(_ summary: BuildOutput) -> ControlMessage {
        var message = ControlMessage(.launched)
        message.steps = summary.stepTimings()
        message.diagnostics = summary.diagnostics
        return message
    }
    public static func result(_ report: ActivityReport) -> ControlMessage {
        var message = ControlMessage(.result)
        message.report = report
        return message
    }
    public static func failure(_ failure: ActivityFailure) -> ControlMessage {
        var message = ControlMessage(.failure)
        message.failure = failure
        return message
    }

    func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard var data = try? encoder.encode(self) else { return nil }
        data.append(0x0A)
        return data
    }

    /// Nil for a line that isn't a message this version knows, which the reader skips.
    static func decode(_ line: Data) -> ControlMessage? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ControlMessage.self, from: line)
    }
}

/// One end of a control socket connection. Messages arrive in `messages`, which ends when either side closes the
/// connection. Nothing here blocks: a peer that stops reading can't keep this side from reading its `cancel`,
/// closing, or quitting.
public final class ControlConnection: @unchecked Sendable {
    /// The messages received, in order. Console output beyond `maximumBacklogBytes` that hasn't been taken from
    /// here yet is dropped, so a reader that falls behind can't grow memory. Other messages are always kept.
    public struct Messages: AsyncSequence, Sendable {
        public typealias Element = ControlMessage
        let stream: AsyncStream<ControlMessage>
        let backlog: Backlog
        public struct AsyncIterator: AsyncIteratorProtocol {
            var base: AsyncStream<ControlMessage>.AsyncIterator
            let backlog: Backlog
            public mutating func next() async -> ControlMessage? {
                let message = await base.next()
                if let message { backlog.taken(message) }
                return message
            }
            public mutating func next(isolation actor: isolated (any Actor)?) async -> ControlMessage? {
                let message = await base.next(isolation: actor)
                if let message { backlog.taken(message) }
                return message
            }
        }
        public func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(base: stream.makeAsyncIterator(), backlog: backlog)
        }
    }

    /// Console bytes received but not yet taken from `messages`.
    final class Backlog: Sendable {
        let bytes = Mutex(0)
        /// Whether to deliver `message`, counting it if so.
        func admit(_ message: ControlMessage) -> Bool {
            guard message.type == .console else { return true }
            let size = message.data?.count ?? 0
            return bytes.withLock { total in
                guard total + size <= ControlConnection.maximumBacklogBytes else { return false }
                total += size
                return true
            }
        }
        func taken(_ message: ControlMessage) {
            if message.type == .console { bytes.withLock { $0 -= message.data?.count ?? 0 } }
        }
    }

    public let messages: Messages
    private let continuation: AsyncStream<ControlMessage>.Continuation
    private let backlog = Backlog()
    private let descriptor: Int32
    private let drainTimeout: Duration
    /// Reading, writing, and closing all happen here. The state below is touched only on this queue.
    private let queue = DispatchQueue(label: "lazyxcode.control.connection")
    private var reader: (any DispatchSourceRead)?
    private var writer: (any DispatchSourceWrite)?
    /// Whether `writer` is resumed, which it is only while the socket is full.
    private var waitingToWrite = false
    /// The descriptor is closed once both sources are cancelled.
    private var openSources = 2
    private var inbox: Data
    private var outbox = Data()
    private var closing = false
    private var finished = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// A longer line is a broken or hostile peer, and closes the connection.
    static let maximumLineBytes = 64 * 1024 * 1024
    /// Console output is dropped while this much waits to be written to a peer that has stopped reading. The
    /// activity's log in the window keeps all of it.
    static let maximumOutboxBytes = 4 * 1024 * 1024
    static let maximumBacklogBytes = 8 * 1024 * 1024

    /// Takes ownership of a connected socket. `buffered` holds bytes already read from it. Closing gives up on
    /// unwritten messages after `drainTimeout`, so a peer that never reads can't hold the connection open.
    init(descriptor: Int32, buffered: Data = Data(), drainTimeout: Duration = .seconds(5)) {
        self.descriptor = descriptor
        self.drainTimeout = drainTimeout
        inbox = buffered
        let (stream, continuation) = AsyncStream.makeStream(of: ControlMessage.self)
        messages = Messages(stream: stream, backlog: backlog)
        self.continuation = continuation
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        let writer = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
        // The handlers keep the connection alive until it finishes. Cancelling the sources releases them.
        reader.setEventHandler { [self] in receive() }
        writer.setEventHandler { [self] in flush() }
        reader.setCancelHandler { [self] in sourceCancelled() }
        writer.setCancelHandler { [self] in sourceCancelled() }
        queue.async { [self] in
            self.reader = reader
            self.writer = writer
            deliver()
            reader.resume()
        }
    }

    /// Connects to the lazyxcode serving `url` and reads its `hello`. Returns nil if none answers in time, as when
    /// the socket is stale, the window is suspended, or it speaks another protocol version.
    public static func connect(to url: URL, timeout: Duration = .seconds(2)) -> (
        connection: ControlConnection, hello: ControlMessage
    )? {
        let path = url.path
        var info = stat()
        // Only a socket this user owns. Its directory is private too, so no one else can stand in for lazyxcode.
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else { return nil }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        guard ControlSocket.withAddress(path, { Darwin.connect(descriptor, $0, $1) }) == 0 else {
            Darwin.close(descriptor)
            return nil
        }
        var buffer = Data()
        let deadline = ContinuousClock.now + timeout
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.firstIndex(of: 0x0A) == nil {
            let remaining = deadline - .now
            let milliseconds =
                remaining.components.seconds * 1000 + remaining.components.attoseconds / 1_000_000_000_000_000
            var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = milliseconds > 0 ? poll(&request, 1, Int32(milliseconds)) : 0
            if ready < 0 && errno == EINTR { continue }
            let count = ready > 0 ? read(descriptor, &chunk, chunk.count) : 0
            guard count > 0, buffer.count < 64 * 1024 else {
                Darwin.close(descriptor)
                return nil
            }
            buffer.append(contentsOf: chunk[..<count])
        }
        let newline = buffer.firstIndex(of: 0x0A)!
        guard let hello = ControlMessage.decode(buffer[..<newline]), hello.type == .hello,
            hello.version == ControlSocket.version
        else {
            Darwin.close(descriptor)
            return nil
        }
        return (ControlConnection(descriptor: descriptor, buffered: Data(buffer[(newline + 1)...])), hello)
    }

    /// Queues `message` to go out after those sent before it. Messages sent after closing are dropped.
    public func send(_ message: ControlMessage) {
        guard let data = message.encoded() else { return }
        queue.async { [self] in
            guard !closing else { return }
            if message.type == .console && outbox.count + data.count > Self.maximumOutboxBytes { return }
            outbox.append(data)
            flush()
        }
    }

    /// Ends `messages` and closes the connection once the messages already sent are written, or the drain
    /// timeout passes.
    public func close() { queue.async { [self] in beginClosing() } }

    /// Closes the connection like `close`, and returns once it is closed.
    public func closeAfterSending() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if finished { return done.resume() }
                waiters.append(done)
                beginClosing()
            }
        }
    }

    private func beginClosing() {
        guard !closing else { return }
        closing = true
        continuation.finish()
        if outbox.isEmpty { return finish() }
        let (seconds, attoseconds) = drainTimeout.components
        queue.asyncAfter(deadline: .now() + Double(seconds) + Double(attoseconds) / 1e18) { [self] in finish() }
    }

    private func flush() {
        while !finished && !outbox.isEmpty {
            let count = outbox.withUnsafeBytes { write(descriptor, $0.baseAddress!, $0.count) }
            if count > 0 {
                outbox.removeFirst(count)
            } else if count < 0 && errno == EAGAIN {
                // Full: the writer calls back once the peer reads.
                if !waitingToWrite {
                    waitingToWrite = true
                    writer?.resume()
                }
                return
            } else if count >= 0 || errno != EINTR {
                return finish()
            }
        }
        if waitingToWrite && !finished {
            waitingToWrite = false
            writer?.suspend()
        }
        if closing { finish() }
    }

    private func receive() {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        let count = read(descriptor, &chunk, chunk.count)
        if count > 0 {
            inbox.append(contentsOf: chunk[..<count])
            deliver()
        } else if count == 0 || errno != EINTR && errno != EAGAIN {
            finish()
        }
    }

    private func deliver() {
        while !closing, let newline = inbox.firstIndex(of: 0x0A) {
            let line = inbox[inbox.startIndex..<newline]
            if let message = ControlMessage.decode(line), backlog.admit(message) { continuation.yield(message) }
            inbox.removeSubrange(inbox.startIndex...newline)
        }
        if inbox.count > Self.maximumLineBytes { finish() }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        closing = true
        continuation.finish()
        outbox = Data()
        reader?.cancel()
        // A suspended source never runs its cancel handler.
        if !waitingToWrite {
            waitingToWrite = true
            writer?.resume()
        }
        writer?.cancel()
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    private func sourceCancelled() {
        openSources -= 1
        if openSources == 0 { Darwin.close(descriptor) }
    }
}

/// Listens on the control socket of a lazyxcode window and hands each connection from the same user to `accept`,
/// after sending `hello`. The socket and its directory are readable and writable only by the current user.
public final class ControlServer: Sendable {
    public let url: URL
    private let source: any DispatchSourceRead
    private let device: dev_t
    private let inode: ino_t

    public struct InUse: LocalizedError {
        public var errorDescription: String? { "Another lazyxcode is already open in this directory" }
    }

    /// Replaces a stale socket, one with nothing answering. Throws `InUse` if another lazyxcode answers.
    /// `drainTimeout` bounds how long closing a connection waits for a client that has stopped reading.
    public init(
        url: URL, directory: String, drainTimeout: Duration = .seconds(5),
        accept: @escaping @Sendable (ControlConnection) -> Void
    ) throws {
        self.url = url
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
            chmod(folder.path, 0o700) == 0
        else { throw AppError("Can't use \(folder.path) for the control socket") }
        // Two windows opening at once must not both find no server and then unlink each other's socket.
        let (descriptor, socketInfo) = try Store.withLock(Self.lockURL(url)) { () throws -> (Int32, stat) in
            if let (existing, _) = ControlConnection.connect(to: url, timeout: .milliseconds(500)) {
                existing.close()
                throw InUse()
            }
            unlink(url.path)
            let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            guard descriptor >= 0 else {
                throw AppError("Can't create the control socket: \(ControlSocket.errorText())")
            }
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
            var info = stat()
            guard ControlSocket.withAddress(url.path, { bind(descriptor, $0, $1) }) == 0,
                chmod(url.path, 0o600) == 0, listen(descriptor, 16) == 0, lstat(url.path, &info) == 0
            else {
                let reason = ControlSocket.errorText()
                Darwin.close(descriptor)
                unlink(url.path)
                throw AppError("Can't listen on \(url.path): \(reason)")
            }
            return (descriptor, info)
        }
        info = socketInfo
        device = info.st_dev
        inode = info.st_ino
        let source = DispatchSource.makeReadSource(
            fileDescriptor: descriptor, queue: DispatchQueue(label: "lazyxcode.control.server"))
        source.setEventHandler {
            while true {
                let client = Darwin.accept(descriptor, nil, nil)
                if client < 0 {
                    if errno == EINTR || errno == ECONNABORTED { continue }
                    return
                }
                _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                var user: uid_t = 0
                var group: gid_t = 0
                guard getpeereid(client, &user, &group) == 0, user == getuid() else {
                    Darwin.close(client)
                    continue
                }
                let connection = ControlConnection(descriptor: client, drainTimeout: drainTimeout)
                connection.send(.hello(directory: directory))
                accept(connection)
            }
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
        self.source = source
    }

    /// Stops accepting connections and removes the socket, unless another lazyxcode has replaced it since.
    /// Connections already accepted stay open.
    public func stop() {
        source.cancel()
        _ = try? Store.withLock(Self.lockURL(url)) {
            var info = stat()
            if lstat(url.path, &info) == 0, info.st_dev == device, info.st_ino == inode { unlink(url.path) }
        }
    }

    static func lockURL(_ url: URL) -> URL { url.appendingPathExtension("lock") }
}
