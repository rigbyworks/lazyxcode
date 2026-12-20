import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode

@MainActor private func render(_ model: WorkspaceModel, width: Int = 120, height: Int = 30) -> String {
    RenderOnce.render(
        WorkspaceView(model: model, live: false).frame(width: width, height: height), width: width,
        environment: ["NO_COLOR": "1", "LANG": "en_US.UTF-8"], isStdoutTTY: false)
}

/// The value under a Build pane label, like the terminal smoke test reads it.
private func buildValue(_ label: String, in screen: String) -> String? {
    let rows = screen.components(separatedBy: "\n")
    for (index, row) in rows.dropLast().enumerated() {
        let cells = row.components(separatedBy: "│")
        if cells.count > 1, cells[1].trimmingCharacters(in: .whitespaces) == label {
            return rows[index + 1].components(separatedBy: "│")[1].trimmingCharacters(in: .whitespaces)
        }
    }
    return nil
}

@Test @MainActor func configurationPickerSavesPerSchemeAndBuildsInTheChosenConfiguration() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.shareScheme(run: "Debug")
    let container = try fixture.container
    let client = XcodeClient(runner: fixture.xcode)
    let model = WorkspaceModel(containers: [container], client: client)
    model.preferencesRoot = fixture.state
    model.manager = try BuildManager(
        store: ProjectStore(container: container, stateRoot: fixture.state, cacheRoot: fixture.cache), client: client)
    model.schemes = ["App", "Other"]
    model.chooseScheme("App")
    await model.destinationRefresh?.value
    model.chooseDestination("MAC-1")
    let view = WorkspaceView(model: model, live: false)

    // The scheme's default shows before anything is chosen.
    #expect(buildValue("Configuration", in: render(model)) == "Debug")
    for key in ["1", "j", "j"] { _ = view.handle(KeyPress(.character(Character(key)))) }
    #expect(buildValue("Configuration", in: render(model)) == "› Debug")
    _ = view.handle(KeyPress(.return))
    #expect(model.menu?.title == "Configuration")
    #expect(model.menu?.items.map(\.title) == ["Debug · scheme default"])
    #expect(render(model).contains("Loading configurations..."))
    await model.configurationsLoad?.value
    // The scheme's default first and selected, then the project's other configurations.
    #expect(model.menu?.items.map(\.title) == ["Debug · scheme default", "Release"])
    #expect(model.menu?.index == 0)
    _ = view.handle(KeyPress(.arrowDown))
    _ = view.handle(KeyPress(.return))
    #expect(model.menu == nil)
    #expect(buildValue("Configuration", in: render(model)) == "› Release")
    let key = container.path + "\0App"
    #expect(try Preferences.load(root: fixture.state).configurations[key] == "Release")

    // Builds use the chosen configuration, and the Activity pane and output show it.
    _ = view.handle(KeyPress(.character("b")))
    for request in model.queuedRequests.values { await request.value }
    let id = try #require(model.selectedRecord?.id)
    await model.manager?.wait(id)
    #expect(model.selectedRecord?.configuration == "Release")
    let build = try #require(await fixture.xcode.calls.last { $0.last == "build" })
    #expect(Array(build.drop { $0 != "-configuration" }.prefix(2)) == ["-configuration", "Release"])
    let screen = render(model)
    #expect(screen.contains("My Mac · Release"))
    #expect(screen.contains("App · My Mac · Release"))

    // Each scheme keeps its own choice. Other has no scheme file, so its default has no name.
    _ = view.handle(KeyPress(.character("1")))
    model.chooseScheme("Other")
    #expect(buildValue("Configuration", in: render(model)) == "› Scheme default")
    model.chooseScheme("App")
    #expect(buildValue("Configuration", in: render(model)) == "› Release")

    // Choosing the scheme default again forgets the choice, so a changed scheme default is followed.
    _ = view.handle(KeyPress(.return))
    #expect(model.menu?.index == 1)
    _ = view.handle(KeyPress(.arrowUp))
    _ = view.handle(KeyPress(.return))
    await model.configurationsLoad?.value
    #expect(try Preferences.load(root: fixture.state).configurations[key] == nil)
    #expect(buildValue("Configuration", in: render(model)) == "› Debug")
    await model.shutdown()
}

@Test @MainActor func chosenConfigurationMissingFromTheProjectIsForgotten() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let container = try fixture.container
    var preferences = Preferences()
    preferences.configurations[container.path + "\0App"] = "Beta"
    let client = XcodeClient(runner: fixture.xcode)
    let model = WorkspaceModel(containers: [container], preferences: preferences, client: client)
    model.preferencesRoot = fixture.state
    model.scheme = "App"
    #expect(model.configurationLabel == "Beta")
    model.openBuildSetting(2)
    // Kept while the project's configurations are read.
    #expect(model.menu?.items.map(\.title) == ["Scheme default", "Beta"])
    await model.configurationsLoad?.value
    #expect(model.configuration == nil)
    #expect(model.status.contains("no longer has a Beta configuration"))
    #expect(model.menu?.items.map(\.title) == ["Scheme default", "Debug", "Release"])
    await model.shutdown()
}

@Test @MainActor func buildChecksTheChosenConfigurationAfterTheProjectChanges() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let container = try fixture.container
    try fixture.writeConfigurations(["Debug", "Beta", "Release"])
    let client = XcodeClient(runner: fixture.xcode)
    let store = ProjectStore(container: container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    var preferences = Preferences()
    preferences.configurations[container.path + "\0App"] = "Beta"
    let model = WorkspaceModel(containers: [container], preferences: preferences, client: client)
    model.preferencesRoot = fixture.state
    model.manager = try BuildManager(store: store, client: client)
    model.scheme = "App"
    model.destinations = [Destination(id: "MAC-1", name: "My Mac", platform: "macOS")]
    model.destinationID = "MAC-1"
    model.openBuildSetting(2)
    await model.configurationsLoad?.value
    #expect(model.menu?.items.map(\.title) == ["Scheme default", "Debug", "Beta", "Release"])
    model.closeMenu()
    // Another branch, without Beta, is checked out while the picker's list still has it.
    try fixture.writeConfigurations(["Debug", "Release"])
    _ = WorkspaceView(model: model, live: false).handle(KeyPress(.character("b")))
    for request in model.queuedRequests.values { await request.value }
    #expect(model.status == "App.xcodeproj no longer has a Beta configuration. Choose one in Build.")
    #expect(model.records.isEmpty)
    #expect(await !fixture.xcode.calls.contains { $0.last == "build" })
    await model.shutdown()
}

@Test @MainActor func configurationAndSanitizersBothCarryIntoARerun() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let container = try fixture.container
    try fixture.writeConfigurations(["Debug", "Beta", "Release"])
    let client = XcodeClient(runner: fixture.xcode)
    var preferences = Preferences()
    preferences.configurations[container.path + "\0App"] = "Beta"
    let model = WorkspaceModel(containers: [container], preferences: preferences, client: client)
    model.preferencesRoot = fixture.state
    let manager = try BuildManager(
        store: ProjectStore(container: container, stateRoot: fixture.state, cacheRoot: fixture.cache), client: client)
    model.manager = manager
    model.scheme = "App"
    model.destinations = [Destination(id: "MAC-1", name: "My Mac", platform: "macOS")]
    model.destinationID = "MAC-1"
    func settle() async {
        for request in model.queuedRequests.values { await request.value }
        for record in model.records { await manager.wait(record.id) }
    }
    func flags(_ call: [String]) -> [String] {
        Array(call.drop { $0 != "-configuration" }.prefix(2)) + call.filter { $0.contains("Sanitizer") }
    }

    // A stale configuration starts nothing, so the one-shot sanitizers stay chosen for the next try.
    try fixture.writeConfigurations(["Debug", "Release"])
    model.sanitizers = Sanitizers(mode: .address)
    model.queue(.test)
    await settle()
    #expect(model.status == "App.xcodeproj no longer has a Beta configuration. Choose one in Build.")
    #expect(model.records.isEmpty)
    #expect(model.sanitizers == Sanitizers(mode: .address))

    model.chooseConfiguration("Release")
    model.queue(.test)
    await settle()
    let original = try #require(model.records.first)
    #expect(original.configuration == "Release")
    #expect(original.sanitizers == Sanitizers(mode: .address))
    #expect(model.sanitizers == Sanitizers())

    // A rerun repeats the original's configuration and sanitizers, whatever is chosen now.
    model.chooseConfiguration("Debug")
    model.sanitizers = Sanitizers(mode: .thread)
    model.queue(.test, original: original)
    await settle()
    let rerun = try #require(model.records.first)
    #expect(rerun.id != original.id)
    #expect(rerun.configuration == "Release")
    #expect(rerun.sanitizers == Sanitizers(mode: .address))
    let tests = await fixture.xcode.calls.filter { $0.first == "xcodebuild" && $0.contains("test") }
    try #require(tests.count == 2)
    #expect(flags(tests[1]) == ["-configuration", "Release", "-enableAddressSanitizer"])
    #expect(flags(tests[1]) == flags(tests[0]))
    #expect(model.sanitizers == Sanitizers(mode: .thread))
    await model.shutdown()
}

@Test @MainActor func analyzeKeepsTheSchemesAnalyzeConfiguration() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.shareScheme(run: "Debug", analyze: "Debug")
    let container = try fixture.container
    let client = XcodeClient(runner: fixture.xcode)
    var preferences = Preferences()
    preferences.configurations[container.path + "\0App"] = "Release"
    let model = WorkspaceModel(containers: [container], preferences: preferences, client: client)
    model.preferencesRoot = fixture.state
    let manager = try BuildManager(
        store: ProjectStore(container: container, stateRoot: fixture.state, cacheRoot: fixture.cache), client: client)
    model.manager = manager
    model.chooseScheme("App")
    await model.destinationRefresh?.value
    model.chooseDestination("MAC-1")
    // Release is chosen for builds, runs, and tests, but z analyzes in the scheme's Analyze configuration.
    _ = WorkspaceView(model: model, live: false).handle(KeyPress(.character("z")))
    for request in model.queuedRequests.values { await request.value }
    let id = try #require(model.selectedRecord?.id)
    await manager.wait(id)
    #expect(model.selectedRecord?.operation == .analyze)
    #expect(model.selectedRecord?.configuration == "Debug")
    let analyze = try #require(await fixture.xcode.calls.last { $0.last == "analyze" })
    #expect(Array(analyze.drop { $0 != "-configuration" }.prefix(2)) == ["-configuration", "Debug"])
    #expect(model.configuration == "Release")
    await model.shutdown()
}

@Test @MainActor func packageActionsIgnoreTheChosenConfiguration() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let container = try fixture.container
    let client = XcodeClient(runner: fixture.xcode)
    // Beta is chosen but gone from the project, which a build would refuse.
    var preferences = Preferences()
    preferences.configurations[container.path + "\0App"] = "Beta"
    let model = WorkspaceModel(containers: [container], preferences: preferences, client: client)
    model.preferencesRoot = fixture.state
    let manager = try BuildManager(
        store: ProjectStore(container: container, stateRoot: fixture.state, cacheRoot: fixture.cache), client: client)
    model.manager = manager
    model.managers[container.path] = manager
    model.scheme = "App"
    model.queue(.resolvePackages)
    for request in model.queuedRequests.values { await request.value }
    let record = try #require(model.records.first)
    await manager.wait(record.id)
    #expect(model.records.first?.operation == .resolvePackages)
    #expect(model.records.first?.configuration == nil)
    #expect(!model.status.contains("no longer has a Beta configuration"))
    let resolve = try #require(await fixture.xcode.calls.last { $0.contains("-resolvePackageDependencies") })
    #expect(!resolve.contains("-configuration"))
    #expect(model.configuration == "Beta")
    await model.shutdown()
}

@Test(arguments: [(80, 24), (120, 30), (60, 15), (44, 10)]) @MainActor
func buildPaneFitsTheConfigurationRow(width: Int, height: Int) {
    let model = WorkspaceModel(containers: [
        Container(kind: .project, name: "Example.xcodeproj", path: "/Example.xcodeproj")
    ])
    model.scheme = "Example"
    model.destinations = [Destination(id: "sim", name: "iPhone 16", os: "18.4", platform: "iOS Simulator")]
    model.destinationID = "sim"
    model.schemeConfigurations = SchemeConfigurations(run: "Debug", test: "Debug")
    model.pane = 0
    let screen = render(model, width: width, height: height)
    #expect(screen.contains("Scheme"))
    #expect(screen.contains("iPhone 16"))
    #expect(screen.contains("Configuration") || screen.contains("Configuration: Debug"))
    #expect(screen.contains("Debug"))
    if height >= 24 {
        // Room for the destination's platform and the cache too.
        #expect(screen.contains("iOS Simulator · 18.4"))
        #expect(screen.contains("[c] Clear"))
    }
}
