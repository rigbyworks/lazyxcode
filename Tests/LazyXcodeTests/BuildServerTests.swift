import Foundation
import LazyXcodeCore
import Synchronization
import Testing

@testable import LazyXcode

/// Settings a test changes while the server runs, as a build or a new selection in lazyxcode would.
private final class SettingsSource: Sendable {
    private let value: Mutex<(settings: EditorBuildSettings, version: Int, directories: [String])>
    init(_ settings: EditorBuildSettings) { value = Mutex((settings, 0, [])) }
    func set(_ settings: EditorBuildSettings) {
        value.withLock {
            $0.settings = settings
            $0.version += 1
        }
    }
    var directories: [String] { value.withLock { $0.directories } }
    var load: BuildServer.Load {
        { directory in
            self.value.withLock {
                $0.directories.append(directory.path)
                return $0.settings
            }
        }
    }
    var signature: @Sendable (EditorBuildSettings?) -> String { { _ in "\(self.value.withLock { $0.version })" } }
}

private let swiftFile = "/p/App/A.swift"

private func settings(problem: String? = nil, marker: String = "-DONE") -> EditorBuildSettings {
    var settings = EditorBuildSettings()
    settings.container = Container(kind: .project, name: "App.xcodeproj", path: "/p/App.xcodeproj")
    settings.scheme = "App"
    settings.destination = "iPhone 16 (18.4)"
    settings.derivedData = "/dd/slot-0"
    settings.indexDatabasePath = "/cache/lsp/index-database"
    settings.problem = problem
    guard problem == nil else { return settings }
    settings.builds = ["B1"]
    let app = CompileCommand(
        language: .swift, target: "App", project: "App", architecture: "arm64",
        compiler: "/X/XcodeDefault.xctoolchain/usr/bin/swiftc", directory: "/p",
        arguments: ["-module-name", "App", swiftFile, "-incremental", marker, "-output-file-map", "/dd/map.json"],
        files: [swiftFile])
    let legacy = CompileCommand(
        language: .clang, target: "Legacy", project: "App", architecture: "arm64",
        compiler: "/X/XcodeDefault.xctoolchain/usr/bin/clang", directory: "/p",
        arguments: ["-x", "objective-c", "-c", "/p/Legacy/L.m"], files: ["/p/Legacy/L.m"])
    settings.database = CompileDatabase.merge([[app, legacy]])
    return settings
}

extension BuildServer {
    func receive(_ message: String) { receive(Data(message.utf8)) }
}

@MainActor
private func makeServer(_ wire: Wire, _ source: SettingsSource) -> BuildServer {
    BuildServer(
        directory: URL(fileURLWithPath: "/fallback"), version: "1.2.3", load: source.load,
        signature: source.signature, pollInterval: .milliseconds(10), send: wire.send)
}

@MainActor
private func initialize(_ server: BuildServer, _ wire: Wire) async throws {
    server.receive(
        #"{"jsonrpc":"2.0","id":1,"method":"build/initialize","params":{"displayName":"SourceKit-LSP","version":"1","bspVersion":"2.0","rootUri":"file:///p","capabilities":{"languageIds":["swift"]}}}"#
    )
    try await wire.wait { $0.response(1) != nil }
    // Nothing comes before the reply to `build/initialize`.
    #expect(wire.notifications.isEmpty)
    server.receive(#"{"jsonrpc":"2.0","method":"build/initialized","params":{}}"#)
    try await wire.wait { !$0.notifications.isEmpty }
}

@Test @MainActor func buildServerInitializesForSourceKitLSP() async throws {
    let wire = Wire()
    let source = SettingsSource(settings())
    let server = makeServer(wire, source)
    try await initialize(server, wire)
    // The project is the editor's workspace root.
    #expect(source.directories == ["/p"])
    let result = try #require(wire.response(1))["result"]
    #expect(result["displayName"] == "lazyxcode")
    #expect(result["version"] == "1.2.3")
    #expect(result["dataKind"] == "sourceKit")
    #expect(result["data"]["sourceKitOptionsProvider"] == true)
    #expect(result["data"]["prepareProvider"] == false)
    #expect(result["data"]["indexStorePath"] == "/dd/slot-0/Index.noindex/DataStore")
    #expect(result["data"]["indexDatabasePath"] == "/cache/lsp/index-database")
    let log = try #require(wire.notifications.first { $0["method"] == "build/logMessage" })
    #expect(log["params"]["message"].string.hasPrefix("lazyxcode: compiler arguments for App on iPhone 16 (18.4)"))
}

@Test @MainActor func buildServerGivesTargetsSourcesAndArguments() async throws {
    let wire = Wire()
    let server = makeServer(wire, SettingsSource(settings()))
    try await initialize(server, wire)

    server.receive(#"{"jsonrpc":"2.0","id":2,"method":"workspace/buildTargets","params":{}}"#)
    try await wire.wait { $0.response(2) != nil }
    let targets = try #require(wire.response(2))["result"]["targets"].array
    #expect(targets.map { $0["displayName"].string } == ["App", "Legacy"])
    #expect(targets[0]["languageIds"] == ["swift"])
    #expect(targets[1]["languageIds"] == ["objective-c"])
    #expect(targets[0]["data"]["toolchain"] == "file:///X/XcodeDefault.xctoolchain")
    let app = targets[0]["id"]
    #expect(app["uri"] == "lazyxcode://target/App%2FApp")
    let accented = CompileCommand(
        language: .swift, target: "Café", project: "App", architecture: "arm64", compiler: "swiftc", directory: "/p",
        arguments: [], files: ["/p/C.swift"])
    #expect(BuildServer.uri(CompileDatabase.merge([[accented]]).targets[0]) == "lazyxcode://target/App%2FCaf%C3%A9")

    server.receive(
        #"{"jsonrpc":"2.0","id":3,"method":"buildTarget/sources","params":{"targets":[{"uri":"lazyxcode://target/App%2FApp"},{"uri":"lazyxcode://target/none"}]}}"#
    )
    try await wire.wait { $0.response(3) != nil }
    let items = try #require(wire.response(3))["result"]["items"].array
    #expect(items.count == 1)
    #expect(items[0]["target"] == app)
    #expect(items[0]["sources"] == [.object(["uri": "file:///p/App/A.swift", "kind": 1, "generated": false])])

    // Both the current method name and the one older SourceKit-LSP versions send.
    for (id, method) in [(4, "sourcekit/textDocument/sourceKitOptions"), (5, "textDocument/sourceKitOptions")] {
        server.receive(
            #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":{"textDocument":{"uri":"file:///p/App/A.swift"},"target":{"uri":"lazyxcode://target/App%2FApp"},"language":"swift"}}"#
        )
        try await wire.wait { $0.response(.number(Double(id))) != nil }
        let options = try #require(wire.response(.number(Double(id))))["result"]
        #expect(options["compilerArguments"] == ["-module-name", "App", "/p/App/A.swift", "-DONE"])
        #expect(options["workingDirectory"] == "/p")
    }

    server.receive(
        #"{"jsonrpc":"2.0","id":6,"method":"sourcekit/textDocument/sourceKitOptions","params":{"textDocument":{"uri":"file:///p/Other.swift"},"target":{"uri":"lazyxcode://target/App%2FApp"},"language":"swift"}}"#
    )
    server.receive(#"{"jsonrpc":"2.0","id":7,"method":"sourcekit/workspace/waitForBuildSystemUpdates","params":{}}"#)
    server.receive(#"{"jsonrpc":"2.0","id":8,"method":"buildTarget/compile","params":{}}"#)
    try await wire.wait { $0.response(6) != nil && $0.response(7) != nil && $0.response(8) != nil }
    #expect(wire.response(6)?["result"] == .null)
    #expect(wire.response(7)?["result"] == .null)
    #expect(wire.response(8)?["error"]["code"] == -32601)

    server.receive(#"{"jsonrpc":"2.0","id":9,"method":"build/shutdown","params":null}"#)
    try await wire.wait { $0.response(9) != nil }
    var exited = false
    server.onExit = { exited = true }
    server.receive(#"{"jsonrpc":"2.0","method":"build/exit"}"#)
    #expect(exited)
}

@Test @MainActor func buildServerFollowsBuildsAndSelectionChanges() async throws {
    let wire = Wire()
    let source = SettingsSource(settings(problem: "Build App on iPhone 16 (18.4) in lazyxcode."))
    let server = makeServer(wire, source)
    try await initialize(server, wire)
    func methods() -> [String] { wire.notifications.map { $0["method"].string } }

    // Without a build, the editor shows why there's no completion, as a log line and as progress.
    #expect(methods() == ["build/logMessage", "build/taskStart", "build/taskProgress"])
    let start = wire.notifications[1]["params"]
    #expect(start["taskId"]["id"] == .string(BuildServer.noticeTask))
    #expect(start["message"] == "Build App on iPhone 16 (18.4) in lazyxcode.")
    #expect(start["data"]["title"] == "lazyxcode: build needed for completion")
    #expect(wire.notifications[2]["params"]["message"] == "Build App on iPhone 16 (18.4) in lazyxcode.")
    server.receive(#"{"jsonrpc":"2.0","id":2,"method":"workspace/buildTargets","params":{}}"#)
    try await wire.wait { $0.response(2) != nil }
    #expect(wire.response(2)?["result"]["targets"] == [])

    // A build finishes: SourceKit-LSP asks for everything again, and the notice ends.
    source.set(settings())
    try await wire.wait { _ in methods().contains("build/taskFinish") }
    #expect(Array(methods().dropFirst(3)) == ["buildTarget/didChange", "build/logMessage", "build/taskFinish"])
    #expect(wire.notifications[3]["params"] == .object(["changes": .null]))
    server.receive(#"{"jsonrpc":"2.0","id":3,"method":"workspace/buildTargets","params":{}}"#)
    try await wire.wait { $0.response(3) != nil }
    #expect(wire.response(3)?["result"]["targets"].array.count == 2)

    // Another scheme is selected and has no build. A new problem updates the progress.
    let count = wire.notifications.count
    source.set(settings(problem: "Build Other in lazyxcode."))
    try await wire.wait { _ in wire.notifications.count >= count + 4 }
    #expect(
        Array(methods().dropFirst(count)) == [
            "buildTarget/didChange", "build/logMessage", "build/taskStart", "build/taskProgress",
        ])
    source.set(settings(problem: "Build Third in lazyxcode."))
    try await wire.wait { _ in wire.notifications.last?["params"]["message"] == "Build Third in lazyxcode." }
    #expect(methods().suffix(3) == ["buildTarget/didChange", "build/logMessage", "build/taskProgress"])

    // Nothing changed: nothing is sent.
    let settled = wire.notifications.count
    source.set(settings(problem: "Build Third in lazyxcode."))
    try await Task.sleep(for: .milliseconds(100))
    #expect(wire.notifications.count == settled)
}

@Test func messageFramerSplitsContentLengthFrames() {
    var framer = MessageFramer()
    let one = MessageFramer.frame(Data(#"{"a":1}"#.utf8))
    let two = Data("content-length: 2\r\nContent-Type: x\r\n\r\n{}".utf8)
    let stream = one + two
    #expect(framer.append(stream.prefix(5)).isEmpty)
    #expect(
        framer.append(stream.dropFirst(5).prefix(one.count - 5)).map { String(decoding: $0, as: UTF8.self) } == [
            #"{"a":1}"#
        ])
    #expect(framer.append(stream.dropFirst(one.count).prefix(10)).isEmpty)
    #expect(framer.append(stream.dropFirst(one.count + 10)).map { String(decoding: $0, as: UTF8.self) } == ["{}"])
}

@Test @MainActor func lspSetupWritesBuildServerJSON() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    func setup(_ arguments: [String]) async -> (status: Int32, output: String, errors: String) {
        let output = Mutex("")
        let errors = Mutex("")
        let status = await EditorCommand.run(
            "lsp", arguments, currentDirectory: fixture.project, stateRoot: fixture.state, cacheRoot: fixture.cache,
            executable: "/opt/homebrew/bin/lazyxcode", output: { line in output.withLock { $0 += line + "\n" } },
            errorOutput: { line in errors.withLock { $0 += line + "\n" } })
        return (status, output.withLock { $0 }, errors.withLock { $0 })
    }
    let file = fixture.project.appendingPathComponent("buildServer.json")

    let wrote = await setup(["setup"])
    #expect(wrote.status == 0)
    #expect(wrote.output.contains("Wrote \(file.path)."))
    #expect(wrote.output.contains("Add buildServer.json to .gitignore"))
    #expect(wrote.output.contains("No scheme is selected for App.xcodeproj"))
    let configuration = try JSONDecoder().decode(EditorSetup.Configuration.self, from: Data(contentsOf: file))
    #expect(configuration.argv == ["/opt/homebrew/bin/lazyxcode", "bsp"])
    #expect(configuration.name == "lazyxcode")
    #expect(configuration.languages.contains("swift"))

    try fixture.savePreferences(destination: "SIM-1")
    let updated = await setup(["setup"])
    #expect(updated.output.contains("Updated \(file.path)."))
    #expect(updated.output.contains("Build App on SIM-1 in lazyxcode"))

    // Another tool's file is kept unless --force.
    try Data(#"{"name":"xcode build server","argv":["xcode-build-server"]}"#.utf8).write(to: file)
    let refused = await setup(["setup"])
    #expect(refused.status == 1)
    #expect(refused.errors.contains("starts xcode build server. Replace it with lazyxcode lsp setup --force."))
    #expect(await setup(["setup", "--force"]).status == 0)
    #expect(try JSONValue.decode(Data(contentsOf: file))["name"] == "lazyxcode")

    #expect(await setup([]).status == 2)
    #expect(await setup(["setup", "--bogus"]).status == 2)
    #expect(await setup(["--help"]).output.contains("Usage: lazyxcode lsp setup"))
    var serverHelp = ""
    let status = await EditorCommand.run(
        "bsp", ["--help"], currentDirectory: fixture.root, output: { serverHelp += $0 }, errorOutput: { _ in })
    #expect(status == 0)
    #expect(serverHelp.hasPrefix("Usage: lazyxcode bsp [--directory <path>]"))
    #expect(!serverHelp.contains("--force"))
    let elsewhere = await EditorCommand.run(
        "lsp", ["setup"], currentDirectory: fixture.root, stateRoot: fixture.state, cacheRoot: fixture.cache,
        output: { _ in }, errorOutput: { _ in })
    #expect(elsewhere == 2)
    #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("buildServer.json").path))
}

@Test func executablePathFindsTheCommandOnPath() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let binary = directory.appendingPathComponent("lazyxcode")
    FileManager.default.createFile(atPath: binary.path, contents: Data(), attributes: [.posixPermissions: 0o755])
    #expect(
        EditorCommand.executablePath("lazyxcode", environment: ["PATH": "/nowhere:" + directory.path]) == binary.path)
    #expect(EditorCommand.executablePath("/usr/local/bin/lazyxcode", environment: [:]) == "/usr/local/bin/lazyxcode")
}

@Test @MainActor func actionMenuSetsUpEditorCompletion() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let model = WorkspaceModel(containers: [try fixture.container])
    model.actionMenu()
    #expect(model.menu?.items.contains { $0.title == "Set up editor completion (buildServer.json)" } == true)
    model.closeMenu()

    model.setUpEditor(stateRoot: fixture.state, cacheRoot: fixture.cache, executable: "/usr/local/bin/lazyxcode")
    // The project's directory as discovery spells it, which may be through /private.
    let file = URL(fileURLWithPath: try fixture.container.path).deletingLastPathComponent()
        .appendingPathComponent("buildServer.json")
    var deadline = ContinuousClock.now + .seconds(30)
    while model.detailText == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.detailText?.hasPrefix("Wrote \(file.path).") == true)
    #expect(model.status == "Wrote buildServer.json")
    #expect(FileManager.default.fileExists(atPath: file.path))

    try Data(#"{"name":"other"}"#.utf8).write(to: file)
    model.setUpEditor(stateRoot: fixture.state, cacheRoot: fixture.cache, executable: "/usr/local/bin/lazyxcode")
    deadline = ContinuousClock.now + .seconds(30)
    while !model.status.contains("--force") && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.status == "\(file.path) starts other. Replace it with lazyxcode lsp setup --force.")
    await model.shutdown()
}
