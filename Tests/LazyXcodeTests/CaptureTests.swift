import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode

private actor CaptureRunner: CommandRunning {
    var calls: [[String]] = []
    let fail: String?

    let duringShutdown: (@Sendable () async throws -> Void)?

    init(fail: String? = nil, duringShutdown: (@Sendable () async throws -> Void)? = nil) {
        self.fail = fail
        self.duringShutdown = duringShutdown
    }

    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        calls.append([executable] + arguments)
        if let fail, arguments.contains(fail) { throw AppError("Unsupported \(fail)") }
        if arguments.starts(with: ["simctl", "shutdown"]) { try await duringShutdown?() }
        if executable == "xcodebuild" {
            return Data(
                """
                Available destinations for the scheme:
                  { platform:iOS, id:PHONE, name:Device }
                  { platform:iOS Simulator, id:SIM, name:Simulator }
                """.utf8)
        }
        if arguments.starts(with: ["simctl", "list"]) {
            return Data(#"{"devices":{"ios":[{"udid":"SIM","state":"Booted","isAvailable":true}]}}"#.utf8)
        }
        if arguments.contains("screenshot") {
            try Data("png".utf8).write(to: URL(fileURLWithPath: try #require(arguments.last)))
        }
        return Data()
    }

    func record(
        _ executable: String, _ arguments: [String], readyMessage: String?, until stop: AsyncStream<Void>,
        started: @escaping @Sendable () async -> Void
    ) async throws {
        calls.append([executable] + arguments)
        #expect(readyMessage == (arguments.first == "simctl" ? "Recording started" : nil))
        await started()
        for await _ in stop {
            try Data("movie".utf8).write(to: URL(fileURLWithPath: try #require(arguments.last)))
            return
        }
        throw CancellationError()
    }
}

@MainActor private func choose(_ title: String, in view: WorkspaceView) {
    for character in title { _ = view.handle(KeyPress(.character(character))) }
    _ = view.handle(KeyPress(.return))
}

@Test @MainActor func screenshotFromDevicesCopiesOnlyThePath() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let runner = CaptureRunner()
    let model = WorkspaceModel(containers: [try fixture.container], client: XcodeClient(runner: runner))
    model.captureDirectory = fixture.root.appendingPathComponent("UI captures")
    model.showingDevices = true
    model.physicalDevices = [Destination(id: "PHONE", name: "Device", physical: true)]
    model.destinations = [Destination(id: "SIM", name: "Simulator")]
    model.destinationID = "SIM"
    let view = WorkspaceView(model: model, live: false)
    _ = view.handle(KeyPress(.return))
    choose("screenshot", in: view)
    await model.captureTask?.value
    #expect(!model.showingDevices)
    #expect(model.pane == 2)
    #expect(model.destinationID == "SIM")
    var copied = ""
    model.copyToClipboard = {
        copied = $0
        return true
    }
    _ = view.handle(KeyPress(.character("y")))
    #expect(copied == model.displayedText)
    #expect(copied.hasSuffix(".png"))
    #expect(try String(contentsOfFile: copied, encoding: .utf8) == "png")
    #expect(
        await runner.calls == [
            ["xcrun", "devicectl", "device", "capture", "screenshot", "--device", "PHONE", "--destination", copied]
        ])
    await model.shutdown()
}

@Test(arguments: ["escape", "record", "quit"]) @MainActor
func captureRecordingSavesAndRestoresTheStatusBar(stop: String) async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let runner = CaptureRunner()
    let model = WorkspaceModel(containers: [try fixture.container], client: XcodeClient(runner: runner))
    model.captureDirectory = fixture.root
    model.preferencesRoot = fixture.state
    model.scheme = "App"
    model.destinations = [Destination(id: "SIM", name: "iPhone", state: "Shutdown")]
    model.destinationID = "SIM"
    let view = WorkspaceView(model: model, live: false)
    choose(":clean", in: view)
    choose(":record", in: view)
    let task = try #require(model.captureTask)
    for _ in 0..<500 where model.recording?.phase == .preparing {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(model.recording?.phase == .recording)
    let output = RenderOnce.render(
        view.frame(width: 80, height: 16), width: 80,
        environment: ["NO_COLOR": "1", "LANG": "en_US.UTF-8"], isStdoutTTY: false)
    #expect(output.contains("Recording iPhone"))
    #expect(output.contains("[Esc] Stop and save"))
    if stop == "escape", let path = ProcessInfo.processInfo.environment["LAZYXCODE_SNAPSHOT_DIR"] {
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try output.write(to: directory.appendingPathComponent("recording.txt"), atomically: true, encoding: .utf8)
    }
    if stop == "record" {
        // Even another process cannot shut down the simulator while the recording is active.
        let other = CaptureRunner()
        await #expect(throws: AppError.self) {
            try await XcodeClient(runner: other).eraseSimulator("SIM", stateRoot: fixture.state)
        }
        #expect(await other.calls.isEmpty)
        // A concurrent clean screenshot must not clear the recording's overrides.
        await #expect(throws: AppError.self) {
            try await model.client.capture(
                model.destinations[0], clean: true, directory: fixture.root, stateRoot: fixture.state)
        }
    }
    if stop == "quit" {
        await model.shutdown()
    } else if stop == "escape" {
        _ = view.handle(KeyPress(.escape))
    } else {
        choose(":record", in: view)
    }
    await task.value
    #expect(model.recording == nil)
    let path = model.displayedText
    #expect(path.hasSuffix(".mp4"))
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "movie")
    let calls = await runner.calls
    try #require(calls.count == (stop == "record" ? 5 : 4))
    #expect(
        calls[1] == [
            "xcrun", "simctl", "status_bar", "SIM", "override", "--time", "9:41", "--batteryState", "charged",
            "--batteryLevel", "100", "--dataNetwork", "wifi", "--wifiMode", "active", "--wifiBars", "3",
            "--cellularMode", "active", "--cellularBars", "4",
        ])
    #expect(calls[2] == ["xcrun", "simctl", "io", "SIM", "recordVideo", path])
    #expect(calls.last == ["xcrun", "simctl", "status_bar", "SIM", "clear"])
}

@Test(arguments: [false, true]) func screenshotCLIUsesTheSavedTarget(clean: Bool) async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM")
    let runner = CaptureRunner()
    let directory = ScreenCapture.directory(environment: ["LAZYXCODE_CAPTURE_DIR": fixture.root.path + "/shots"])
    let captured = Captured()
    let status = await ScreenshotCommand.run(
        clean ? ["--clean"] : [], directory: fixture.project,
        client: XcodeClient(runner: runner), stateRoot: fixture.state, captureDirectory: directory,
        output: ActivityCommand.Output(
            standard: { line in captured.standard.withLock { $0 += line } },
            error: { line in captured.errors.withLock { $0 += line } }))
    #expect(status == 0)
    #expect(captured.errors.withLock { $0.isEmpty })
    let path = captured.standard.withLock { $0 }
    #expect(path.hasPrefix(directory.path + "/Screenshot-"))
    #expect(path.hasSuffix(".png"))
    let calls = await runner.calls
    #expect(calls.contains(["xcrun", "simctl", "io", "SIM", "screenshot", path]))
    #expect(calls.filter { $0.contains("status_bar") }.count == (clean ? 2 : 0))
}

@Test func captureFailureStillClearsDeviceOverrides() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let runner = CaptureRunner(fail: "screenshot")
    let device = Destination(id: "PHONE", name: "Device", physical: true)
    await #expect(throws: AppError.self) {
        try await XcodeClient(runner: runner).capture(
            device, clean: true, directory: fixture.root, stateRoot: fixture.state)
    }
    let calls = await runner.calls
    #expect(calls.first?.contains("--battery-level") == true)
    #expect(calls.last == ["xcrun", "devicectl", "device", "simulate", "statusBar", "clear", "--device", "PHONE"])
}

@Test @MainActor func captureUsesTheTargetSelectedWhenActionsRefresh() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let runner = CaptureRunner()
    let model = WorkspaceModel(containers: [try fixture.container], client: XcodeClient(runner: runner))
    model.captureDirectory = fixture.root
    model.preferencesRoot = fixture.state
    let view = WorkspaceView(model: model, live: false)
    _ = view.handle(KeyPress(.character(":")))
    model.destinations = [Destination(id: "SIM", name: "iPhone")]
    model.destinationID = "SIM"
    choose("screenshot", in: view)
    await model.captureTask?.value
    #expect(await runner.calls.last == ["xcrun", "simctl", "io", "SIM", "screenshot", model.displayedText])
    choose(":record", in: view)
    _ = view.handle(KeyPress(.escape))
    await model.captureTask?.value
    #expect(model.recording == nil)
    #expect(await !runner.calls.contains { $0.contains("recordVideo") })
}

@Test func captureDeviceRecordingReportsCleanupFailureWithoutLosingTheFile() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let runner = CaptureRunner(fail: "clear")
    let device = Destination(id: "PHONE", name: "Device", physical: true)
    let stop = AsyncStream<Void>.makeStream()
    let result = try await XcodeClient(runner: runner).capture(
        device, clean: true, directory: fixture.root, stateRoot: fixture.state, until: stop.stream
    ) { stop.continuation.yield() }
    #expect(result.warning?.contains("Unsupported clear") == true)
    #expect(result.file.pathExtension == "mp4")
    #expect(
        await runner.calls.contains([
            "xcrun", "devicectl", "device", "capture", "screen-record", "--device", "PHONE", "--destination",
            result.file.path,
        ]))
}

@Test @MainActor func bootedSimulatorOffersCaptureAndSimulatorActionsInBothMenus() throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let model = WorkspaceModel(containers: [try fixture.container], client: XcodeClient(runner: CaptureRunner()))
    model.simulatorInventory = try SimulatorInventory.parse(
        Data(
            #"{"runtimes":[],"devices":{"ios":[{"udid":"SIM","name":"Phone","state":"Booted","isAvailable":true}]}}"#
                .utf8))
    model.destinations = model.managedDevices
    model.destinationID = "SIM"
    let view = WorkspaceView(model: model, live: false)
    for devices in [false, true] {
        model.showingDevices = devices
        _ = view.handle(KeyPress(devices ? .return : .character(":")))
        let items = try #require(model.menu?.items.map(\.title))
        if devices {
            #expect(items.contains("Erase content and settings..."))
        } else {
            #expect(items.contains("Search and compare build settings"))
            #expect(items.contains("Relaunch, reinstall, or uninstall the app without building"))
        }
        let prefix = devices ? "" : "Simulator: "
        for action in ["Open URL", "Send push", "Permissions", "Location", "Appearance"] {
            #expect(items.contains(prefix + action + "..."))
        }
        for action in ["Screenshot", "Record", "Clean status bar: off"] {
            #expect(items.contains(action))
        }
        _ = view.handle(KeyPress(.escape))
    }
}

@Test @MainActor func recordingKeepsSimulatorActionErrorsVisible() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let model = WorkspaceModel(
        containers: [try fixture.container], client: XcodeClient(runner: CaptureRunner(fail: "appearance")))
    model.destinations = [Destination(id: "SIM", name: "iPhone", state: "Booted")]
    model.destinationID = "SIM"
    model.recording = Recording(device: "iPhone", phase: .recording)
    let view = WorkspaceView(model: model, live: false)
    choose(":appearance", in: view)
    choose("dark", in: view)
    await model.pending?.value
    let output = RenderOnce.render(
        view.frame(width: 80, height: 16), width: 80,
        environment: ["NO_COLOR": "1", "LANG": "en_US.UTF-8"], isStdoutTTY: false)
    #expect(output.contains("Unsupported appearance"))
    #expect(output.contains("REC  [i]"))
}

@Test(arguments: ["screenshot", "record"]) @MainActor
func captureAndEraseExcludeEachOtherOnlyOnTheSameSimulator(action: String) async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let runner = CaptureRunner()
    let model = WorkspaceModel(containers: [try fixture.container], client: XcodeClient(runner: runner))
    model.preferencesRoot = fixture.state
    model.captureDirectory = fixture.root
    let phone = Destination(id: "SIM", name: "Phone", state: "Booted")
    let other = Destination(id: "OTHER", name: "Tablet", state: "Booted")
    model.destinations = [phone, other]
    model.destinationID = phone.id
    let view = WorkspaceView(model: model, live: false)
    choose(":" + action, in: view)
    let capture = try #require(model.captureTask)
    // Before even the first await, switching targets must not move the erase guard.
    model.destinationID = other.id
    model.requestErase(phone)
    #expect(model.menu == nil)
    #expect(model.status.contains("capture"))
    #expect(model.eraseBlocker(other) == nil)
    if action == "record" { model.stopRecording() }
    await capture.value
    #expect(model.eraseBlocker(phone) == nil)

    model.requestErase(phone)
    model.menu?.index = 1
    model.activateMenu()
    let erase = try #require(model.erasing?.task)
    model.destinationID = phone.id
    choose(":" + action, in: view)
    #expect(model.captureTask == nil)
    #expect(model.status == "Wait for Phone to finish erasing")
    model.physicalDevices = [phone]
    model.showingDevices = true
    _ = view.handle(KeyPress(.return))
    choose(action, in: view)
    #expect(model.captureTask == nil)
    #expect(model.showingDevices)
    #expect(model.deviceStatus == "Wait for Phone to finish erasing")
    model.showingDevices = false
    await erase.value
    await model.shutdown()
    let calls = await runner.calls
    #expect(calls.filter { $0.contains("erase") }.count == 1)
    #expect(calls.filter { $0.contains("screenshot") }.count == (action == "screenshot" ? 1 : 0))
}

@Test func screenshotCLICannotCaptureWhileAnotherClientErases() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM")
    let screenshot = CaptureRunner()
    let captured = Captured()
    let eraser = CaptureRunner {
        let result = await ScreenshotCommand.run(
            [], directory: fixture.project, client: XcodeClient(runner: screenshot), stateRoot: fixture.state,
            captureDirectory: fixture.root,
            output: ActivityCommand.Output(
                standard: { line in captured.standard.withLock { $0 += line } },
                error: { line in captured.errors.withLock { $0 += line } }))
        #expect(result == 1)
        #expect(captured.standard.withLock { $0.isEmpty })
        #expect(captured.errors.withLock { $0.contains("finish erasing") })
    }
    try await XcodeClient(runner: eraser).eraseSimulator("SIM", stateRoot: fixture.state)
    #expect(await !screenshot.calls.contains { $0.contains("screenshot") })
    let phone = Destination(id: "SIM", name: "Phone")
    let result = try await XcodeClient(runner: screenshot).capture(
        phone, clean: false, directory: fixture.root, stateRoot: fixture.state)
    #expect(result.file.pathExtension == "png")
}
