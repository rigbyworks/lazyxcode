import Darwin
import Foundation
import Synchronization
import Testing

@testable import LazyXcodeCore

/// A state root short enough for the socket to live under it, removed afterwards.
private struct SocketFixture {
    let root: URL
    let project = URL(fileURLWithPath: "/Projects/App")
    init() { root = URL(fileURLWithPath: "/tmp/lxc-" + UUID().uuidString.prefix(8)) }
    var url: URL { ControlSocket.url(for: project, stateRoot: root) }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// Collects what a server receives on each connection.
private final class Inbox: Sendable {
    let connections = Mutex<[ControlConnection]>([])
    let received = Mutex<[ControlMessage.Kind]>([])
    func accept(_ connection: ControlConnection) {
        connections.withLock { $0.append(connection) }
        Task {
            for await message in connection.messages { received.withLock { $0.append(message.type) } }
            received.withLock { $0.append(.hello) }
        }
    }
    func wait(for count: Int) async throws -> [ControlMessage.Kind] {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let messages = received.withLock { $0 }
            if messages.count >= count { return messages }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw AppError("Timed out")
    }
}

/// Whether a server answers at `url`. Closes the connection.
private func answers(_ url: URL) -> Bool {
    guard let (connection, _) = ControlConnection.connect(to: url) else { return false }
    connection.close()
    return true
}

@Test func socketPathsAreKeyedByDirectoryAndFitInAnAddress() {
    let root = URL(fileURLWithPath: "/Users/me/.local/state/lazyxcode")
    let app = ControlSocket.url(for: URL(fileURLWithPath: "/Projects/App"), stateRoot: root)
    #expect(app.deletingLastPathComponent().path == "/Users/me/.local/state/lazyxcode/sockets")
    #expect(app.pathExtension == "sock")
    #expect(app == ControlSocket.url(for: URL(fileURLWithPath: "/Projects/App/"), stateRoot: root))
    #expect(app != ControlSocket.url(for: URL(fileURLWithPath: "/Projects/Other"), stateRoot: root))
    // A state root too deep for sun_path falls back to a per-user temporary directory, still keyed by both.
    let deep = URL(fileURLWithPath: "/Users/me/" + String(repeating: "nested/", count: 14) + "lazyxcode")
    let fallback = ControlSocket.url(for: URL(fileURLWithPath: "/Projects/App"), stateRoot: deep)
    #expect(fallback.path.utf8.count < 104)
    #expect(fallback.deletingLastPathComponent().lastPathComponent == "lazyxcode-\(getuid())")
    let other = ControlSocket.url(
        for: URL(fileURLWithPath: "/Projects/App"), stateRoot: deep.appendingPathComponent("x"))
    #expect(fallback != other)
}

@Test func serverSocketIsPrivateAndExchangesMessages() async throws {
    let fixture = SocketFixture()
    defer { fixture.remove() }
    let inbox = Inbox()
    let server = try ControlServer(url: fixture.url, directory: "/Projects/App") { inbox.accept($0) }
    var info = stat()
    #expect(lstat(fixture.url.path, &info) == 0)
    #expect(info.st_mode & S_IFMT == S_IFSOCK && info.st_mode & 0o777 == 0o600)
    #expect(lstat(fixture.url.deletingLastPathComponent().path, &info) == 0 && info.st_mode & 0o777 == 0o700)

    let (client, hello) = try #require(ControlConnection.connect(to: fixture.url))
    #expect(hello.type == .hello)
    #expect(hello.version == ControlSocket.version)
    #expect(hello.directory == "/Projects/App")
    #expect(hello.processID == getpid())
    client.send(.start(ActivityRequest(operation: .test, only: ["AppTests"]), requester: "cli"))
    client.send(.cancel)
    #expect(try await inbox.wait(for: 2) == [.start, .cancel])

    // Messages from the server, including binary console output, arrive in order. Closing ends the stream.
    let serverSide = try #require(inbox.connections.withLock { $0.first })
    serverSide.send(.console(Data([0xFF, 0x00, 0x0A])))
    serverSide.send(.failure(ActivityFailure(ActivityUsageError("No scheme", schemes: ["App"]))))
    serverSide.close()
    var messages: [ControlMessage] = []
    for await message in client.messages { messages.append(message) }
    #expect(messages.map(\.type) == [.console, .failure])
    #expect(messages.first?.data == Data([0xFF, 0x00, 0x0A]))
    #expect(messages.last?.failure?.exitCode == 2)
    #expect(messages.last?.failure?.schemes == ["App"])

    server.stop()
    #expect(!FileManager.default.fileExists(atPath: fixture.url.path))
    #expect(!answers(fixture.url))
}

@Test func clientClosingEndsTheServersStream() async throws {
    let fixture = SocketFixture()
    defer { fixture.remove() }
    let inbox = Inbox()
    let server = try ControlServer(url: fixture.url, directory: "/Projects/App") { inbox.accept($0) }
    defer { server.stop() }
    let (client, _) = try #require(ControlConnection.connect(to: fixture.url))
    client.close()
    // The inbox records `.hello` when a connection's stream ends.
    #expect(try await inbox.wait(for: 1) == [.hello])
}

@Test func aSecondServerForTheSameDirectoryIsRefused() throws {
    let fixture = SocketFixture()
    defer { fixture.remove() }
    let server = try ControlServer(url: fixture.url, directory: "/Projects/App") { $0.close() }
    #expect(throws: ControlServer.InUse.self) {
        try ControlServer(url: fixture.url, directory: "/Projects/App") { $0.close() }
    }
    server.stop()
}

@Test func staleAndSilentSocketsCountAsAbsent() throws {
    let fixture = SocketFixture()
    defer { fixture.remove() }
    try FileManager.default.createDirectory(
        at: fixture.url.deletingLastPathComponent(), withIntermediateDirectories: true)
    func bound(listening: Bool) -> Int32 {
        unlink(fixture.url.path)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        _ = ControlSocket.withAddress(fixture.url.path) { bind(descriptor, $0, $1) }
        if listening { listen(descriptor, 4) }
        return descriptor
    }
    // Left behind by a lazyxcode that crashed: nothing listens.
    close(bound(listening: false))
    #expect(!answers(fixture.url))
    // A suspended lazyxcode: the kernel accepts the connection, but no hello comes.
    let silent = bound(listening: true)
    let started = ContinuousClock.now
    #expect(ControlConnection.connect(to: fixture.url, timeout: .milliseconds(200)) == nil)
    #expect(ContinuousClock.now - started < .seconds(2))
    close(silent)
    // A new server replaces the stale socket.
    let server = try ControlServer(url: fixture.url, directory: "/Projects/App") { $0.close() }
    #expect(answers(fixture.url))
    server.stop()
    // A regular file there is never mistaken for a socket.
    FileManager.default.createFile(atPath: fixture.url.path, contents: Data())
    #expect(!answers(fixture.url))
}

@Test func stoppingLeavesASocketThatAnotherServerReplacedSinceAlone() throws {
    let fixture = SocketFixture()
    defer { fixture.remove() }
    let first = try ControlServer(url: fixture.url, directory: "/Projects/App") { $0.close() }
    // A first window suspended long enough for a second one to take over.
    unlink(fixture.url.path)
    let second = try ControlServer(url: fixture.url, directory: "/Projects/App") { $0.close() }
    first.stop()
    #expect(answers(fixture.url))
    second.stop()
    #expect(!FileManager.default.fileExists(atPath: fixture.url.path))
}
