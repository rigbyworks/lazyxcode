import Foundation
import Testing

@testable import LazyXcodeCore

@Test func coordinatesParseDegreesInRangeAndKeepTheirSpelling() {
    #expect(Coordinate("37.3349,-122.0090")?.text == "37.3349,-122.0090")
    #expect(Coordinate(" 51.5 , -0.12 ")?.text == "51.5,-0.12")
    #expect(Coordinate("-90,180") != nil)
    for invalid in ["", "37.3", "91,0", "0,181", "a,b", "1,2,3", "nan,0", "1,"] {
        #expect(Coordinate(invalid) == nil, "\(invalid)")
    }
}

@Test func simulatorURLsNeedASchemeAndNoSpaces() {
    #expect(SimulatorURL.parse(" myapp://item/42 ") == "myapp://item/42")
    #expect(SimulatorURL.parse("https://example.com/a?b=c") == "https://example.com/a?b=c")
    for invalid in ["", "example.com", "myapp:", "my app://x", "myapp://a b", "myapp://a\u{7}"] {
        #expect(SimulatorURL.parse(invalid) == nil, "\(invalid)")
    }
}

@Test func recentValuesPutTheNewestFirstWithoutDuplicates() {
    #expect(RecentValues.adding("b", to: ["a", "b", "c"]) == ["b", "a", "c"])
    let many = (0..<20).map(String.init)
    #expect(RecentValues.adding("new", to: many).count == RecentValues.limit)
    #expect(RecentValues.adding("new", to: many).first == "new")
}

@Test func preferencesKeepRecentSimulatorInputsAndReadOlderFiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var preferences = Preferences()
    preferences.recentURLs["/App/App.xcodeproj"] = ["myapp://a"]
    preferences.recentLocations["/App/App.xcodeproj"] = ["1,2"]
    try preferences.save(root: root)
    let loaded = try Preferences.load(root: root)
    #expect(loaded.recentURLs == ["/App/App.xcodeproj": ["myapp://a"]])
    #expect(loaded.recentLocations == ["/App/App.xcodeproj": ["1,2"]])

    try Data(#"{"version":2,"schemes":{"/App":"App"}}"#.utf8).write(to: root.appendingPathComponent("preferences.json"))
    let older = try Preferences.load(root: root)
    #expect(older.schemes == ["/App": "App"])
    #expect(older.recentURLs.isEmpty && older.recentLocations.isEmpty)
}

@Test func pushPayloadsListProjectFilesWithoutBuildOutputOrLinksOutside() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("App")
    func write(_ path: String, in directory: URL) throws {
        let url = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: url)
    }
    for path in [
        "push.apns", "Payloads/Order.JSON", "Payloads/notes.txt", "Assets.xcassets/Contents.json", ".hidden/a.json",
        "DerivedData/b.json", "node_modules/c.json", "App.xcodeproj/d.json",
    ] {
        try write(path, in: project)
    }
    try write("outside.json", in: root)
    try write("Outside/e.json", in: root)
    let links = FileManager.default
    try links.createSymbolicLink(
        at: project.appendingPathComponent("link.json"), withDestinationURL: root.appendingPathComponent("outside.json")
    )
    try links.createSymbolicLink(
        at: project.appendingPathComponent("Linked"), withDestinationURL: root.appendingPathComponent("Outside"))
    try links.createSymbolicLink(
        at: project.appendingPathComponent("alias.apns"),
        withDestinationURL: project.appendingPathComponent("push.apns"))
    #expect(PushPayloads.find(in: project) == ["alias.apns", "Payloads/Order.JSON", "push.apns"])
    #expect(PushPayloads.find(in: project, limit: 1).count == 1)
}

@Test func simulatorActionsRunSimctlWithTheSimulatorAndApp() async throws {
    let runner = RecordingRunner()
    let client = XcodeClient(runner: runner)
    let simulator = Destination(id: "SIM", name: "Phone", platform: "iOS Simulator")
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".apns")
    try Data("{}".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    try await client.openURL("myapp://x", on: simulator)
    try await client.sendPush(file.path, bundleID: "com.example", to: simulator)
    try await client.setPrivacy(.revoke, PrivacyService.all[1], bundleID: "com.example", on: simulator)
    try await client.setLocation(Coordinate("1.5,2")!, on: simulator)
    try await client.setAppearance(.light, on: simulator)
    #expect(
        await runner.calls == [
            ["simctl", "openurl", "SIM", "myapp://x"], ["simctl", "push", "SIM", "com.example", file.path],
            ["simctl", "privacy", "SIM", "revoke", "location", "com.example"],
            ["simctl", "location", "SIM", "set", "1.5,2"], ["simctl", "ui", "SIM", "appearance", "light"],
        ])
    await #expect(throws: AppError.self) {
        try await client.sendPush("/missing.apns", bundleID: "com.example", to: simulator)
    }
}

private actor RecordingRunner: CommandRunning {
    var calls: [[String]] = []
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        calls.append(arguments)
        return Data()
    }
}
