import Foundation
import LazyXcodeCore

/// A Build Server Protocol server for SourceKit-LSP, which starts it from the project's `buildServer.json`. It gives
/// each source file the compiler arguments of lazyxcode's builds of the selected scheme and destination, and tells
/// SourceKit-LSP to ask again when a build finishes or the selection changes.
///
/// It implements what SourceKit-LSP needs from a build server: `build/initialize` with `sourceKitOptionsProvider`,
/// `workspace/buildTargets`, `buildTarget/sources`, `textDocument/sourceKitOptions`, `buildTarget/didChange`, and
/// `workspace/waitForBuildSystemUpdates`. Transport is the caller's: feed it message bodies with `receive`, and it
/// writes each outgoing message body with `send`.
@MainActor
final class BuildServer {
    typealias RequestID = MCPServer.RequestID
    typealias Load = @Sendable (URL) -> EditorBuildSettings

    /// The ID of the progress shown while the scheme has no build.
    static let noticeTask = "lazyxcode-build-needed"
    static let noticeTitle = "lazyxcode: build needed for completion"
    static let languages: JSONValue = ["swift", "objective-c", "objective-cpp", "c", "cpp"]

    private let version: String
    private let load: Load
    private let signature: @Sendable (EditorBuildSettings?) -> String
    private let pollInterval: Duration
    private let send: @Sendable (Data) -> Void
    private var directory: URL
    private(set) var settings: EditorBuildSettings?
    private var loading: Task<Void, Never>?
    private var watcher: Task<Void, Never>?
    /// The problem the editor shows now, if any.
    private var shownProblem: String?
    /// Whether SourceKit-LSP has the reply to `build/initialize`, before which the server sends no notifications.
    private var initialized = false
    /// The signature from before the first load, so the watcher sees a change made during it.
    private var baseline: String?
    var onExit: @MainActor () -> Void = {}

    /// - Parameters:
    ///   - load: Reads the settings for a project directory. Called off the main actor.
    ///   - signature: Changes when the settings may have, such as when a build finishes. Polled.
    init(
        directory: URL, version: String, load: @escaping Load,
        signature: @escaping @Sendable (EditorBuildSettings?) -> String, pollInterval: Duration = .seconds(1),
        send: @escaping @Sendable (Data) -> Void
    ) {
        self.directory = directory
        self.version = version
        self.load = load
        self.signature = signature
        self.pollInterval = pollInterval
        self.send = send
    }

    /// The files whose changes can change the settings: lazyxcode's preferences, where the selected scheme and
    /// destination are saved, and the project's Activity history, which a finished build updates.
    static func signature(stateRoot: URL, cacheRoot: URL) -> @Sendable (EditorBuildSettings?) -> String {
        { settings in
            var files = [stateRoot.appendingPathComponent("preferences.json")]
            if let container = settings?.container {
                let store = ProjectStore(container: container, stateRoot: stateRoot, cacheRoot: cacheRoot)
                files.append(store.state.appendingPathComponent("builds.json"))
            }
            return files.map { file in
                let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
                let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                return "\(modified):\(attributes?[.size] as? Int ?? -1)"
            }.joined(separator: ",")
        }
    }

    /// Handles one message from SourceKit-LSP.
    func receive(_ body: Data) {
        guard let message = try? JSONValue.decode(body), case .object(let fields) = message else { return }
        guard case .string(let method) = fields["method"] ?? .null else { return }
        let params = message["params"]
        guard let rawID = fields["id"] else { return notify(method, params) }
        guard let id = RequestID(rawID) else { return }
        switch method {
        case "build/initialize":
            if let root = Self.path(params["rootUri"].string) { directory = URL(fileURLWithPath: root) }
            baseline = signature(settings)
            refresh()
            respond(id) { server in server.initializeResult }
        case "build/shutdown":
            watcher?.cancel()
            reply(id, result: .null)
        case "workspace/buildTargets":
            respond(id) { server in .object(["targets": .array(server.buildTargets)]) }
        case "buildTarget/sources":
            respond(id) { server in .object(["items": .array(server.sources(params["targets"].array))]) }
        case "textDocument/sourceKitOptions", "sourcekit/textDocument/sourceKitOptions":
            respond(id) { server in server.options(params) }
        case "workspace/waitForBuildSystemUpdates", "sourcekit/workspace/waitForBuildSystemUpdates":
            respond(id) { _ in .null }
        case "buildTarget/prepare", "sourcekit/buildTarget/prepare":
            // Not offered in `build/initialize`. lazyxcode's builds prepare the targets.
            reply(id, result: .object([:]))
        default:
            reply(id, error: -32601, "Method not found: \(method)")
        }
    }

    private func notify(_ method: String, _ params: JSONValue) {
        switch method {
        case "build/initialized":
            guard !initialized else { return }
            initialized = true
            // Says what the first load found, such as that a build is needed.
            let pending = loading
            loading = Task { [weak self] in
                await pending?.value
                guard let self, let settings = self.settings else { return }
                self.announce(settings, previous: nil)
            }
            watch()
        case "build/exit":
            watcher?.cancel()
            onExit()
        default: break  // `$/cancelRequest` and `workspace/didChangeWatchedFiles` need nothing.
        }
    }

    /// Replies once the latest settings are loaded.
    private func respond(_ id: RequestID, _ result: @escaping @MainActor (BuildServer) -> JSONValue) {
        let loading = loading
        Task { [weak self] in
            await loading?.value
            guard let self else { return }
            self.reply(id, result: result(self))
        }
    }

    /// Reloads the settings off the main actor. When they change, SourceKit-LSP asks for every target again.
    func refresh() {
        let previous = loading
        let directory = directory
        let load = load
        loading = Task { [weak self] in
            await previous?.value
            let settings = await Task.detached { load(directory) }.value
            self?.apply(settings)
        }
    }

    /// Waits for the current reload, for tests.
    func settled() async { await loading?.value }

    private func apply(_ next: EditorBuildSettings) {
        let previous = settings
        settings = next
        if initialized { announce(next, previous: previous) }
    }

    /// Tells SourceKit-LSP what changed, and shows the editor a problem or that it's gone.
    private func announce(_ next: EditorBuildSettings, previous: EditorBuildSettings?) {
        if let previous, previous != next {
            write(method: "buildTarget/didChange", params: .object(["changes": .null]))
        }
        if previous != next, next.problem == nil {
            log(
                3,
                "lazyxcode: compiler arguments for \(next.scheme ?? "") on \(next.destination ?? "its destination"), "
                    + EditorSetup.targets(next.database.targets.count))
        }
        guard next.problem != shownProblem else { return }
        if let problem = next.problem {
            log(2, "lazyxcode: " + problem)
            if shownProblem == nil {
                // SourceKit-LSP shows the title as the progress, and each report's message below it.
                write(
                    method: "build/taskStart",
                    params: .object([
                        "taskId": .object(["id": .string(Self.noticeTask)]), "message": .string(problem),
                        // SourceKit-LSP reads `title`. Its documentation names the key `workDoneProgressTitle`.
                        "data": .object([
                            "title": .string(Self.noticeTitle), "workDoneProgressTitle": .string(Self.noticeTitle),
                        ]),
                    ]))
            }
            write(
                method: "build/taskProgress",
                params: .object(["taskId": .object(["id": .string(Self.noticeTask)]), "message": .string(problem)]))
        } else {
            write(
                method: "build/taskFinish",
                params: .object(["taskId": .object(["id": .string(Self.noticeTask)]), "status": 1]))
        }
        shownProblem = next.problem
    }

    /// Polls for changes, since the files it watches are replaced rather than written in place.
    private func watch() {
        guard watcher == nil else { return }
        let signature = signature
        let interval = pollInterval
        watcher = Task { [weak self] in
            var last = self?.baseline ?? signature(self?.settings)
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                let current = signature(self.settings)
                // A change during the reload, or a reload that finds another project and so another history file,
                // differs from `current` and reloads again.
                if current != last {
                    last = current
                    self.refresh()
                    await self.settled()
                }
            }
        }
    }

    private var initializeResult: JSONValue {
        var data: [String: JSONValue] = [
            "sourceKitOptionsProvider": true, "prepareProvider": false, "outputPathsProvider": false,
        ]
        if let path = settings?.indexStorePath { data["indexStorePath"] = .string(path) }
        if let path = settings?.indexDatabasePath { data["indexDatabasePath"] = .string(path) }
        return .object([
            "displayName": "lazyxcode", "version": .string(version), "bspVersion": "2.2.0",
            "capabilities": .object([
                "languageIds": Self.languages, "buildTargetChangedProvider": true,
                "compileProvider": .object(["languageIds": Self.languages]),
            ]),
            "dataKind": "sourceKit", "data": .object(data),
        ])
    }

    static func uri(_ target: CompileDatabase.Target) -> String {
        "lazyxcode://target/" + (target.id.addingPercentEncoding(withAllowedCharacters: unreserved) ?? target.id)
    }

    /// URI characters that need no encoding. `.alphanumerics` would let non-ASCII letters through.
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private func target(_ identifier: JSONValue) -> CompileDatabase.Target? {
        let uri = identifier["uri"].string
        return settings?.database.targets.first { Self.uri($0) == uri }
    }

    private var buildTargets: [JSONValue] {
        (settings?.database.targets ?? []).map { target in
            var languages = Set(target.clang.keys.compactMap(Self.language))
            if target.swift != nil { languages.insert("swift") }
            var result: [String: JSONValue] = [
                "id": .object(["uri": .string(Self.uri(target))]), "displayName": .string(target.name),
                "tags": [], "languageIds": .array(languages.sorted().map(JSONValue.string)), "dependencies": [],
                "capabilities": .object(["canCompile": true]),
            ]
            // The toolchain that built the target, so SourceKit-LSP uses a matching compiler.
            if let compiler = target.compiler, let range = compiler.range(of: ".xctoolchain/") {
                result["dataKind"] = "sourceKit"
                result["data"] = .object([
                    "toolchain": .string(
                        URL(fileURLWithPath: String(compiler[..<range.lowerBound]) + ".xctoolchain").absoluteString)
                ])
            }
            return .object(result)
        }
    }

    private func sources(_ identifiers: [JSONValue]) -> [JSONValue] {
        identifiers.compactMap { identifier in
            guard let target = target(identifier) else { return nil }
            return .object([
                "target": identifier,
                "sources": .array(
                    target.files.map { file in
                        .object([
                            "uri": .string(URL(fileURLWithPath: file).absoluteString), "kind": 1, "generated": false,
                        ])
                    }),
            ])
        }
    }

    private func options(_ params: JSONValue) -> JSONValue {
        guard let path = Self.path(params["textDocument"]["uri"].string),
            let command = settings?.database.command(for: path, target: target(params["target"])?.id)
        else { return .null }
        return .object([
            "compilerArguments": .array(command.editorArguments.map(JSONValue.string)),
            "workingDirectory": .string(command.directory),
        ])
    }

    static func language(_ path: String) -> String? {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "swift": "swift"
        case "m": "objective-c"
        case "mm": "objective-cpp"
        case "c": "c"
        case "cc", "cpp", "cxx": "cpp"
        default: nil
        }
    }

    /// The path of a `file:` URI.
    static func path(_ uri: String) -> String? {
        guard let url = URL(string: uri), url.isFileURL else { return nil }
        return url.path
    }

    private func log(_ type: Int, _ message: String) {
        write(
            method: "build/logMessage", params: .object(["type": .number(Double(type)), "message": .string(message)]))
    }

    private func write(method: String, params: JSONValue) {
        write(.object(["jsonrpc": "2.0", "method": .string(method), "params": params]))
    }

    private func reply(_ id: RequestID, result: JSONValue) {
        write(.object(["jsonrpc": "2.0", "id": id.json, "result": result]))
    }

    private func reply(_ id: RequestID, error code: Int, _ message: String) {
        write(
            .object([
                "jsonrpc": "2.0", "id": id.json,
                "error": .object(["code": .number(Double(code)), "message": .string(message)]),
            ]))
    }

    private func write(_ message: JSONValue) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        send((try? encoder.encode(message)) ?? Data("{}".utf8))
    }
}

/// Splits a byte stream into the bodies of `Content-Length`-framed messages, as LSP and BSP send them.
struct MessageFramer {
    private var pending = Data()

    mutating func append(_ data: Data) -> [Data] {
        pending.append(data)
        var bodies: [Data] = []
        let separator = Data("\r\n\r\n".utf8)
        while let end = pending.range(of: separator) {
            let header = String(decoding: pending[pending.startIndex..<end.lowerBound], as: UTF8.self)
            let length = header.components(separatedBy: "\r\n").compactMap { line -> Int? in
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length"
                else { return nil }
                return Int(parts[1].trimmingCharacters(in: .whitespaces))
            }.first
            guard let length, length >= 0 else {
                // A header without a length can't be framed. Skip it rather than stall.
                pending.removeSubrange(pending.startIndex..<end.upperBound)
                continue
            }
            guard pending.distance(from: end.upperBound, to: pending.endIndex) >= length else { break }
            let bodyEnd = pending.index(end.upperBound, offsetBy: length)
            bodies.append(Data(pending[end.upperBound..<bodyEnd]))
            pending.removeSubrange(pending.startIndex..<bodyEnd)
        }
        return bodies
    }

    static func frame(_ body: Data) -> Data { Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body }
}
