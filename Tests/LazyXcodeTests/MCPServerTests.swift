import Foundation
import LazyXcodeCore
import Synchronization
import Testing

@testable import LazyXcode

/// The messages a server sent, one decoded JSON value per line.
final class Wire: Sendable {
    private let lines = Mutex<[Data]>([])
    var send: @Sendable (Data) -> Void { { data in self.lines.withLock { $0.append(data) } } }
    var raw: [Data] { lines.withLock { $0 } }
    var messages: [JSONValue] { raw.compactMap { try? JSONValue.decode($0) } }
    var responses: [JSONValue] { messages.filter { $0.object["id"] != nil } }
    var notifications: [JSONValue] { messages.filter { $0.object["method"] != nil } }
    func response(_ id: JSONValue) -> JSONValue? { responses.first { $0["id"] == id } }

    /// Waits until `condition` holds, or fails after a while.
    @MainActor
    func wait(
        timeout: Duration = .seconds(60), sourceLocation: SourceLocation = #_sourceLocation,
        until condition: @MainActor (Wire) -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(self) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(self), sourceLocation: sourceLocation)
    }
}

extension MCPServer {
    func receive(_ message: String) { receive(Data(message.utf8)) }
}

@MainActor
private func makeServer(_ wire: Wire, tools: [MCPServer.Tool] = []) -> MCPServer {
    MCPServer(name: "lazyxcode", version: "1.2.3", instructions: "Use it.", tools: tools, send: wire.send)
}

private func echoTool(readOnly: Bool = true) -> MCPServer.Tool {
    MCPServer.Tool(
        name: "echo", title: "Echo", description: "Echoes its arguments.",
        inputSchema: .object(["type": "object"]), readOnly: readOnly
    ) { arguments, progress in
        progress("one")
        progress("two")
        let text = JSONValue.object(arguments).pretty
        return MCPServer.ToolResult(text: text, structured: .object(arguments), isError: false)
    }
}

final class Flag: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
}

/// Waits until it's cancelled, then reports whether it saw the cancellation.
private func waitingTool(_ started: Flag, _ sawCancel: Flag) -> MCPServer.Tool {
    MCPServer.Tool(
        name: "wait", title: "Wait", description: "Waits.", inputSchema: .object(["type": "object"]), readOnly: false
    ) { _, _ in
        started.set()
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        sawCancel.set()
        return MCPServer.ToolResult(text: #"{"status":"cancelled"}"#, isError: true)
    }
}

@Test @MainActor func initializeNegotiatesTheProtocolVersion() throws {
    let wire = Wire()
    let server = makeServer(wire)
    server.receive(
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
    )
    server.receive(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#)
    server.receive(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
    let first = try #require(wire.response(1))["result"]
    #expect(first["protocolVersion"] == "2025-06-18")
    #expect(first["capabilities"]["tools"]["listChanged"] == .bool(false))
    #expect(first["serverInfo"] == .object(["name": "lazyxcode", "version": "1.2.3"]))
    #expect(first["instructions"] == "Use it.")
    #expect(try #require(wire.response(2))["result"]["protocolVersion"] == .string(MCPServer.protocolVersions[0]))
    // Notifications get no response, and every message is one line.
    #expect(wire.messages.count == 2)
    #expect(wire.raw.allSatisfy { $0.last == UInt8(ascii: "\n") && $0.dropLast().firstIndex(of: 10) == nil })
}

@Test @MainActor func toolsListDescribesEachTool() throws {
    let wire = Wire()
    let server = makeServer(wire, tools: [echoTool(), echoTool(readOnly: false)])
    server.receive(#"{"jsonrpc":"2.0","id":"list","method":"tools/list"}"#)
    let tools = try #require(wire.response("list"))["result"]["tools"].array
    #expect(tools.count == 2)
    #expect(tools[0]["name"] == "echo")
    #expect(tools[0]["title"] == "Echo")
    #expect(tools[0]["description"] == "Echoes its arguments.")
    #expect(tools[0]["inputSchema"] == .object(["type": "object"]))
    #expect(tools[0]["annotations"]["readOnlyHint"] == .bool(true))
    #expect(tools[1]["annotations"]["readOnlyHint"] == .bool(false))
    #expect(tools[1]["annotations"]["destructiveHint"] == .bool(false))
}

@Test @MainActor func malformedMessagesGetJSONRPCErrors() throws {
    let wire = Wire()
    let server = makeServer(wire, tools: [echoTool()])
    server.receive("not json")
    server.receive(#"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#)
    server.receive(#"{"id":2,"method":"ping"}"#)
    server.receive(#"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#)
    server.receive(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"missing"}}"#)
    server.receive(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"echo","arguments":[1]}}"#)
    server.receive(#"{"jsonrpc":"2.0","id":{"x":1},"method":"ping"}"#)
    // A response to a request the server never sent, an unknown notification, and blank lines are ignored.
    server.receive(#"{"jsonrpc":"2.0","id":9,"result":{}}"#)
    server.receive(#"{"jsonrpc":"2.0","method":"notifications/whatever"}"#)
    server.receive("  \r")
    let codes = wire.responses.map { $0["error"]["code"].number }
    #expect(codes == [-32700, -32600, -32600, -32601, -32602, -32602, -32600])
    #expect(wire.responses.map { $0["id"] } == [.null, .null, 2, 3, 4, 5, .null])
    #expect(try #require(wire.response(4))["error"]["message"] == "Unknown tool: missing")
}

@Test @MainActor func toolCallsReturnContentAndReportProgress() async throws {
    let wire = Wire()
    let server = makeServer(wire, tools: [echoTool()])
    server.receive(#"{"jsonrpc":"2.0","id":"a","method":"ping"}"#)
    server.receive(
        #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"echo","arguments":{"x":"y"},"_meta":{"progressToken":"tok"}}}"#
    )
    server.receive(#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"echo"}}"#)
    try await wire.wait { $0.response(7) != nil && $0.response(8) != nil }
    #expect(wire.response("a")?["result"] == .object([:]))
    let result = try #require(wire.response(7))["result"]
    #expect(result["isError"] == .bool(false))
    #expect(result["structuredContent"] == .object(["x": "y"]))
    #expect(result["content"].array.map { $0["type"] } == ["text"])
    #expect(try JSONValue.decode(Data(result["content"].array[0]["text"].string.utf8)) == .object(["x": "y"]))
    // Progress for the call that asked, numbered from 1, before its response. None for the one that didn't.
    let progress = wire.notifications.map(\.["params"])
    #expect(progress.map(\.["progressToken"]) == ["tok", "tok"])
    #expect(progress.map(\.["progress"]) == [1, 2])
    #expect(progress.map(\.["message"]) == ["one", "two"])
    let messages = wire.messages
    let response = try #require(messages.firstIndex { (message: JSONValue) in message["id"] == 7 })
    let lastProgress = try #require(
        messages.lastIndex { (message: JSONValue) in message["method"] == "notifications/progress" })
    #expect(response > lastProgress)
}

@Test @MainActor func cancelledCallsStopAndGetNoResponse() async throws {
    let wire = Wire()
    let started = Flag()
    let sawCancel = Flag()
    let server = makeServer(wire, tools: [waitingTool(started, sawCancel)])
    server.receive(#"{"jsonrpc":"2.0","id":"w","method":"tools/call","params":{"name":"wait"}}"#)
    // A duplicate ID while the first call runs is refused.
    server.receive(#"{"jsonrpc":"2.0","id":"w","method":"tools/call","params":{"name":"wait"}}"#)
    try await wire.wait { _ in started.isSet }
    #expect(server.activeCalls == 1)
    // Cancelling an unknown request does nothing.
    server.receive(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"other"}}"#)
    server.receive(
        #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"w","reason":"user"}}"#)
    try await wire.wait { _ in sawCancel.isSet }
    try await wire.wait { _ in server.activeCalls == 0 }
    try await Task.sleep(for: .milliseconds(50))
    #expect(wire.responses.count == 1)
    #expect(wire.responses.first?["error"]["code"] == -32600)
}

@Test @MainActor func finishingStopsRunningCallsAndStillAnswers() async throws {
    let wire = Wire()
    let started = Flag()
    let sawCancel = Flag()
    let server = makeServer(wire, tools: [waitingTool(started, sawCancel)])
    server.receive(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"wait"}}"#)
    try await wire.wait { _ in started.isSet }
    await server.finish()
    #expect(sawCancel.isSet)
    #expect(server.activeCalls == 0)
    #expect(wire.response(1)?["result"]["isError"] == .bool(true))
}

@Test func lineBufferSplitsAtNewlines() {
    var buffer = LineBuffer()
    #expect(buffer.append(Data("{\"a\":1}\n{\"b\"".utf8)) == [Data("{\"a\":1}".utf8)])
    #expect(buffer.append(Data(":2}\n\n".utf8)) == [Data("{\"b\":2}".utf8), Data()])
    #expect(buffer.append(Data("{\"c\":3}".utf8)).isEmpty)
    #expect(buffer.finish() == Data("{\"c\":3}".utf8))
    #expect(buffer.finish() == nil)
}

@Test func mcpOptionsParse() throws {
    #expect(try MCPCommand.parse([]) == MCPCommand.Options())
    #expect(try MCPCommand.parse(["--directory", "ios"]).directory == "ios")
    #expect(try MCPCommand.parse(["--directory=/tmp/app"]).directory == "/tmp/app")
    #expect(try MCPCommand.parse(["-h"]).help)
    #expect(throws: MCPCommand.UsageError("--directory needs a value")) { try MCPCommand.parse(["--directory"]) }
    #expect(throws: MCPCommand.UsageError("unknown option --json")) { try MCPCommand.parse(["--json"]) }
}
