import Foundation
import Synchronization
import Testing

@testable import LazyXcodeCore

/// Records `git check-ignore` calls and answers that it ignores the paths named in `ignored`.
private final class IgnoreRunner: CommandRunning {
    let ignored: Set<String>
    let calls = Mutex<[[String]]>([])
    init(ignoring ignored: Set<String> = []) { self.ignored = ignored }
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        calls.withLock { $0.append([executable] + arguments) }
        let paths = arguments.dropFirst(4).filter(ignored.contains)
        guard !paths.isEmpty else { throw AppError("git exited 1") }
        return Data(paths.map { $0 + "\0" }.joined().utf8)
    }
}

/// A temporary project directory, resolved the way FSEvents reports paths.
private struct WatchFixture {
    let root: URL
    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: ProjectWatcher.resolved(directory.path))
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func path(_ relative: String) -> String { root.appendingPathComponent(relative).path }
}

@Test func watcherIgnoresBuildOutputVersionControlAndGitIgnoredFiles() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let runner = IgnoreRunner(ignoring: ["Pods/Lib.swift"])
    let state = fixture.root.appendingPathComponent("state")
    let watcher = ProjectWatcher(root: fixture.root, runner: runner, excluding: [state])
    let relevant = await watcher.relevant([
        fixture.path("Sources/App.swift"),
        fixture.path(".git/index"),
        fixture.path(".build/debug/App.o"),
        fixture.path("Build/DerivedData/App/Info.plist"),
        fixture.path("App.xcodeproj/xcuserdata/me.xcuserdatad/UserInterfaceState.xcuserstate"),
        fixture.path("Sources/.DS_Store"),
        fixture.path("App.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"),
        fixture.path("App.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/.Package.resolved-1F2E"),
        fixture.path("SourcePackages/checkouts/Lib/Sources/Lib.swift"),
        fixture.path("state/preferences.json"),
        fixture.path("Pods/Lib.swift"),
        fixture.path("Sources/App.swift"),
        "/elsewhere/Other.swift",
        fixture.root.path,
    ])
    #expect(relevant == ["Sources/App.swift"])
    // One batch for git, from the project directory.
    let calls = runner.calls.withLock { $0 }
    #expect(calls.count == 1)
    #expect(calls.first?.first == "/bin/sh")
    #expect(calls.first?.contains { $0.contains("git check-ignore --stdin -z") } == true)
    #expect(calls.first?.suffix(3) == [fixture.root.path, "Sources/App.swift", "Pods/Lib.swift"])
    // Nothing is asked when every path is ignored by name.
    #expect(await watcher.relevant([fixture.path(".git/HEAD")]).isEmpty)
    #expect(runner.calls.withLock { $0.count } == 1)
}

@Test func watcherAsksGitWhichFilesItIgnores() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let watcher = ProjectWatcher(root: fixture.root, runner: CommandRunner(), excluding: [])
    // Outside a repository, git ignores nothing.
    #expect(await watcher.relevant([fixture.path("notes.log")]) == ["notes.log"])
    _ = try await CommandRunner().run("/usr/bin/git", ["-C", fixture.root.path, "init", "-q"])
    try "*.log\nPods/\n".write(
        to: fixture.root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
    let relevant = await watcher.relevant([
        fixture.path("Sources/App.swift"), fixture.path("notes.log"), fixture.path("Pods/Lib/Lib.swift"),
        fixture.path("Sources/Name with spaces.swift"), fixture.path(".gitignore"),
    ])
    #expect(relevant == ["Sources/App.swift", "Sources/Name with spaces.swift", ".gitignore"])
}

@Test func watcherReportsABurstOfChangesOnceAfterTheDebounce() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let (events, input) = AsyncStream.makeStream(of: [String].self)
    let watcher = ProjectWatcher(
        root: fixture.root, runner: IgnoreRunner(), excluding: [], debounce: .seconds(1),
        events: { _ in events })
    var changes = watcher.changes().makeAsyncIterator()
    let started = ContinuousClock.now
    input.yield([fixture.path("A.swift")])
    try await Task.sleep(for: .milliseconds(100))
    input.yield([fixture.path(".git/index")])
    input.yield([fixture.path("B.swift"), fixture.path("A.swift")])
    let first = await changes.next()
    #expect(first == ["A.swift", "B.swift"])
    // The second change restarted the wait.
    #expect(ContinuousClock.now - started >= .milliseconds(1100))
    input.yield([fixture.path("C.swift")])
    #expect(await changes.next() == ["C.swift"])
    input.finish()
    #expect(await changes.next() == nil)
}

@Test func fileEventsReportSavedFiles() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let file = fixture.root.appendingPathComponent("App.swift")
    let events = FileEvents.stream(fixture.root)
    let saving = Task {
        // FSEvents may miss a change made while the stream starts, so save until one arrives.
        while !Task.isCancelled {
            try? Data("let x = 1\n".utf8).write(to: file, options: .atomic)
            try? await Task.sleep(for: .milliseconds(200))
        }
    }
    defer { saving.cancel() }
    let found = Task {
        for await batch in events where batch.contains(file.path) { return true }
        return false
    }
    let timeout = Task {
        try await Task.sleep(for: .seconds(20))
        found.cancel()
    }
    defer { timeout.cancel() }
    #expect(await found.value)
}
