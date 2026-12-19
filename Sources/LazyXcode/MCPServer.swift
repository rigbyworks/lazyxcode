import Foundation
import LazyXcodeCore
import Synchronization

/// A Model Context Protocol server that offers tools, speaking newline-delimited JSON-RPC 2.0. It handles
/// `initialize`, `ping`, `tools/list`, and `tools/call`, sends `notifications/progress` when a call asks for it, and
/// stops a call on `notifications/cancelled`. Calls run concurrently. Transport is the caller's: feed it lines with
/// `receive`, and it writes each outgoing message, one line each, with `send`.
@MainActor
final class MCPServer {
    struct Tool: Sendable {
        var name: String
        var title: String
        var description: String
        var inputSchema: JSONValue
        /// Only reads lazyxcode's state and Xcode's lists. Build, run, and test change DerivedData and devices.
        var readOnly: Bool
        var call: @MainActor @Sendable (_ arguments: [String: JSONValue], _ progress: Progress) async -> ToolResult
    }

    struct ToolResult: Sendable, Equatable {
        /// The first text block: what the matching command prints, such as its `--json` document.
        var text: String
        /// More text blocks, such as a run's app console.
        var more: [String] = []
        /// `text` parsed, when it is a JSON object, so clients that read structured content get the same document.
        var structured: JSONValue?
        var isError: Bool

        var json: JSONValue {
            var result: [String: JSONValue] = [
                "content": .array(([text] + more).map { .object(["type": .string("text"), "text": .string($0)]) }),
                "isError": .bool(isError),
            ]
            if let structured { result["structuredContent"] = structured }
            return .object(result)
        }
    }

    /// Reports progress on one call. Does nothing when the client sent no progress token.
    struct Progress: Sendable {
        let enabled: Bool
        let report: @Sendable (String) -> Void
        func callAsFunction(_ message: String) { report(message) }
        static let disabled = Progress(enabled: false, report: { _ in })
    }

    /// A JSON-RPC request ID, a string or an integer, echoed back exactly.
    enum RequestID: Hashable, Sendable {
        case string(String)
        case int(Int)
        init?(_ value: JSONValue) {
            switch value {
            case .string(let text): self = .string(text)
            case .number(let number) where number.rounded() == number && abs(number) < 1e15: self = .int(Int(number))
            default: return nil
            }
        }
        var json: JSONValue {
            switch self {
            case .string(let text): .string(text)
            case .int(let number): .number(Double(number))
            }
        }
    }

    /// Newest first. A client asking for another version gets the newest, and decides whether to go on.
    static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    enum ErrorCode: Int {
        case parse = -32700
        case invalidRequest = -32600
        case methodNotFound = -32601
        case invalidParams = -32602
    }

    let name: String
    let version: String
    let instructions: String
    let tools: [Tool]
    private let send: @Sendable (Data) -> Void
    private var calls: [RequestID: Task<Void, Never>] = [:]
    /// Calls the client cancelled. They get no response.
    private var cancelled: Set<RequestID> = []

    /// - Parameter send: Writes one message, a single line of JSON ending in a newline. Called from any thread, and
    ///   must keep messages in the order it receives them.
    init(name: String, version: String, instructions: String, tools: [Tool], send: @escaping @Sendable (Data) -> Void) {
        self.name = name
        self.version = version
        self.instructions = instructions
        self.tools = tools
        self.send = send
    }

    /// The number of tool calls still running.
    var activeCalls: Int { calls.count }

    /// Handles one line from the client.
    func receive(_ line: Data) {
        var line = line
        while let last = line.last, last == UInt8(ascii: "\r") || last == UInt8(ascii: " ") { line.removeLast() }
        guard !line.isEmpty else { return }
        guard let message = try? JSONValue.decode(line) else {
            return reply(nil, error: .parse, "Parse error: each line must be one JSON-RPC message.")
        }
        guard case .object(let fields) = message, fields["jsonrpc"] == .string("2.0") else {
            return reply(
                RequestID(message["id"]), error: .invalidRequest, "Invalid request: expected a JSON-RPC 2.0 object.")
        }
        // A response to a request from us. We send none.
        guard case .string(let method) = fields["method"] ?? .null else {
            if fields["result"] != nil || fields["error"] != nil { return }
            return reply(RequestID(message["id"]), error: .invalidRequest, "Invalid request: no method.")
        }
        let params = message["params"]
        let id: RequestID?
        switch fields["id"] {
        case nil: id = nil
        case .some(let value):
            guard let value = RequestID(value) else {
                return reply(nil, error: .invalidRequest, "Invalid request: id must be a string or an integer.")
            }
            id = value
        }
        guard let id else { return notify(method, params) }
        switch method {
        case "initialize":
            let requested = params["protocolVersion"].string
            reply(
                id,
                result: .object([
                    "protocolVersion": .string(
                        Self.protocolVersions.contains(requested) ? requested : Self.protocolVersions[0]),
                    "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
                    "serverInfo": .object(["name": .string(name), "version": .string(version)]),
                    "instructions": .string(instructions),
                ]))
        case "ping":
            reply(id, result: .object([:]))
        case "tools/list":
            reply(id, result: .object(["tools": .array(tools.map(\.listing))]))
        case "tools/call":
            call(id, params)
        default:
            reply(id, error: .methodNotFound, "Method not found: \(method)")
        }
    }

    /// Stops the calls still running and waits until they finish, so their activities end cleanly. Each still
    /// responds, such as with a cancelled build's result, in case the client is still reading.
    func finish() async {
        let running = Array(calls.values)
        for task in running { task.cancel() }
        for task in running { await task.value }
    }

    private func notify(_ method: String, _ params: JSONValue) {
        guard method == "notifications/cancelled", let id = RequestID(params["requestId"]), let call = calls[id] else {
            return
        }
        cancelled.insert(id)
        call.cancel()
    }

    private func call(_ id: RequestID, _ params: JSONValue) {
        // Answering with the running call's ID would give that ID two responses.
        guard calls[id] == nil else {
            return reply(nil, error: .invalidRequest, "A request with id \(id.json.pretty) is still running.")
        }
        guard case .string(let name) = params["name"], let tool = tools.first(where: { $0.name == name }) else {
            let name = params["name"].string
            return reply(
                id, error: .invalidParams,
                name.isEmpty ? "tools/call needs a tool name." : "Unknown tool: \(name)")
        }
        let arguments: [String: JSONValue]
        switch params["arguments"] {
        case .object(let values): arguments = values
        case .null: arguments = [:]
        default: return reply(id, error: .invalidParams, "Tool arguments must be an object.")
        }
        let channel = ProgressChannel(token: params["_meta"]["progressToken"], send: send)
        calls[id] = Task { [weak self] in
            let result = await tool.call(arguments, channel.progress)
            channel.close()
            guard let self else { return }
            self.calls[id] = nil
            // A request the client cancelled gets no response.
            if self.cancelled.remove(id) == nil { self.reply(id, result: result.json) }
        }
    }

    private func reply(_ id: RequestID?, result: JSONValue) {
        write(.object(["jsonrpc": .string("2.0"), "id": id?.json ?? .null, "result": result]))
    }

    private func reply(_ id: RequestID?, error code: ErrorCode, _ message: String) {
        write(
            .object([
                "jsonrpc": .string("2.0"), "id": id?.json ?? .null,
                "error": .object(["code": .number(Double(code.rawValue)), "message": .string(message)]),
            ]))
    }

    private func write(_ message: JSONValue) { send(Self.encode(message)) }

    nonisolated static func encode(_ message: JSONValue) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return ((try? encoder.encode(message)) ?? Data("{}".utf8)) + Data("\n".utf8)
    }

    /// Numbers one call's progress notifications, and drops any that come after its response.
    private final class ProgressChannel: Sendable {
        private let token: JSONValue
        private let send: @Sendable (Data) -> Void
        private let state = Mutex((count: 0, closed: false))
        init(token: JSONValue, send: @escaping @Sendable (Data) -> Void) {
            self.token = token
            self.send = send
        }
        var progress: Progress {
            guard token != .null else { return .disabled }
            return Progress(enabled: true) { [self] message in report(message) }
        }
        private func report(_ message: String) {
            state.withLock { state in
                guard !state.closed else { return }
                state.count += 1
                send(
                    MCPServer.encode(
                        .object([
                            "jsonrpc": .string("2.0"), "method": .string("notifications/progress"),
                            "params": .object([
                                "progressToken": token, "progress": .number(Double(state.count)),
                                "message": .string(message),
                            ]),
                        ])))
            }
        }
        func close() { state.withLock { $0.closed = true } }
    }
}

extension MCPServer.Tool {
    fileprivate var listing: JSONValue {
        .object([
            "name": .string(name), "title": .string(title), "description": .string(description),
            "inputSchema": inputSchema,
            "annotations": .object([
                "title": .string(title), "readOnlyHint": .bool(readOnly), "destructiveHint": .bool(false),
                "idempotentHint": .bool(readOnly), "openWorldHint": .bool(false),
            ]),
        ])
    }
}

/// Splits a byte stream into lines at `\n`. JSON-RPC messages over stdio never contain a raw newline.
struct LineBuffer {
    private var pending = Data()
    mutating func append(_ data: Data) -> [Data] {
        pending.append(data)
        var lines: [Data] = []
        while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
            lines.append(Data(pending[pending.startIndex..<newline]))
            pending.removeSubrange(pending.startIndex...newline)
        }
        return lines
    }
    /// What's left after the stream ends without a final newline.
    mutating func finish() -> Data? {
        defer { pending = Data() }
        return pending.isEmpty ? nil : pending
    }
}
