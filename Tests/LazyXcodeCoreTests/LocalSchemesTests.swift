import Foundation
import Testing

@testable import LazyXcodeCore

private func saveSchemes(_ names: [String], in bundle: URL) throws {
    let directory = bundle.appendingPathComponent("xcshareddata/xcschemes")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for name in names {
        try Data("<Scheme version=\"1.3\"/>".utf8).write(to: directory.appendingPathComponent(name + ".xcscheme"))
    }
}

@Test func localSchemesFollowWorkspaceReferencesAndGroupsWithoutScanningUnrelatedProjects() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = root.appendingPathComponent("App.xcworkspace")
    let nested = root.appendingPathComponent("Nested.xcworkspace")
    let external = root.appendingPathComponent("External/Library.xcodeproj")
    try saveSchemes(["Workspace"], in: workspace)
    try saveSchemes(["App", "Shared"], in: root.appendingPathComponent("Projects/App.xcodeproj"))
    try saveSchemes(["Shared", "Library"], in: external)
    try saveSchemes(["Unrelated"], in: root.appendingPathComponent("Unrelated.xcodeproj"))
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try Data(
        """
        <Workspace>
          <Group location="group:Projects">
            <FileRef location="group:App.xcodeproj"/>
          </Group>
          <FileRef location="absolute:\(external.path)"/>
          <FileRef location="container:Nested.xcworkspace"/>
          <FileRef location="group:Missing.xcodeproj"/>
        </Workspace>
        """.utf8
    ).write(to: workspace.appendingPathComponent("contents.xcworkspacedata"))
    // A nested workspace can refer back to its parent. Read each bundle only once.
    try Data("<Workspace><FileRef location=\"group:App.xcworkspace\"/></Workspace>".utf8).write(
        to: nested.appendingPathComponent("contents.xcworkspacedata"))
    let container = Container(kind: .workspace, name: "App", path: workspace.path)
    #expect(XcodeClient().localSchemes(container) == ["App", "Library", "Shared", "Workspace"])
}

@Test func localSchemesTolerateMissingAndMalformedMetadata() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = root.appendingPathComponent("App.xcworkspace")
    let container = Container(kind: .workspace, name: "App", path: workspace.path)
    #expect(XcodeClient().localSchemes(container).isEmpty)
    try saveSchemes(["App"], in: workspace)
    try Data("broken".utf8).write(to: workspace.appendingPathComponent("contents.xcworkspacedata"))
    #expect(XcodeClient().localSchemes(container) == ["App"])
}

@Test func launchSettingsReadOnlyRunRowsFromWorkspaceProject() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = root.appendingPathComponent("App.xcworkspace")
    try saveSchemes(["Other"], in: workspace)
    try Data(#"<Workspace><FileRef location="group:App.xcodeproj"/></Workspace>"#.utf8)
        .write(to: workspace.appendingPathComponent("contents.xcworkspacedata"))
    let project = root.appendingPathComponent("App.xcodeproj")
    try saveSchemes(["App"], in: project)
    let xml = """
        <Scheme>
          <TestAction><EnvironmentVariables><EnvironmentVariable key="TEST" value="yes" isEnabled="YES"/></EnvironmentVariables></TestAction>
          <LaunchAction>
            <CommandLineArguments>
              <CommandLineArgument argument="-name &quot;A &amp; B&quot;" isEnabled="YES"/>
              <CommandLineArgument argument="-disabled" isEnabled="NO"/>
            </CommandLineArguments>
            <EnvironmentVariables>
              <EnvironmentVariable key="FLAG" value="one=two" isEnabled="YES"/>
              <EnvironmentVariable key="OFF" value="" isEnabled="NO"/>
            </EnvironmentVariables>
          </LaunchAction>
        </Scheme>
        """
    try Data(xml.utf8).write(to: project.appendingPathComponent("xcshareddata/xcschemes/App.xcscheme"))
    let container = Container(kind: .workspace, name: "App", path: workspace.path)
    let settings = XcodeClient().launchSettings(container, scheme: "App")
    #expect(settings.rows.map(\.enabled) == [true, false, true, false])
    #expect(settings.options.arguments == ["-name", "A & B"])
    #expect(settings.options.environment == ["FLAG": "one=two"])
    #expect(XcodeClient().launchSettings(container, scheme: "Missing").rows.isEmpty)
}

@Test func launchOverridesFollowSchemeChangesAndProtectOtherWindows() throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let project = URL(fileURLWithPath: fixture.container.path)
    let directory = project.appendingPathComponent("xcuserdata/\(NSUserName()).xcuserdatad/xcschemes")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    func update(_ value: String, enabled: String = "NO") throws {
        let xml = """
            <Scheme><LaunchAction><EnvironmentVariables>
              <EnvironmentVariable key="MODE" value="\(value)" isEnabled="\(enabled)"/>
            </EnvironmentVariables></LaunchAction></Scheme>
            """
        try Data(xml.utf8).write(to: directory.appendingPathComponent("Private.xcscheme"))
    }
    try update("original")
    let client = XcodeClient()
    #expect(client.localSchemes(fixture.container).isEmpty)
    var settings = try fixture.store.launchSettings(for: "Private", client: client)
    var stale = settings
    try #require(settings.rows.count == 1)
    settings.rows[0].enabled.toggle()
    try fixture.store.saveLaunchSettings(&settings, for: "Private")
    #expect(throws: AppError.self) { try fixture.store.saveLaunchSettings(&stale, for: "Private") }
    // Another revision already enables MODE. Adding an argument there must preserve the toggle.
    try update("temporary", enabled: "YES")
    var other = try fixture.store.launchSettings(for: "Private", client: client)
    other.rows.append(.init(value: "-debug"))
    try fixture.store.saveLaunchSettings(&other, for: "Private")
    try update("new")
    let updated = try fixture.store.launchSettings(for: "Private", client: client)
    #expect(updated.options.environment == ["MODE": "new"])
}

@Test(arguments: [false, true])
func absentLaunchRowsSurviveUnrelatedSavesUntilReset(undoAddition: Bool) throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let project = URL(fileURLWithPath: fixture.container.path)
    try saveSchemes(["App"], in: project)
    let file = project.appendingPathComponent("xcshareddata/xcschemes/App.xcscheme")
    let scheme = Data(
        """
        <Scheme><LaunchAction><CommandLineArguments>
          <CommandLineArgument argument="-feature" isEnabled="YES"/>
          <CommandLineArgument argument="-removed" isEnabled="YES"/>
        </CommandLineArguments></LaunchAction></Scheme>
        """.utf8)
    func load() throws -> LaunchSettings {
        try fixture.store.launchSettings(for: "App", client: XcodeClient())
    }
    try scheme.write(to: file)
    var original = try load()
    try #require(original.rows.count == 2)
    original.rows[0].enabled = false
    original.rows.removeLast()
    try fixture.store.saveLaunchSettings(&original, for: "App")

    try Data("<Scheme/>".utf8).write(to: file)
    var other = try load()
    #expect(!other.hasOverrides)
    other.rows.append(.init(key: "MODE", value: "preview"))
    try fixture.store.saveLaunchSettings(&other, for: "App")
    if undoAddition {
        other.rows.removeLast()
        try fixture.store.saveLaunchSettings(&other, for: "App")
    }
    try scheme.write(to: file)
    let restored = try load()
    #expect(restored.rows.filter { $0.key == nil } == original.rows)
    #expect(restored.options.environment["MODE"] == (undoAddition ? nil : "preview"))

    try Data("<Scheme/>".utf8).write(to: file)
    var reset = try load()
    reset.reset()
    try fixture.store.saveLaunchSettings(&reset, for: "App")
    try scheme.write(to: file)
    #expect(try load().options.arguments == ["-feature", "-removed"])
    #expect(try !load().hasOverrides)
}
