import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode

/// Stands in for simctl and xcodebuild. Records the simctl commands that change a simulator.
actor SimulatorActionRunner: CommandRunning {
    var state: String
    var installed: Set<String>
    /// The bundle identifier the build settings report, by destination.
    var settingsBundleIDs: [String: String]
    var commands: [[String]] = []
    var settingsCalls = 0
    init(state: String = "Booted", installed: Set<String> = [], settingsBundleIDs: [String: String] = [:]) {
        self.state = state
        self.installed = installed
        self.settingsBundleIDs = settingsBundleIDs
    }
    func setState(_ value: String) { state = value }
    func install(_ bundleID: String) { installed.insert(bundleID) }
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        if executable == "xcodebuild" {
            settingsCalls += 1
            let destination = arguments[(arguments.firstIndex(of: "-destination") ?? 0) + 1]
            let id = destination.replacingOccurrences(of: "id=", with: "")
            let settings: [String: String] = [
                "WRAPPER_EXTENSION": "app", "PRODUCT_BUNDLE_IDENTIFIER": settingsBundleIDs[id] ?? "",
                "FULL_PRODUCT_NAME": "App.app", "TARGET_BUILD_DIR": "/Build",
            ]
            return try JSONSerialization.data(withJSONObject: [["buildSettings": settings]])
        }
        if arguments.starts(with: ["simctl", "list"]) {
            let device: [String: Any] = ["udid": simulatorActionID, "isAvailable": true, "state": state]
            return try JSONSerialization.data(withJSONObject: ["devices": ["ios": [device]]])
        }
        if arguments.starts(with: ["simctl", "get_app_container"]) {
            guard installed.contains(arguments[3]) else { throw AppError("No such app") }
            return Data("/Containers/App.app\n".utf8)
        }
        commands.append(arguments)
        return Data()
    }
}

private let simulatorActionID = "5C2F8D2E-7B7A-4B4A-9E1D-6A8F0C1B2D3E"
private let simulator = Destination(
    id: simulatorActionID, name: "QA phone", os: "27.0", platform: "iOS Simulator", state: "Booted")

/// A project folder and a state folder that are removed afterwards, so tests never touch real preferences.
private struct SimulatorActionFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lazyxcode-sim-\(UUID().uuidString)")
    var project: URL { root.appendingPathComponent("App") }
    var container: Container {
        Container(kind: .project, name: "App.xcodeproj", path: project.appendingPathComponent("App.xcodeproj").path)
    }
    init() throws {
        try FileManager.default.createDirectory(
            at: project.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true)
    }
    func write(_ text: String, to path: String, in directory: URL? = nil) throws {
        let url = (directory ?? project).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    @MainActor func model(_ runner: SimulatorActionRunner, target: Destination? = simulator) -> WorkspaceModel {
        let model = WorkspaceModel(containers: [container], client: XcodeClient(runner: runner))
        model.preferencesRoot = root.appendingPathComponent("state")
        model.scheme = "App"
        if let target {
            model.destinations = [target]
            model.destinationID = target.id
        }
        return model
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@MainActor private func finish(_ model: WorkspaceModel) async {
    while let pending = model.pending { await pending.value }
}

@Test @MainActor func colonMenuExplainsSimulatorActionsWithoutASimulatorTarget() async throws {
    let fixture = try SimulatorActionFixture()
    defer { fixture.remove() }
    let runner = SimulatorActionRunner()
    let mac = Destination(id: "mac", name: "My Mac", platform: "macOS")
    for (target, reason) in [(nil, "No simulator is selected"), (mac, "My Mac isn't a simulator")] {
        let model = fixture.model(runner, target: target)
        model.actionMenu()
        let items = try #require(model.menu?.items.filter { $0.title.hasPrefix("Simulator: ") })
        #expect(
            items.map(\.title) == [
                "Simulator: Open URL (choose a simulator target)", "Simulator: Send push (choose a simulator target)",
                "Simulator: Permissions (choose a simulator target)", "Simulator: Location (choose a simulator target)",
                "Simulator: Appearance (choose a simulator target)",
            ])
        items[0].action()
        #expect(model.menu == nil)
        #expect(model.status == "\(reason). Choose a simulator as the target, or use one from Devices (d).")
    }
    #expect(await runner.commands.isEmpty)
}

@Test @MainActor func keyboardOpensURLAndOffersItAgainFromProjectPreferences() async throws {
    let fixture = try SimulatorActionFixture()
    defer { fixture.remove() }
    let runner = SimulatorActionRunner()
    let model = fixture.model(runner)
    let view = WorkspaceView(model: model, live: false)
    let renderer = DefaultRenderer()
    func frame() -> String {
        renderer.render(view.frame(width: 100, height: 30), proposal: .init(width: 100, height: 30)).rasterSurface
            .lines.joined(separator: "\n")
    }
    func type(_ text: String) { for character in text { _ = view.handle(KeyPress(.character(character))) } }

    _ = view.handle(KeyPress(.character(":")))
    type("Open URL")
    _ = view.handle(KeyPress(.return))
    #expect(model.menu?.title == "Open URL · QA phone")
    #expect(model.menu?.items.map(\.title) == ["Enter a URL..."])
    _ = view.handle(KeyPress(.return))
    #expect(model.menu == nil)
    type("not a url")
    _ = view.handle(KeyPress(.return))
    #expect(model.textPrompt?.error == "Enter a URL with a scheme, such as myapp://")
    #expect(frame().contains("Enter a URL with a scheme"))
    _ = view.handle(KeyPress(.character("u"), modifiers: .ctrl))
    type("myapp://item/42")
    #expect(frame().contains("URL: myapp://item/42"))
    #expect(frame().contains("[Enter] Send  [Esc] Cancel  [Ctrl-U] Clear"))
    _ = view.handle(KeyPress(.return))
    #expect(model.textPrompt == nil)
    await finish(model)
    #expect(await runner.commands == [["simctl", "openurl", simulatorActionID, "myapp://item/42"]])
    #expect(model.status == "Opened myapp://item/42 on QA phone")

    // A new window reads the URL back from the project's preferences.
    let saved = try Preferences.load(root: fixture.root.appendingPathComponent("state"))
    #expect(saved.recentURLs[fixture.container.path] == ["myapp://item/42"])
    let reopened = fixture.model(runner)
    reopened.preferences = saved
    reopened.openURLMenu(simulator)
    #expect(reopened.menu?.items.map(\.title) == ["Enter a URL...", "myapp://item/42"])
    reopened.menu?.index = 1
    reopened.activateMenu()
    await finish(reopened)
    #expect(await runner.commands.count == 2)
}

@Test @MainActor func simulatorActionsExplainAShutDownSimulatorAndAMissingApp() async throws {
    let fixture = try SimulatorActionFixture()
    defer { fixture.remove() }
    let runner = SimulatorActionRunner(state: "Shutdown", settingsBundleIDs: [simulatorActionID: "com.example.app"])
    let model = fixture.model(runner)
    model.appearanceMenu(simulator)
    model.menu?.index = 1
    model.activateMenu()
    await finish(model)
    #expect(model.status == "QA phone isn't booted. Open it from the Devices window, then try again.")

    await runner.setState("Booted")
    model.permissionsMenu(simulator)
    model.activateMenu()
    model.activateMenu()
    await finish(model)
    #expect(model.status == "com.example.app isn't installed on QA phone. Build and run it there first.")
    #expect(await runner.commands.isEmpty)

    model.appearanceMenu(simulator)
    model.menu?.index = 1
    model.activateMenu()
    await finish(model)
    #expect(await runner.commands == [["simctl", "ui", simulatorActionID, "appearance", "dark"]])
    #expect(model.status == "Switched QA phone to dark mode")
}

/// A run on another destination may have built an app with another bundle identifier, so it must not choose the app
/// that a push or permission change goes to.
@Test @MainActor func appComesFromTheChosenSimulatorNotTheLatestRunElsewhere() async throws {
    let fixture = try SimulatorActionFixture()
    defer { fixture.remove() }
    let runner = SimulatorActionRunner(
        installed: ["com.example.ios", "com.example.ios.run"],
        settingsBundleIDs: [simulatorActionID: "com.example.ios", "mac": "com.example.mac"])
    let model = fixture.model(runner)
    let store = ProjectStore(
        container: fixture.container, stateRoot: fixture.root.appendingPathComponent("state"),
        cacheRoot: fixture.root.appendingPathComponent("cache"))
    func run(on destination: Destination, bundleID: String) -> BuildRecord {
        var record = BuildRecord(
            container: fixture.container, scheme: "App", destination: destination, operation: .run,
            derivedData: "/Derived", logPath: "/Logs/run.log")
        record.phase = .succeeded
        record.product = Product(appPath: "/Build/App.app", bundleID: bundleID)
        return record
    }
    try store.save([run(on: Destination(id: "mac", name: "My Mac", platform: "macOS"), bundleID: "com.example.mac")])
    model.manager = try BuildManager(store: store)
    #expect(try await model.appBundleID(on: simulator) == "com.example.ios")
    #expect(await runner.settingsCalls == 1)

    model.permissionsMenu(simulator)
    model.menu?.query = "Camera"
    model.activateMenu()
    #expect(model.menu?.items.map(\.title) == ["Grant", "Revoke", "Reset, ask again"])
    model.activateMenu()
    await finish(model)
    #expect(
        await runner.commands == [["simctl", "privacy", simulatorActionID, "grant", "camera", "com.example.ios"]])
    #expect(model.status == "Granted Camera for com.example.ios on QA phone")

    var latest = run(on: simulator, bundleID: "com.example.ios.run")
    latest.startedAt = Date().addingTimeInterval(1)
    try store.save([latest] + model.records)
    model.manager = try BuildManager(store: store)
    #expect(try await model.appBundleID(on: simulator) == "com.example.ios.run")
    #expect(await runner.settingsCalls == 2)
}

@Test @MainActor func notificationsPermissionExplainsThatSimctlCannotChangeIt() async throws {
    let fixture = try SimulatorActionFixture()
    defer { fixture.remove() }
    let runner = SimulatorActionRunner()
    let model = fixture.model(runner)
    model.permissionsMenu(simulator)
    #expect(model.menu?.items.last?.title == "Notifications (not supported by simctl)")
    model.menu?.query = "Notifications"
    model.activateMenu()
    #expect(model.menu == nil)
    #expect(model.status.hasPrefix("simctl can't grant, revoke, or reset the notification permission."))
    #expect(await runner.commands.isEmpty)
}

@Test @MainActor func sendPushOffersProjectPayloadsAndSendsTheChosenFile() async throws {
    let fixture = try SimulatorActionFixture()
    defer { fixture.remove() }
    try fixture.write(#"{"aps":{"alert":"Hi"}}"#, to: "Payloads/welcome.apns")
    try fixture.write(#"{"aps":{"badge":1}}"#, to: "Payloads/badge.json")
    try fixture.write(#"{"images":[]}"#, to: "Assets.xcassets/Contents.json")
    try fixture.write("{}", to: "build/Output.json")
    try fixture.write("{}", to: "outside.json", in: fixture.root)
    try FileManager.default.createSymbolicLink(
        at: fixture.project.appendingPathComponent("linked.json"),
        withDestinationURL: fixture.root.appendingPathComponent("outside.json"))
    let runner = SimulatorActionRunner(
        installed: ["com.example.app"], settingsBundleIDs: [simulatorActionID: "com.example.app"])
    let model = fixture.model(runner)
    model.actionMenu()
    model.menu?.query = "Send push"
    model.activateMenu()
    await finish(model)
    #expect(model.menu?.title == "Send push · QA phone")
    #expect(
        model.menu?.items.map(\.title) == [
            "Enter a payload file path...", "Payloads/badge.json", "Payloads/welcome.apns",
        ])
    #expect(model.status == "2 push payload files in App")
    model.menu?.index = 2
    model.activateMenu()
    await finish(model)
    let file = fixture.project.appendingPathComponent("Payloads/welcome.apns").path
    #expect(await runner.commands == [["simctl", "push", simulatorActionID, "com.example.app", file]])
    #expect(model.status == "Sent welcome.apns to com.example.app on QA phone")

    // A typed path is relative to the project folder.
    model.pushMenu(simulator)
    await finish(model)
    model.activateMenu()
    model.textPrompt?.text = "Payloads/missing.json"
    model.submitTextPrompt()
    #expect(
        model.textPrompt?.error == "No file at " + fixture.project.appendingPathComponent("Payloads/missing.json").path)
    model.textPrompt?.text = "Payloads/badge.json"
    model.submitTextPrompt()
    #expect(model.textPrompt == nil)
    await finish(model)
    #expect(await runner.commands.count == 2)
}

@Test @MainActor func locationValidatesCoordinatesAndOffersRecentOnes() async throws {
    let fixture = try SimulatorActionFixture()
    defer { fixture.remove() }
    let runner = SimulatorActionRunner()
    let model = fixture.model(runner)
    model.locationMenu(simulator)
    model.activateMenu()
    model.textPrompt?.text = "91,0"
    model.submitTextPrompt()
    #expect(model.textPrompt?.error == "Enter latitude,longitude in degrees, such as 37.3349,-122.0090")
    model.textPrompt?.text = "37.3349, -122.0090"
    model.submitTextPrompt()
    await finish(model)
    #expect(await runner.commands == [["simctl", "location", simulatorActionID, "set", "37.3349,-122.0090"]])
    #expect(model.status == "Set the location of QA phone to 37.3349,-122.0090")
    model.locationMenu(simulator)
    #expect(model.menu?.items.map(\.title) == ["Enter a coordinate...", "37.3349,-122.0090"])
}

@Test @MainActor func devicesEnterMenuOffersSimulatorActionsForABootedSimulator() async throws {
    let fixture = try SimulatorActionFixture()
    defer { fixture.remove() }
    let model = fixture.model(SimulatorActionRunner())
    model.simulatorInventory = try SimulatorInventory.parse(
        Data(
            #"""
            {"runtimes":[{"identifier":"ios","name":"iOS 27.0","version":"27.0","isAvailable":true}],
             "devices":{"ios":[
               {"udid":"booted","name":"Booted phone","state":"Booted","isAvailable":true},
               {"udid":"off","name":"Off phone","state":"Shutdown","isAvailable":true}]}}
            """#.utf8))
    model.showingDevices = true
    let actions = ["Open URL...", "Send push...", "Permissions...", "Location...", "Appearance..."]
    model.selectedDeviceID = "booted"
    model.activate()
    #expect(model.menu?.title == "Booted phone")
    #expect(actions.allSatisfy { action in model.menu?.items.contains { $0.title == action } == true })
    model.menu?.query = "Appearance"
    model.activateMenu()
    #expect(model.menu?.title == "Appearance · Booted phone")
    model.back()
    model.back()
    model.selectedDeviceID = "off"
    model.activate()
    #expect(model.menu?.title == "Off phone")
    #expect(model.menu?.items.contains { actions.contains($0.title) } == false)
}
