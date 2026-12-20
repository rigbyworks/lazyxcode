import Foundation
import Testing

@testable import LazyXcodeCore

@Test func buildSettingsAskXcodeForTheConfigurationAndDestination() async throws {
    actor Runner: CommandRunning {
        var calls: [[String]] = []
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            calls.append([executable] + arguments)
            return Data(
                #"[{"action":"build","target":"App","buildSettings":{"CONFIGURATION":"Release","SDKROOT":"iphonesimulator","COUNT":3,"FLAG":true}},{"target":"Widget","buildSettings":{}}]"#
                    .utf8)
        }
    }
    let runner = Runner()
    let container = Container(kind: .workspace, name: "App.xcworkspace", path: "/App.xcworkspace")
    let targets = try await XcodeClient(runner: runner).buildSettings(
        container, scheme: "App", configuration: "Release", destination: "SIM-1", derivedData: "/dd")
    #expect(
        targets == [
            TargetBuildSettings(
                target: "App",
                settings: ["CONFIGURATION": "Release", "SDKROOT": "iphonesimulator", "COUNT": "3", "FLAG": "YES"]),
            TargetBuildSettings(target: "Widget", settings: [:]),
        ])
    #expect(targets[0].configuration == "Release")
    #expect(targets[1].configuration == nil)
    let call = try #require(await runner.calls.first)
    #expect(
        call == [
            "xcodebuild", "-workspace", "/App.xcworkspace", "-scheme", "App", "-configuration", "Release",
            "-destination", "id=SIM-1", "-derivedDataPath", "/dd", "-showBuildSettings", "-json",
            "-skipPackageUpdates", "-disableAutomaticPackageResolution",
        ])
    #expect(throws: AppError.self) { try XcodeClient.parseBuildSettings(Data("{}".utf8)) }
}

@Test func buildSettingsFilterAndCompareByNameOrValue() {
    let debug = [
        TargetBuildSettings(
            target: "App",
            settings: [
                "CONFIGURATION": "Debug", "SWIFT_OPTIMIZATION_LEVEL": "-Onone", "DEBUG_ONLY": "YES", "SAME": "1",
            ]),
        TargetBuildSettings(target: "DebugTool", settings: ["A": "1"]),
    ]
    let release = [
        TargetBuildSettings(
            target: "App", settings: ["CONFIGURATION": "Release", "SWIFT_OPTIMIZATION_LEVEL": "-O", "SAME": "1"])
    ]
    #expect(debug[0].filtered("optimization").settings == ["SWIFT_OPTIMIZATION_LEVEL": "-Onone"])
    #expect(debug[0].filtered("onone").settings.keys.sorted() == ["SWIFT_OPTIMIZATION_LEVEL"])
    #expect(debug[0].filtered("").settings.count == 4)
    #expect(TargetBuildSettings.line("SDKROOT", "macosx") == "SDKROOT = macosx")
    // Only targets both sides build are compared.
    #expect(
        BuildSettingDifference.compare(debug, release) == [
            BuildSettingDifference(target: "App", name: "CONFIGURATION", left: "Debug", right: "Release"),
            BuildSettingDifference(target: "App", name: "DEBUG_ONLY", left: "YES", right: nil),
            BuildSettingDifference(target: "App", name: "SWIFT_OPTIMIZATION_LEVEL", left: "-Onone", right: "-O"),
        ])
    #expect(BuildSettingDifference.matches("-o", name: "SWIFT_OPTIMIZATION_LEVEL", values: [nil, "-O"]))
    #expect(!BuildSettingDifference.matches("release", name: "DEBUG_ONLY", values: ["YES", nil]))
}

@Test func configurationsComeFromTheProjectsOfAWorkspace() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    func project(_ name: String, configurations: [String]) throws {
        var objects: [String: Any] = [:]
        let ids = configurations.indices.map { "CONFIG\($0)" }
        for (id, name) in zip(ids, configurations) {
            objects[id] = ["isa": "XCBuildConfiguration", "name": name, "buildSettings": [:] as [String: Any]]
        }
        // A target's list, which is not the project's.
        objects["TARGETCONFIG"] = ["isa": "XCBuildConfiguration", "name": "TargetOnly"]
        objects["TARGETLIST"] = ["isa": "XCConfigurationList", "buildConfigurations": ["TARGETCONFIG"]]
        objects["LIST"] = ["isa": "XCConfigurationList", "buildConfigurations": ids]
        objects["PROJECT"] = ["isa": "PBXProject", "buildConfigurationList": "LIST"]
        let bundle = root.appendingPathComponent(name + ".xcodeproj")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["objects": objects, "rootObject": "PROJECT"], format: .xml, options: 0
        ).write(to: bundle.appendingPathComponent("project.pbxproj"))
    }
    try project("App", configurations: ["Debug", "Release"])
    try project("Pods", configurations: ["Debug", "Staging", "Release"])
    let workspace = root.appendingPathComponent("App.xcworkspace")
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    try Data(
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <Workspace version="1.0">
           <FileRef location="group:App.xcodeproj"></FileRef>
           <FileRef location="group:Pods.xcodeproj"></FileRef>
        </Workspace>
        """.utf8
    ).write(to: workspace.appendingPathComponent("contents.xcworkspacedata"))
    let client = XcodeClient(runner: CommandRunner())
    #expect(
        client.configurations(Container(kind: .workspace, name: "App.xcworkspace", path: workspace.path)) == [
            "Debug", "Release", "Staging",
        ])
    #expect(
        client.configurations(
            Container(
                kind: .project, name: "App.xcodeproj", path: root.appendingPathComponent("App.xcodeproj").path))
            == ["Debug", "Release"])
    #expect(client.configurations(Container(kind: .project, name: "Gone", path: root.path + "/Gone.xcodeproj")) == [])
}
