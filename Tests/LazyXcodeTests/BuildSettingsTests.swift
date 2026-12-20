import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Synchronization
import Testing

@testable import LazyXcode

/// Answers `-showBuildSettings` for the app and widget of scheme App, by configuration and destination, and passes
/// every other command to a `FakeXcode`.
private actor SettingsXcode: CommandRunning {
    let base: FakeXcode?
    var settingsCalls: [[String]] = []
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init(base: FakeXcode? = nil) { self.base = base }

    /// Keeps `-showBuildSettings` from answering until `release()`.
    func hold() { held = true }
    func release() {
        held = false
        for continuation in waiting { continuation.resume() }
        waiting = []
    }

    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        guard executable == "xcodebuild", arguments.contains("-showBuildSettings") else {
            return try await base?.run(executable, arguments, output: output) ?? Data()
        }
        settingsCalls.append(arguments)
        if held { await withCheckedContinuation { waiting.append($0) } }
        func value(_ flag: String) -> String? { arguments.firstIndex(of: flag).map { arguments[$0 + 1] } }
        let configuration = value("-configuration") ?? "Debug"
        let mac = value("-destination") == "id=MAC-1"
        var app = [
            "CONFIGURATION": configuration,
            "PRODUCT_BUNDLE_IDENTIFIER": "com.example.app",
            "SDKROOT": mac ? "macosx" : "iphonesimulator",
            "SWIFT_OPTIMIZATION_LEVEL": configuration == "Debug" ? "-Onone" : "-O",
            "IPHONEOS_DEPLOYMENT_TARGET": "17.0",
        ]
        if configuration == "Debug" { app["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = "DEBUG" }
        let widget = ["CONFIGURATION": configuration, "PRODUCT_BUNDLE_IDENTIFIER": "com.example.app.widget"]
        return try JSONSerialization.data(withJSONObject: [
            ["action": "build", "target": "App", "buildSettings": app],
            ["action": "build", "target": "Widget", "buildSettings": widget],
        ])
    }
}

@MainActor private func settingsModel(_ runner: SettingsXcode) -> (WorkspaceModel, WorkspaceView, Messages) {
    let model = WorkspaceModel(
        containers: [Container(kind: .project, name: "App.xcodeproj", path: "/BuildSettingsTests/App.xcodeproj")],
        client: XcodeClient(runner: runner))
    model.schemes = ["App"]
    model.scheme = "App"
    model.destinations = [
        Destination(id: "SIM-1", name: "iPhone 16", os: "18.4", platform: "iOS Simulator"),
        Destination(id: "MAC-1", name: "My Mac", platform: "macOS"),
    ]
    model.destinationID = "SIM-1"
    model.status = "Ready"
    let copied = Messages()
    model.copyText = { text in
        copied.list.withLock { $0.append(text) }
        return true
    }
    return (model, WorkspaceView(model: model, live: false), copied)
}

@MainActor private func render(_ view: WorkspaceView, width: Int = 120, height: Int = 30) -> String {
    RenderOnce.render(
        view.frame(width: width, height: height), width: width, environment: ["NO_COLOR": "1", "LANG": "en_US.UTF-8"],
        isStdoutTTY: false)
}

@MainActor private func type(_ text: String, into view: WorkspaceView) {
    for character in text { _ = view.handle(KeyPress(.character(character))) }
}

@MainActor private func settled(_ model: WorkspaceModel) async {
    for task in Array(model.buildSettingsLoads.values) { await task.value }
}

@Test @MainActor func buildSettingsLoadInTheBackgroundAndAreKeptForTheSession() async throws {
    let runner = SettingsXcode()
    await runner.hold()
    let (model, view, _) = settingsModel(runner)
    #expect(view.handle(KeyPress(.character("s"))) == .handled)
    #expect(model.settingsBrowser != nil)
    #expect(model.buildSettingsLoading)
    // Loading doesn't hold the workspace: nothing is pending, and closing the view leaves other keys working.
    #expect(!model.loading)
    var screen = render(view)
    #expect(screen.contains("Build settings · App · Scheme configuration · iPhone 16 (18.4)"))
    #expect(screen.contains("Loading build settings..."))
    _ = view.handle(KeyPress(.escape))
    #expect(model.settingsBrowser == nil)
    _ = view.handle(KeyPress(.character("3")))
    #expect(model.pane == 2)
    _ = view.handle(KeyPress(.character(":")))
    #expect(model.menu?.title == "Actions")
    model.closeMenu()

    await runner.release()
    await settled(model)
    _ = view.handle(KeyPress(.character("s")))
    screen = render(view)
    #expect(screen.contains("Build settings · App · Debug · iPhone 16 (18.4)"))
    #expect(screen.contains("8 settings · Enter copies NAME = value"))
    #expect(screen.contains("App"))
    #expect(screen.contains("› CONFIGURATION = Debug"))
    #expect(screen.contains("SDKROOT = iphonesimulator"))
    #expect(screen.contains("Widget"))
    #expect(screen.contains("PRODUCT_BUNDLE_IDENTIFIER = com.example.app.widget"))
    #expect(model.footer(width: 120).contains("[Enter] Copy"))
    #expect(await runner.settingsCalls.count == 1)
    let arguments = try #require(await runner.settingsCalls.first)
    #expect(arguments.contains("id=SIM-1"))
    #expect(!arguments.contains("-configuration"))

    // Ctrl-R asks Xcode again.
    _ = view.handle(KeyPress(.character("r"), modifiers: .ctrl))
    await settled(model)
    #expect(await runner.settingsCalls.count == 2)
    #expect(render(view).contains("SDKROOT = iphonesimulator"))
    await model.shutdown()
}

@Test @MainActor func typingFiltersBuildSettingsAndEnterCopiesTheSelectedOne() async throws {
    let runner = SettingsXcode()
    let (model, view, copied) = settingsModel(runner)
    _ = view.handle(KeyPress(.character("s")))
    await settled(model)

    // By name: both targets have a bundle identifier.
    type("bundle", into: view)
    var screen = render(view)
    #expect(screen.contains("/ bundle"))
    #expect(screen.contains("2 settings"))
    #expect(screen.contains("› PRODUCT_BUNDLE_IDENTIFIER = com.example.app"))
    #expect(screen.contains("Widget"))
    #expect(!screen.contains("SDKROOT"))
    _ = view.handle(KeyPress(.arrowDown))
    _ = view.handle(KeyPress(.return))
    #expect(copied.all == ["PRODUCT_BUNDLE_IDENTIFIER = com.example.app.widget"])
    #expect(model.status == "Copied PRODUCT_BUNDLE_IDENTIFIER = com.example.app.widget")
    #expect(render(view).contains("Copied PRODUCT_BUNDLE_IDENTIFIER"))

    // By value, ignoring case.
    _ = view.handle(KeyPress(.character("u"), modifiers: .ctrl))
    type("IPHONESIM", into: view)
    screen = render(view)
    #expect(screen.contains("1 setting ·"))
    #expect(screen.contains("› SDKROOT = iphonesimulator"))
    #expect(!screen.contains("Widget"))
    _ = view.handle(KeyPress(.return))
    #expect(copied.all.last == "SDKROOT = iphonesimulator")

    type("zz", into: view)
    #expect(render(view).contains("No settings match"))
    _ = view.handle(KeyPress(.return))
    #expect(model.status == "No setting to copy")
    // Esc clears the filter, then closes.
    _ = view.handle(KeyPress(.escape))
    #expect(model.settingsBrowser?.query == "")
    _ = view.handle(KeyPress(.escape))
    #expect(model.settingsBrowser == nil)
    #expect(view.handle(KeyPress(.character("b"))) == .handled)
    await model.shutdown()
}

@Test @MainActor func buildSettingsShowTheConfigurationChosenForBuilds() async throws {
    let runner = SettingsXcode()
    let (model, view, _) = settingsModel(runner)
    model.preferences.configurations[model.container.path + "\0App"] = "Release"
    _ = view.handle(KeyPress(.character("s")))
    #expect(model.settingsBrowser?.configuration == "Release")
    await settled(model)
    #expect(render(view).contains("Build settings · App · Release · iPhone 16 (18.4)"))
    let arguments = try #require(await runner.settingsCalls.first)
    #expect(Array(arguments.drop { $0 != "-configuration" }.prefix(2)) == ["-configuration", "Release"])
    await model.shutdown()
}

@Test @MainActor func compareShowsOnlyTheSettingsThatDifferBetweenConfigurations() async throws {
    let runner = SettingsXcode()
    let (model, view, copied) = settingsModel(runner)
    _ = view.handle(KeyPress(.character("s")))
    await settled(model)
    await model.configurationsLoad?.value
    // The project file is a stand-in.
    model.configurations = ["Debug", "Release"]

    _ = view.handle(KeyPress(.tab))
    #expect(model.menu?.title == "Build settings")
    #expect(
        model.menu?.items.map(\.title) == [
            "Show Debug", "Show Release", "Compare Debug with Release",
            "Compare iPhone 16 (18.4) with My Mac · Mac",
        ])
    type("compare debug", into: view)
    _ = view.handle(KeyPress(.return))
    #expect(model.menu == nil)
    #expect(model.settingsBrowser?.comparison == .configuration("Release"))
    await settled(model)
    var screen = render(view)
    #expect(screen.contains("Build settings · App · Debug ↔ Release · iPhone 16 (18.4)"))
    #expect(screen.contains("4 differences"))
    #expect(screen.contains("SWIFT_OPTIMIZATION_LEVEL"))
    #expect(screen.contains("Debug    -Onone"))
    #expect(screen.contains("Release  -O"))
    #expect(screen.contains("SWIFT_ACTIVE_COMPILATION_CONDITIONS"))
    #expect(screen.contains("Release  (not set)"))
    // Settings that match are left out.
    #expect(!screen.contains("SDKROOT"))
    #expect(!screen.contains("IPHONEOS_DEPLOYMENT_TARGET"))

    type("optim", into: view)
    screen = render(view)
    #expect(screen.contains("1 difference"))
    #expect(screen.contains("› Debug    -Onone"))
    _ = view.handle(KeyPress(.arrowDown))
    _ = view.handle(KeyPress(.return))
    #expect(copied.all == ["SWIFT_OPTIMIZATION_LEVEL = -O"])

    // The scheme's own configuration loaded once, and Release once.
    #expect(await runner.settingsCalls.count == 2)
    #expect(await runner.settingsCalls.last?.contains("Release") == true)

    _ = view.handle(KeyPress(.tab))
    type("stop", into: view)
    _ = view.handle(KeyPress(.return))
    #expect(model.settingsBrowser?.comparison == nil)
    _ = view.handle(KeyPress(.tab))
    type("show release", into: view)
    _ = view.handle(KeyPress(.return))
    await settled(model)
    screen = render(view)
    #expect(screen.contains("Build settings · App · Release · iPhone 16 (18.4)"))
    #expect(screen.contains("SWIFT_OPTIMIZATION_LEVEL = -O"))
    #expect(await runner.settingsCalls.count == 2)
    await model.shutdown()
}

@Test @MainActor func compareShowsTheSettingsThatDifferBetweenDestinations() async throws {
    let runner = SettingsXcode()
    let (model, view, _) = settingsModel(runner)
    _ = view.handle(KeyPress(.character("s")))
    await settled(model)
    _ = view.handle(KeyPress(.tab))
    type("my mac", into: view)
    _ = view.handle(KeyPress(.return))
    await settled(model)
    let screen = render(view)
    #expect(screen.contains("Build settings · App · Debug · iPhone 16 (18.4) ↔ My Mac"))
    #expect(screen.contains("1 difference"))
    #expect(screen.contains("SDKROOT"))
    #expect(screen.contains("iPhone 16 (18.4)  iphonesimulator"))
    #expect(screen.contains("My Mac            macosx"))
    let arguments = await runner.settingsCalls
    #expect(arguments.count == 2)
    #expect(arguments.last?.contains("id=MAC-1") == true)
    await model.shutdown()
}

@Test @MainActor func buildSettingsReportXcodeFailuresAndMissingChoices() async throws {
    actor Failing: CommandRunning {
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            throw AppError("xcodebuild: error: The project is damaged")
        }
    }
    let model = WorkspaceModel(
        containers: [Container(kind: .project, name: "App.xcodeproj", path: "/BuildSettingsTests/App.xcodeproj")],
        client: XcodeClient(runner: Failing()))
    let view = WorkspaceView(model: model, live: false)
    _ = view.handle(KeyPress(.character("s")))
    #expect(render(view).contains("Choose a scheme and destination first."))
    model.scheme = "App"
    model.destinations = [Destination(id: "MAC-1", name: "My Mac", platform: "macOS")]
    model.destinationID = "MAC-1"
    model.tick()
    await settled(model)
    #expect(render(view).contains("The project is damaged"))
    model.cloudMode = true
    model.closeBuildSettings()
    model.showBuildSettings()
    #expect(model.settingsBrowser == nil)
    #expect(model.status.contains("local builds"))
    await model.shutdown()
}

@Test func settingsOptionsParse() throws {
    #expect(
        try SettingsCommand.parse([
            "--target", "App", "--filter=sdk", "--json", "--scheme", "App", "--destination", "My Mac",
            "--configuration=Release",
        ])
            == SettingsCommand.Options(
                scheme: "App", destination: "My Mac", configuration: "Release", target: "App", filter: "sdk",
                json: true))
    #expect(try SettingsCommand.parse(["-h"]).help)
    #expect(throws: ActivityCommand.UsageError("--filter needs a value")) { try SettingsCommand.parse(["--filter"]) }
    #expect(throws: ActivityCommand.UsageError("unknown option --bogus")) { try SettingsCommand.parse(["--bogus"]) }
}

@Test @MainActor func settingsCommandPrintsTheFilteredSettingsOfTheSavedChoices() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let runner = SettingsXcode(base: fixture.xcode)
    func run(_ arguments: [String]) async -> (status: Int32, output: String, errors: String) {
        let standard = Mutex("")
        let errors = Mutex("")
        let status = await SettingsCommand.run(
            arguments, directory: fixture.project, client: XcodeClient(runner: runner), stateRoot: fixture.state,
            cacheRoot: fixture.cache,
            output: ActivityCommand.Output(
                standard: { line in standard.withLock { $0 += line + "\n" } },
                error: { line in errors.withLock { $0 += line + "\n" } }))
        return (status, standard.withLock { $0 }, errors.withLock { $0 })
    }

    var result = await run(["--filter", "bundle"])
    #expect(result.status == 0)
    #expect(
        result.output == """
            App
              PRODUCT_BUNDLE_IDENTIFIER = com.example.app

            Widget
              PRODUCT_BUNDLE_IDENTIFIER = com.example.app.widget

            """)
    let arguments = try #require(await runner.settingsCalls.last)
    #expect(arguments.contains("id=SIM-1"))
    let store = ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    #expect(arguments.contains(store.derivedData(slot: 0).path))

    result = await run(["--target", "App", "--destination", "My Mac", "--configuration", "Release", "--json"])
    #expect(result.status == 0)
    let document = try JSONValue.decode(Data(result.output.utf8))
    #expect(document["scheme"] == "App")
    #expect(document["configuration"] == "Release")
    #expect(document["destination"]["id"] == "MAC-1")
    #expect(document["targets"].array.map { $0["target"] } == ["App"])
    #expect(document["targets"].array.first?["settings"]["SDKROOT"] == "macosx")
    #expect(document["targets"].array.first?["settings"]["SWIFT_OPTIMIZATION_LEVEL"] == "-O")

    result = await run(["--json"])
    #expect(try JSONValue.decode(Data(result.output.utf8))["configuration"] == "Debug")

    // The configuration saved for builds is the default, and a name the project lacks is refused with its list.
    try fixture.savePreferences(destination: "SIM-1", configuration: "Release")
    result = await run(["--json"])
    #expect(try JSONValue.decode(Data(result.output.utf8))["configuration"] == "Release")
    #expect(
        Array((await runner.settingsCalls.last ?? []).drop { $0 != "-configuration" }.prefix(2)) == [
            "-configuration", "Release",
        ])
    result = await run(["--configuration", "Profile"])
    #expect(result.status == 2)
    #expect(result.errors.contains("App.xcodeproj has no build configuration named “Profile”."))
    #expect(result.errors.contains("Configurations:\n  Debug\n  Release"))

    result = await run(["--filter", "nothing-matches"])
    #expect(result.status == 0)
    #expect(result.output == "No build settings match “nothing-matches”.\n")

    result = await run(["--target", "Missing"])
    #expect(result.status == 2)
    #expect(result.errors.contains("App builds no target named “Missing”. Targets: App, Widget"))

    result = await run(["--bogus"])
    #expect(result.status == 2)
    #expect(result.errors.contains("Usage: lazyxcode settings"))
}

/// The live terminal keeps views between frames, so the view must redraw when settings arrive.
@Test @MainActor func retainedFramesFollowTheLoadedSettings() async throws {
    let runner = SettingsXcode()
    await runner.hold()
    let (model, view, _) = settingsModel(runner)
    let frame = view.frame(width: 120, height: 30)
    let renderer = DefaultRenderer()
    func screen() -> String {
        renderer.render(frame, proposal: .init(width: 120, height: 30)).rasterSurface.lines.joined(separator: "\n")
    }
    _ = view.handle(KeyPress(.character("s")))
    #expect(screen().contains("Scheme configuration"))
    await runner.release()
    await settled(model)
    let loaded = screen()
    #expect(loaded.contains("Build settings · App · Debug · iPhone 16 (18.4)"))
    #expect(loaded.contains("8 settings"))
    await model.shutdown()
}

/// The Build settings view takes typing only while it's open, so URL entry and the simulator actions keep their keys.
@Test @MainActor func buildSettingsLeaveSimulatorActionsAndURLEntryWorking() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lazyxcode-settings-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let id = "5C2F8D2E-7B7A-4B4A-9E1D-6A8F0C1B2D3E"
    let runner = SimulatorActionRunner(settingsBundleIDs: [id: "com.example.app"])
    let model = WorkspaceModel(
        containers: [Container(kind: .project, name: "App.xcodeproj", path: root.path + "/App.xcodeproj")],
        client: XcodeClient(runner: runner))
    model.preferencesRoot = root.appendingPathComponent("state")
    model.scheme = "App"
    model.destinations = [
        Destination(id: id, name: "QA phone", os: "27.0", platform: "iOS Simulator", state: "Booted")
    ]
    model.destinationID = id
    let view = WorkspaceView(model: model, live: false)

    _ = view.handle(KeyPress(.character("s")))
    await settled(model)
    type("bundle", into: view)
    #expect(render(view).contains("PRODUCT_BUNDLE_IDENTIFIER = com.example.app"))
    _ = view.handle(KeyPress(.escape))
    _ = view.handle(KeyPress(.escape))
    #expect(model.settingsBrowser == nil)

    // The new entry sits with the project's setup, apart from the simulator and test entries.
    _ = view.handle(KeyPress(.character(":")))
    let titles = try #require(model.menu?.items.map(\.title))
    let index = try #require(titles.firstIndex(of: "Search and compare build settings"))
    #expect(titles[index - 1] == "Set up editor completion (buildServer.json)")
    #expect(titles[index + 1] == "Reload schemes and destinations")

    type("Open URL", into: view)
    _ = view.handle(KeyPress(.return))
    _ = view.handle(KeyPress(.return))
    #expect(model.textPrompt != nil)
    // s is text in the URL prompt, and Ctrl-U clears the prompt.
    type("s", into: view)
    #expect(model.textPrompt?.text == "s")
    #expect(model.settingsBrowser == nil)
    _ = view.handle(KeyPress(.character("u"), modifiers: .ctrl))
    #expect(model.textPrompt?.text == "")
    type("myapp://settings", into: view)
    _ = view.handle(KeyPress(.return))
    while let pending = model.pending { await pending.value }
    #expect(await runner.commands == [["simctl", "openurl", id, "myapp://settings"]])

    // In Devices, s is not the Build settings key.
    _ = view.handle(KeyPress(.character("d")))
    _ = view.handle(KeyPress(.character("s")))
    #expect(model.showingDevices)
    #expect(model.settingsBrowser == nil)
    await model.shutdown()
}
