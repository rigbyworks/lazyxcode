import Darwin
import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode

/// A lazyxcode window open on the fixture's project, serving its control socket, with the same fake Xcode.
@MainActor
private struct OpenWindow {
    let model: WorkspaceModel
    let service: ControlService
    var manager: BuildManager { model.manager! }

    init(_ fixture: CommandFixture) async throws {
        let client = XcodeClient(runner: fixture.xcode)
        let container = try fixture.container
        model = WorkspaceModel(
            containers: [container], preferences: try Preferences.load(root: fixture.state), client: client)
        model.preferencesRoot = fixture.state
        let manager = try BuildManager(
            store: ProjectStore(container: container, stateRoot: fixture.state, cacheRoot: fixture.cache),
            client: client)
        model.manager = manager
        model.managers[container.path] = manager
        service = ControlService(model: model)
        try await service.start(directory: fixture.project, stateRoot: fixture.state)
    }

    func close() async {
        await service.stop()
        await model.shutdown()
    }

    /// Waits for an activity in the window to reach `phase`.
    func waitFor(_ phase: LazyXcodeCore.Phase) async throws -> BuildRecord {
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if let record = manager.records.first(where: { $0.phase == phase }) { return record }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AppError("No activity reached \(phase.rawValue)")
    }
}

private func report(_ output: String) throws -> JSONValue { try JSONValue.decode(Data(output.utf8)) }

@Test @MainActor func openWindowRunsTheBuildAndStreamsTheSameOutput() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.failBuild(
        "SwiftCompile normal arm64 /src/App.swift\n/src/App.swift:4:9: error: cannot find 'x' in scope\n")
    let standalone = await fixture.run(.build)
    let standaloneJSON = try report(await fixture.run(.build, ["--json"]).output)
    let window = try await OpenWindow(fixture)

    let result = await fixture.run(.build)
    #expect(result.status == 1)
    #expect(result.errors.isEmpty)
    #expect(result.output.hasPrefix("Building App on iPhone 16 (18.4)...\n✓ Compile sources"))
    #expect(result.output.contains("\n\n/src/App.swift:4:9: error: cannot find 'x' in scope\n\nBuild failed in "))
    // Apart from timings and paths, the text matches a standalone run.
    func shape(_ text: String) -> [String] { text.components(separatedBy: "\n").map { $0.prefix(16) + "" } }
    #expect(shape(result.output) == shape(standalone.output))

    let json = await fixture.run(.build, ["--json"])
    #expect(json.status == 1)
    let sessionJSON = try report(json.output)
    #expect(Set(sessionJSON.object.keys) == Set(standaloneJSON.object.keys))
    #expect(sessionJSON["status"].string == "build_failed")
    #expect(sessionJSON["exitCode"].number == 1)
    // The activity ran in the window, marked as started by the command line.
    let record = try #require(window.manager.records.first { $0.id == sessionJSON["id"].string })
    #expect(record.requester == "cli")
    #expect(record.phase == .buildFailed)
    await window.close()
}

@Test @MainActor func standaloneSkipsTheOpenWindow() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let window = try await OpenWindow(fixture)
    let result = await fixture.run(.build, ["--standalone", "--json"])
    #expect(result.status == 0)
    let id = try report(result.output)["id"].string
    #expect(!window.manager.records.contains { $0.id == id })
    // It still lands in the shared history, marked as the command line's.
    #expect(try fixture.history().first { $0.id == id }?.requester == "cli")
    await window.close()
}

@Test @MainActor func staleSocketFallsBackToAStandaloneRun() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    // A window that crashed leaves its socket behind with nothing listening.
    let url = ControlSocket.url(for: fixture.project, stateRoot: fixture.state)
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    unlink(url.path)
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(url.path.utf8)) }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    close(descriptor)
    try #require(bound == 0)
    #expect(FileManager.default.fileExists(atPath: url.path))

    let result = await fixture.run(.build)
    #expect(result.status == 0)
    #expect(result.errors.isEmpty)
    #expect(result.output.contains("Build succeeded in "))

    // A window opened later replaces the stale socket and serves the next command.
    let window = try await OpenWindow(fixture)
    let json = try report(await fixture.run(.build, ["--json"]).output)
    #expect(window.manager.records.contains { $0.id == json["id"].string })
    await window.close()
    #expect(!FileManager.default.fileExists(atPath: url.path))
}

@Test @MainActor func cancellingInTheWindowEndsTheCommandAsCancelled() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.blockBuilds()
    let window = try await OpenWindow(fixture)
    let command = Task { await fixture.run(.build, ["--json"]) }
    let record = try await window.waitFor(.building)
    #expect(record.requester == "cli")
    let screen = RenderOnce.render(
        WorkspaceView(model: window.model, live: false).frame(width: 110, height: 28), width: 110,
        environment: ["NO_COLOR": "1"], isStdoutTTY: false)
    #expect(screen.contains("BUILD [cli] Build"))
    // `x` in the Activity pane.
    #expect(window.model.selectedRecord?.id == record.id)
    window.model.cancelSelected()
    let result = await command.value
    #expect(result.status == 130)
    let json = try report(result.output)
    #expect(json["status"].string == "cancelled")
    #expect(json["exitCode"].number == 130)
    #expect(window.manager.records.first { $0.id == record.id }?.phase == .cancelled)
    await window.close()
}

@Test @MainActor func interruptingTheCommandCancelsTheActivityInTheWindow() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.blockBuilds()
    let window = try await OpenWindow(fixture)
    let command = Task { await fixture.run(.test) }
    let record = try await window.waitFor(.testing)
    // Ctrl-C cancels the command's task.
    command.cancel()
    let result = await command.value
    #expect(result.status == 130)
    #expect(result.output.hasPrefix("Testing App on iPhone 16 (18.4)...\n"))
    #expect(result.output.contains("Tests cancelled after "))
    #expect(window.manager.records.first { $0.id == record.id }?.phase == .cancelled)
    await window.close()
}

@Test @MainActor func closingTheConnectionCancelsTheActivity() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.blockBuilds()
    let window = try await OpenWindow(fixture)
    let socket = ControlSocket.url(for: fixture.project, stateRoot: fixture.state)
    let (connection, hello) = try #require(ControlConnection.connect(to: socket))
    #expect(hello.version == ControlSocket.version)
    #expect(hello.directory == ControlSocket.canonicalPath(fixture.project))
    connection.send(.start(ActivityRequest(operation: .build), requester: "mcp"))
    let record = try await window.waitFor(.building)
    #expect(record.requester == "mcp")
    // The client goes away without a word, as when it's killed.
    connection.close()
    let cancelled = try await window.waitFor(.cancelled)
    #expect(cancelled.id == record.id)
    await window.close()
}

@Test @MainActor func runStreamsTheAppConsoleFromTheWindow() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1", configuration: "Debug")
    let window = try await OpenWindow(fixture)
    let result = await fixture.run(.run, ["--arg", "-feature", "--configuration", "Release", "--env", "MODE=agent"])
    let build = try #require(await fixture.xcode.calls.first { $0.last == "build" })
    #expect(Array(build.drop { $0 != "-configuration" }.prefix(2)) == ["-configuration", "Release"])
    #expect(window.manager.records.first?.configuration == "Release")
    #expect(await fixture.xcode.calls.contains { $0.last == "-feature" })
    #expect(await fixture.xcode.environments == [["SIMCTL_CHILD_MODE": "agent"]])
    #expect(result.status == 0)
    #expect(result.output.hasPrefix("Running App on iPhone 16 (18.4) in Release...\n✓ Compile sources"))
    #expect(result.output.contains("App console (Ctrl-C to stop):\nhello from the app\n"))
    #expect(result.output.contains("Run succeeded in "))
    #expect(result.output.contains("App: /build/App.app"))
    #expect(result.output.components(separatedBy: "✓ Link").count == 2)
    #expect(window.manager.records.first?.operation == .run)
    await window.close()
}

@Test @MainActor func usageErrorsComeBackFromTheWindow() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let window = try await OpenWindow(fixture)
    let text = await fixture.run(.build, ["--scheme", "Missing"])
    #expect(text.status == 2)
    #expect(text.errors.contains("lazyxcode build: App.xcodeproj has no scheme named “Missing”."))
    #expect(text.errors.contains("  Other"))
    let json = await fixture.run(.build, ["--scheme", "Missing", "--json"])
    #expect(json.status == 2)
    let failure = try report(json.output)
    #expect(failure["status"].string == "usage_error")
    #expect(failure["schemes"].array.map(\.string) == ["App", "Other"])
    #expect(window.manager.records.isEmpty)
    await window.close()
}

@Test @MainActor func quittingTheWindowCancelsItsClientsActivitiesAndRemovesTheSocket() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.blockBuilds()
    let window = try await OpenWindow(fixture)
    let socket = ControlSocket.url(for: fixture.project, stateRoot: fixture.state)
    var info = stat()
    #expect(lstat(socket.path, &info) == 0 && info.st_mode & 0o777 == 0o600)
    let command = Task { await fixture.run(.build) }
    _ = try await window.waitFor(.building)
    await window.close()
    let result = await command.value
    #expect(result.status == 130)
    #expect(result.output.contains("Build cancelled after "))
    #expect(!FileManager.default.fileExists(atPath: socket.path))
}

@Test @MainActor func startupNoticeReplacesTheFirstReadyStatusOnly() {
    let model = WorkspaceModel(containers: [Container(kind: .project, name: "App.xcodeproj", path: "/App.xcodeproj")])
    model.startupNotice = "Commands from other shells won't run here"
    model.destinations = [Destination(id: "SIM-1", name: "iPhone 16")]
    model.status = "Loading schemes..."
    model.updateDestinationStatus()
    #expect(model.status == "Commands from other shells won't run here")
    model.status = "Refreshing destinations..."
    model.updateDestinationStatus()
    #expect(model.status == "Ready")
}

@Test @MainActor func mcpToolCallsRunInTheOpenWindow() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let window = try await OpenWindow(fixture)
    let progress = Messages()
    let result = try await fixture.call("build", progress: progress)
    #expect(!result.isError)
    let report = try #require(result.structured)
    #expect(report["status"] == "succeeded")
    #expect(progress.all.contains("Building App on iPhone 16 (18.4)"))
    let record = try #require(window.manager.records.first { $0.id == report["id"].string })
    #expect(record.requester == "mcp")
    await window.close()
}

@Test @MainActor func commandLineActivitiesWaitForTheirSimulatorToFinishErasing() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.holdErase(true)
    let window = try await OpenWindow(fixture)
    window.model.requestErase(
        Destination(id: "SIM-1", name: "iPhone 16", os: "18.4", platform: "iOS Simulator", state: "Shutdown"))
    window.model.menu?.index = 1
    window.model.activateMenu()
    #expect(window.model.erasing != nil)

    let refused = await fixture.run(.build)
    #expect(refused.status != 0)
    #expect(refused.errors.contains("Wait for iPhone 16 to finish erasing"))
    #expect(window.manager.records.isEmpty)

    await fixture.xcode.holdErase(false)
    await window.model.erasing?.task.value
    let build = await fixture.run(.build)
    #expect(build.status == 0)
    #expect(window.manager.records.count == 1)
    await window.close()
}

@Test @MainActor func windowRunsRepeatedTestsAndShowsTheActualCountAt80Columns() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "MAC-1")
    let window = try await OpenWindow(fixture)
    await fixture.xcode.failBuild("Test Case '-[AppTests.Suite testA]' failed (0.1 seconds).\n** TEST FAILED **\n")
    let json = try report(await fixture.run(.test, ["--until-failure", "--json"]).output)
    #expect(json["repetition"].string == "Until fail ×1")
    #expect(window.manager.records.first?.repetition?.mode == .untilFailure)
    let screen = RenderOnce.render(
        WorkspaceView(model: window.model, live: false).frame(width: 80, height: 28), width: 80,
        environment: ["LANG": "en_US.UTF-8", "NO_COLOR": "1"], isStdoutTTY: false)
    #expect(screen.contains("FAIL Until fail ×1"))
    await window.close()
}
