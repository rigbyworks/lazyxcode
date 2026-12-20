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
    await model.configurationLoad?.value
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
    await model.configurationLoad?.value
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
    // Kept while Xcode lists the configurations.
    #expect(model.menu?.items.map(\.title) == ["Scheme default", "Beta"])
    await model.configurationLoad?.value
    #expect(model.configuration == nil)
    #expect(model.status.contains("no longer has a Beta configuration"))
    #expect(model.menu?.items.map(\.title) == ["Scheme default", "Debug", "Release"])
    await model.shutdown()
}

@Test @MainActor func buildChecksTheChosenConfigurationAfterTheProjectChanges() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let container = try fixture.container
    let pbxproj = fixture.project.appendingPathComponent("App.xcodeproj/project.pbxproj")
    try "// Debug, Release".write(to: pbxproj, atomically: true, encoding: .utf8)
    let client = XcodeClient(runner: fixture.xcode)
    let store = ProjectStore(container: container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    // A list from before the project changed, such as on another branch, that still has Beta.
    DiscoveryCache(store: store).saveConfigurations(
        ["Debug", "Beta", "Release"], fingerprint: client.configurationFingerprint(container))
    try "// Debug, Release on another branch".write(to: pbxproj, atomically: true, encoding: .utf8)
    var preferences = Preferences()
    preferences.configurations[container.path + "\0App"] = "Beta"
    let model = WorkspaceModel(containers: [container], preferences: preferences, client: client)
    model.preferencesRoot = fixture.state
    model.manager = try BuildManager(store: store, client: client)
    model.reload(useCache: true)
    // The stale list isn't offered.
    #expect(model.configurations.isEmpty)
    model.discovery?.cancel()
    model.discovery = nil
    model.scheme = "App"
    model.destinations = [Destination(id: "MAC-1", name: "My Mac", platform: "macOS")]
    model.destinationID = "MAC-1"
    _ = WorkspaceView(model: model, live: false).handle(KeyPress(.character("b")))
    for request in model.queuedRequests.values { await request.value }
    #expect(model.status == "App.xcodeproj no longer has a Beta configuration. Choose one in Build.")
    #expect(model.records.isEmpty)
    #expect(await !fixture.xcode.calls.contains { $0.last == "build" })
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
