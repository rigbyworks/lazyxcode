import Foundation
import Testing

@testable import LazyXcodeCore

@Test func discoveryCachePersistsAndSeparatesProjectsAndSchemes() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let app = Container(kind: .project, name: "App", path: "/App")
    let store = ProjectStore(container: app, stateRoot: root, cacheRoot: root)
    let cache = DiscoveryCache(store: store)
    #expect(cache.schemes() == nil)
    cache.saveSchemes(["App", "Tests"])
    cache.saveDestinations([Destination(id: "mac", name: "My Mac")], scheme: "App")
    let restored = DiscoveryCache(store: store)
    #expect(restored.schemes() == ["App", "Tests"])
    #expect(restored.destinations(scheme: "App")?.map(\.id) == ["mac"])
    #expect(restored.destinations(scheme: "Tests") == nil)
    let other = Container(kind: .workspace, name: "App", path: "/Other")
    #expect(DiscoveryCache(store: ProjectStore(container: other, cacheRoot: root)).schemes() == nil)
    cache.saveSchemes([])
    #expect(restored.schemes() == [])
    try store.clearDerivedData()
    #expect(restored.destinations(scheme: "App")?.count == 1)
}

@Test func discoveryCacheIgnoresExpiredOrCorruptEntries() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ProjectStore(container: Container(kind: .project, name: "App", path: "/App"), cacheRoot: root)
    let cache = DiscoveryCache(store: store)
    cache.saveSchemes(["App"])
    let url = store.cache.appendingPathComponent("discovery/schemes.json")
    try Data(#"{"savedAt":"2000-01-01T00:00:00Z","value":["Old"]}"#.utf8).write(to: url)
    #expect(cache.schemes() == nil)
    try Data("broken".utf8).write(to: url)
    #expect(cache.schemes() == nil)
    cache.saveSchemes(["Recovered"])
    #expect(cache.schemes() == ["Recovered"])
}

@Test func worktreesOfARepositoryShareDiscoveredChoices() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    func write(_ text: String, _ path: String) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    func cache(_ project: String) throws -> DiscoveryCache {
        let path = root.appendingPathComponent(project)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let container = Container(kind: .project, name: path.lastPathComponent, path: path.path)
        return DiscoveryCache(
            store: ProjectStore(
                container: container, stateRoot: root.appendingPathComponent("state"),
                cacheRoot: root.appendingPathComponent("cache")))
    }
    try write("ref: refs/heads/main", "main/.git/HEAD")
    try write("../..\n", "main/.git/worktrees/feature/commondir")
    try write("gitdir: \(root.path)/main/.git/worktrees/feature\n", "feature/.git")
    try write("ref: refs/heads/main", "other/.git/HEAD")

    let destinations = [Destination(id: "phone", name: "iPhone", platform: "iOS Simulator")]
    try cache("main/App.xcodeproj").saveSchemes(["App"])
    try cache("main/App.xcodeproj").saveDestinations(destinations, scheme: "App")
    let worktree = try cache("feature/App.xcodeproj")
    #expect(worktree.schemes() == ["App"])
    #expect(worktree.destinations(scheme: "App") == destinations)
    #expect(try cache("other/App.xcodeproj").schemes() == nil)
    #expect(try cache("feature/Sub/App.xcodeproj").schemes() == nil)

    // A checkout's own results come before another's.
    worktree.saveSchemes(["App", "New"])
    try cache("main/App.xcodeproj").saveSchemes(["App"])
    #expect(worktree.schemes() == ["App", "New"])
}
