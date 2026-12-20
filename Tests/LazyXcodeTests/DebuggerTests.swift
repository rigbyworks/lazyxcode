import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode

@MainActor private func debuggerModel(
    _ fixture: CommandFixture, destination: Destination, runner: (any CommandRunning)? = nil
) throws -> WorkspaceModel {
    let client = XcodeClient(runner: runner ?? fixture.xcode)
    let container = try fixture.container
    let model = WorkspaceModel(containers: [container], client: client)
    model.preferencesRoot = fixture.state
    let manager = try BuildManager(
        store: ProjectStore(container: container, stateRoot: fixture.state, cacheRoot: fixture.cache), client: client)
    model.manager = manager
    model.managers[container.path] = manager
    model.scheme = "App"
    model.destinations = [destination]
    model.destinationID = destination.id
    return model
}

@MainActor private func debugMenu(_ model: WorkspaceModel) -> WorkspaceView {
    let view = WorkspaceView(model: model, live: false)
    for key in ":debug" { _ = view.handle(KeyPress(.character(key))) }
    return view
}

@Test @MainActor func debuggerUnavailableOnPhysicalDevices() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let phone = Destination(id: "PHONE", name: "Phone", platform: "iOS", physical: true)
    let model = try debuggerModel(fixture, destination: phone)
    let view = debugMenu(model)
    let output = RenderOnce.render(
        view.frame(width: 100, height: 24), width: 100, environment: ["NO_COLOR": "1"], isStdoutTTY: false)
    #expect(output.contains("Run with debugger"))
    #expect(output.contains("physical devices"))
    _ = view.handle(KeyPress(.return))
    #expect(model.status.contains("physical devices"))
    #expect(model.queuedRequests.isEmpty)
    #expect(await fixture.xcode.calls.isEmpty)
    await model.shutdown()
}

@Test(arguments: [LazyXcodeCore.Operation.resolvePackages, .resolveStrictly, .updatePackages, .resetPackageCache])
@MainActor func packageActionsNeverStartTheDebugger(_ operation: LazyXcodeCore.Operation) async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    if operation == .resolveStrictly {
        let pins = fixture.project.appendingPathComponent("App.xcodeproj/project.xcworkspace/xcshareddata/swiftpm")
        try FileManager.default.createDirectory(at: pins, withIntermediateDirectories: true)
        try Data(#"{"version":3,"pins":[]}"#.utf8).write(to: pins.appendingPathComponent("Package.resolved"))
    }
    let mac = Destination(id: "MAC-1", name: "My Mac", platform: "macOS")
    let model = try debuggerModel(fixture, destination: mac)
    model.debuggerHandoff = TerminalHandoffAction { _ in Issue.record("Package action handed the terminal to LLDB") }
    model.showPackages()
    try #require(model.detailActions.first { $0.title == operation.packageTitle }).action()
    if operation == .updatePackages || operation == .resetPackageCache {
        try #require(model.menu?.items.first { $0.title == operation.packageTitle }).action()
    }
    for task in model.queuedRequests.values { await task.value }
    let id = try #require(model.selectedRecordID)
    await model.manager?.wait(id)
    #expect(model.selectedRecord?.operation == operation)
    #expect(model.selectedRecord?.phase == .succeeded)
    let calls = await fixture.xcode.calls
    #expect(calls.count == 1 && calls.first?.contains("-resolvePackageDependencies") == true)
    await model.shutdown()
}

/// A simulator whose installed copy of the app is a stand-in process in the fixture directory.
private actor DebugSimulator: CommandRunning {
    let xcode: FakeXcode
    let app: URL
    let pid: pid_t
    var attachments: [pid_t] = []
    var launchArguments: [String] = []
    var launchEnvironment: [String: String] = [:]

    init(_ fixture: CommandFixture, app: URL, pid: pid_t) {
        xcode = fixture.xcode
        self.app = app
        self.pid = pid
    }

    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        if arguments == ["simctl", "get_app_container", "SIM-1", "com.example.app", "app"] {
            return Data((app.path + "\n").utf8)
        }
        return try await xcode.run(executable, arguments, output: output)
    }

    func run(
        _ executable: String, _ arguments: [String], environment: [String: String], output: (@Sendable (Data) -> Void)?
    ) async throws -> Data {
        if arguments.starts(with: ["simctl", "launch"]) {
            #expect(executable == "xcrun")
            #expect(arguments.contains("--wait-for-debugger"))
            #expect(arguments.contains("--terminate-running-process"))
            let target = arguments.drop(while: { $0 != "SIM-1" })
            #expect(target.prefix(2) == ["SIM-1", "com.example.app"])
            launchArguments = Array(target.dropFirst(2))
            launchEnvironment = environment
            return Data("com.example.app: \(pid)\n".utf8)
        }
        return try await xcode.run(executable, arguments, environment: environment, output: output)
    }

    func debug(pid: pid_t) async throws {
        attachments.append(pid)
        if attachments.count == 2 { throw AppError("error: attach failed: permission denied") }
    }
}

private func runningApp(_ fixture: CommandFixture) async throws -> (URL, Process) {
    let app = fixture.root.appendingPathComponent("App.app")
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    let process = Process()
    let executable = app.appendingPathComponent("Runner")
    try PropertyListSerialization.data(
        fromPropertyList: ["CFBundleExecutable": "Runner"], format: .xml, options: 0
    ).write(to: app.appendingPathComponent("Info.plist"))
    let source = fixture.root.appendingPathComponent("app.c")
    // Keep the fixture alive until teardown, even when other UI tests occupy the main actor.
    process.standardInput = Pipe()
    try "#include <stdio.h>\nint main(void) { getchar(); }".write(to: source, atomically: true, encoding: .utf8)
    try await CommandRunner().run("xcrun", ["clang", "-o", executable.path, source.path])
    process.executableURL = executable
    try process.run()
    return (app, process)
}

@Test(.timeLimit(.minutes(2))) @MainActor func debuggerLaunchDetachAndReattachFromActions() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let (app, process) = try await runningApp(fixture)
    defer { if process.isRunning { process.terminate() } }
    let runner = DebugSimulator(fixture, app: app, pid: process.processIdentifier)
    let sim = Destination(id: "SIM-1", name: "iPhone", platform: "iOS Simulator")
    let model = try debuggerModel(fixture, destination: sim, runner: runner)
    model.chooseConfiguration("Release")
    let store = try #require(model.manager?.store)
    var settings = try store.launchSettings(for: "App", client: model.client)
    settings.rows = [
        .init(value: #"-name "Private Example""#), .init(value: "-disabled", enabled: false),
        .init(key: "RIG940_MODE", value: "preview=selected"),
    ]
    try store.saveLaunchSettings(&settings, for: "App")
    let flags = Sanitizers(mode: .address, undefinedBehavior: true)
    model.sanitizers = flags
    var handoffs = 0
    var returns = 0
    let (returned, signal) = AsyncStream<Int>.makeStream()
    defer { signal.finish() }
    model.debuggerHandoff = TerminalHandoffAction { operation in
        handoffs += 1
        defer {
            returns += 1
            signal.yield(returns)
        }
        try await operation()
    }
    let view = debugMenu(model)
    #expect(model.menu?.filtered.map(\.title) == ["Run with debugger"])
    _ = view.handle(KeyPress(.return))
    // Wait for the first handoff to finish. The app stays active after detach.
    var handoffReturns = returned.makeAsyncIterator()
    let firstReturn = await handoffReturns.next()
    try #require(firstReturn == 1)
    #expect(await fixture.xcode.calls.contains { $0.first == "xcodebuild" && $0.last == "build" })
    #expect(await runner.attachments == [process.processIdentifier])
    #expect(model.selectedRecord?.phase == .running)
    #expect(model.selectedRecord?.configuration == "Release")
    let commands = await fixture.xcode.calls.filter { $0.last == "build" || $0.contains("-showBuildSettings") }
    #expect(commands.count == 2)
    for command in commands {
        #expect(command.drop(while: { $0 != "-configuration" }).prefix(2) == ["-configuration", "Release"])
    }
    #expect(await runner.launchArguments == ["-name", "Private Example"])
    #expect(await runner.launchEnvironment == ["SIMCTL_CHILD_RIG940_MODE": "preview=selected"])
    #expect(model.selectedRecord?.sanitizers == flags)
    #expect(try model.manager?.store.load().first?.sanitizers == flags)
    #expect(model.sanitizers == Sanitizers())
    #expect(
        await fixture.xcode.calls.contains {
            $0.last == "build" && $0.contains("-enableAddressSanitizer")
                && $0.contains("-enableUndefinedBehaviorSanitizer")
        })
    #expect(process.isRunning)
    #expect(model.status == "LLDB exited")
    _ = debugMenu(model)
    let output = RenderOnce.render(
        view.frame(width: 100, height: 24), width: 100, environment: ["NO_COLOR": "1"], isStdoutTTY: false)
    #expect(output.contains(" Debug "))
    #expect(output.contains("Run with debugger"))
    #expect(model.menu?.filtered.map(\.title) == ["Debug", "Run with debugger"])
    _ = view.handle(KeyPress(.return))
    await model.pending?.value
    #expect(await runner.attachments == [process.processIdentifier, process.processIdentifier])
    #expect(handoffs == 2 && returns == 2)
    #expect(model.detailText?.contains("error: attach failed: permission denied") == true)
    #expect(!model.debugging)
    #expect(process.isRunning)
    await model.shutdown()
    let record = try #require(try store.load().first)
    let log = try String(contentsOfFile: record.logPath, encoding: .utf8)
    let history = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
    for option in ["Private Example", "RIG940_MODE", "preview=selected"] {
        #expect(!log.contains(option))
        #expect(!history.contains(option))
    }
}

@Test @MainActor func debuggerFailureKeepsLaunchOptionsOutOfHistoryAndLogs() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let (app, process) = try await runningApp(fixture)
    defer { if process.isRunning { process.terminate() } }
    let runner = DebugSimulator(fixture, app: app, pid: process.processIdentifier)
    let sim = Destination(id: "SIM-1", name: "iPhone", platform: "iOS Simulator")
    let model = try debuggerModel(fixture, destination: sim, runner: runner)
    let manager = try #require(model.manager)
    var options = LaunchOptions()
    options.arguments = ["--private-argument"]
    options.environment = ["RIG940_MODE": "private-value"]
    let id = try await manager.start(
        container: fixture.container, scheme: "App", destination: sim, operation: .run, launch: options,
        debugger: { _ in throw AppError("Attach failed: --private-argument RIG940_MODE=private-value") })
    await manager.wait(id)
    let record = try #require(try manager.store.load().first)
    #expect(record.phase == .runFailed)
    #expect(record.error?.contains("Attach failed") == true)
    let log = try String(contentsOfFile: record.logPath, encoding: .utf8)
    for option in ["--private-argument", "RIG940_MODE", "private-value"] {
        #expect(record.error?.contains(option) == false)
        #expect(!log.contains(option))
    }
    await model.shutdown()
}

@Test(.timeLimit(.minutes(2))) @MainActor func shutdownCancelsOpenDebuggerAndStopsSimulatorRun() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let (app, process) = try await runningApp(fixture)
    defer { if process.isRunning { process.terminate() } }
    let runner = DebugSimulator(fixture, app: app, pid: process.processIdentifier)
    let sim = Destination(id: "SIM-1", name: "iPhone", platform: "iOS Simulator")
    let model = try debuggerModel(fixture, destination: sim, runner: runner)
    let (attached, signal) = AsyncStream<Bool>.makeStream()
    defer { signal.finish() }
    model.debuggerHandoff = TerminalHandoffAction { operation in
        try await operation()
        signal.yield(true)
        try await Task.sleep(for: .seconds(60))
    }
    _ = debugMenu(model).handle(KeyPress(.return))
    var handoffs = attached.makeAsyncIterator()
    try #require(await handoffs.next() == true)
    #expect(model.debugging)
    await model.shutdown()
    #expect(!model.debugging)
    #expect(model.selectedRecord?.phase == .cancelled)
    #expect(await fixture.xcode.calls.contains(["xcrun", "simctl", "terminate", "SIM-1", "com.example.app"]))
}

@Test @MainActor func debuggerCanAttachAfterStoppingMacConsoleRecording() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let (app, process) = try await runningApp(fixture)
    defer { if process.isRunning { process.terminate() } }
    let runner = DebugSimulator(fixture, app: app, pid: process.processIdentifier)
    let mac = Destination(id: "MAC-1", name: "My Mac", platform: "macOS")
    let store = ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    var run = BuildRecord(
        container: try fixture.container, scheme: "App", destination: mac, operation: .run,
        derivedData: store.derivedData(slot: 0).path, logPath: store.logURL(id: "MAC").path)
    run.phase = .cancelled
    run.error = MacAppLeftOpen.message
    run.product = Product(appPath: app.path, bundleID: "com.example.app")
    try store.save([run])
    let model = try debuggerModel(fixture, destination: mac, runner: runner)
    model.debuggerHandoff = TerminalHandoffAction { try await $0() }
    let view = debugMenu(model)
    #expect(model.menu?.filtered.first?.title == "Debug")
    _ = view.handle(KeyPress(.return))
    await model.pending?.value
    #expect(await runner.attachments == [process.processIdentifier])
    await model.shutdown()
}
