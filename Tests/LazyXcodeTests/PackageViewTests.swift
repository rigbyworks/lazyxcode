import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode

private struct PackageRunner: CommandRunning {
    let file: URL
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        #expect(executable == "xcodebuild")
        #expect(arguments.contains("-resolvePackageDependencies"))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try Self.pins("1.2.0").write(to: file)
        return Data("Resolve Package Graph\n".utf8)
    }
    static func pins(_ version: String) -> Data {
        Data(
            """
            {"version":3,"pins":[{"identity":"kit","location":"https://example.org/kit.git",
            "state":{"version":"\(version)","revision":"abc"}}]}
            """.utf8)
    }
}

@Test @MainActor func packagesShowPinsAndConfirmUpdatesWithoutBuildChoices() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = root.appendingPathComponent("App.xcworkspace")
    let file = workspace.appendingPathComponent("xcshareddata/swiftpm/Package.resolved")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try PackageRunner.pins("1.0.0").write(to: file)
    let container = try #require(try Container.discover(in: root).first)
    let store = ProjectStore(container: container, stateRoot: root, cacheRoot: root)
    let client = XcodeClient(runner: PackageRunner(file: file))
    let model = WorkspaceModel(containers: [container], client: client)
    let manager = try BuildManager(store: store, client: client)
    model.manager = manager
    model.managers[container.path] = manager
    model.sanitizers = Sanitizers(mode: .address)
    let view = WorkspaceView(model: model, live: false)
    _ = view.handle(KeyPress(.character("p")))
    let screen = RenderOnce.render(
        view.frame(width: 110, height: 28), width: 110,
        environment: ["NO_COLOR": "1"], isStdoutTTY: false)
    if let directory = ProcessInfo.processInfo.environment["LAZYXCODE_SNAPSHOT_DIR"] {
        let directory = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try screen.write(to: directory.appendingPathComponent("packages.txt"), atomically: true, encoding: .utf8)
    }
    try #require(screen.contains("Packages"))
    #expect(screen.contains("kit") && screen.contains("1.0.0"))
    #expect(screen.contains("https://example.org/kit.git"))
    _ = view.handle(KeyPress(.return))
    #expect(
        model.menu?.items.map(\.title) == [
            "Resolve packages", "Resolve strictly", "Update packages", "Reset package cache",
        ])
    _ = view.handle(KeyPress(.character("s")))
    _ = view.handle(KeyPress(.character("e")))
    _ = view.handle(KeyPress(.character("t")))
    _ = view.handle(KeyPress(.return))
    try #require(model.menu?.items.map(\.title) == ["Cancel", "Reset package cache"])
    _ = view.handle(KeyPress(.return))
    #expect(model.queuedRequests.isEmpty)
    _ = view.handle(KeyPress(.return))
    _ = view.handle(KeyPress(.character("u")))
    _ = view.handle(KeyPress(.character("p")))
    _ = view.handle(KeyPress(.return))
    try #require(model.menu?.items.first?.title == "Cancel")
    _ = view.handle(KeyPress(.return))
    #expect(model.records.isEmpty)
    #expect(try Data(contentsOf: file) == PackageRunner.pins("1.0.0"))
    _ = view.handle(KeyPress(.return))
    _ = view.handle(KeyPress(.arrowDown))
    _ = view.handle(KeyPress(.arrowDown))
    _ = view.handle(KeyPress(.return))
    _ = view.handle(KeyPress(.arrowDown))
    _ = view.handle(KeyPress(.return))
    for task in model.queuedRequests.values { await task.value }
    let id = try #require(model.selectedRecordID)
    await manager.wait(id)
    model.tick()
    #expect(model.selectedRecord?.phase == .succeeded)
    #expect(model.selectedRecord?.sanitizers == nil)
    #expect(model.sanitizers == Sanitizers(mode: .address))
    #expect(model.displayedText.contains("kit  1.0.0 → 1.2.0"))
    await model.shutdown()
}
