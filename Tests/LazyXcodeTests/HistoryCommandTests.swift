import Foundation
import LazyXcodeCore
import Synchronization
import Testing

@testable import LazyXcode

/// What a command printed so far, for checking on one that is still running.
final class Captured: Sendable {
    let standard = Mutex("")
    let errors = Mutex("")
}

extension CommandFixture {
    func history(
        _ name: HistoryCommand.Name, _ arguments: [String] = [], captured: Captured = Captured(),
        startTimeout: Duration = .milliseconds(300), replacementTimeout: Duration = .seconds(3)
    ) async -> (status: Int32, output: String, errors: String) {
        let status = await HistoryCommand.run(
            name, arguments, directory: project, client: XcodeClient(runner: xcode), stateRoot: state,
            cacheRoot: cache,
            output: ActivityCommand.Output(
                standard: { line in captured.standard.withLock { $0 += line + "\n" } },
                error: { line in captured.errors.withLock { $0 += line + "\n" } },
                console: { data, _ in captured.standard.withLock { $0 += String(decoding: data, as: UTF8.self) } }),
            pollInterval: .milliseconds(10), startTimeout: startTimeout, replacementTimeout: replacementTimeout)
        return (status, captured.standard.withLock { $0 }, captured.errors.withLock { $0 })
    }

    /// Saves a run of this test process, so it reads as in progress, with `log` as its activity log.
    @discardableResult
    func saveRun(
        _ id: String, phase: Phase = .running, startedAt: Date = Date(), destination: String = "SIM-1",
        product: Product? = nil, log: String
    ) throws -> BuildRecord {
        let store = ProjectStore(container: try container, stateRoot: state, cacheRoot: cache)
        var record = BuildRecord(
            container: try container, scheme: "App",
            destination: Destination(id: destination, name: "iPhone 16", os: "18.4", platform: "iOS Simulator"),
            operation: .run, derivedData: store.derivedData(slot: 0).path, logPath: store.logURL(id: id).path)
        record.id = id
        record.phase = phase
        record.startedAt = startedAt
        record.product = product
        try ActivityLog(url: store.logURL(id: id)).append(Data(log.utf8))
        try store.save([record] + store.records().filter { $0.id != id })
        return record
    }
}

/// Waits until `captured` has printed `text`, for up to 30 seconds.
func wait(for text: String, in captured: Captured) async throws {
    let deadline = Date().addingTimeInterval(30)
    while !captured.standard.withLock({ $0.contains(text) }) && Date() < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Test func historyOptionsParse() throws {
    #expect(
        try HistoryCommand.parse(.last, ["--kind", "Test", "--id=ABC", "--json"])
            == HistoryCommand.Options(kind: .test, id: "ABC", json: true))
    #expect(try HistoryCommand.parse(.activities, ["--limit", "5"]).limit == 5)
    #expect(try HistoryCommand.parse(.logs, ["-n", "3", "-f"]) == HistoryCommand.Options(lines: 3, follow: true))
    #expect(try HistoryCommand.parse(.logs, ["--lines=7", "--follow"]).lines == 7)
    #expect(try HistoryCommand.parse(.logs, ["--help"]).help)
    #expect(try HistoryCommand.parse(.last, ["--kind", "analyze"]).kind == .analyze)
    #expect(
        throws: HistoryCommand.UsageError(
            "--kind must be build, run, test, analyze, archive, or export, not discover_tests")
    ) {
        try HistoryCommand.parse(.last, ["--kind", "discover_tests"])
    }
    #expect(throws: HistoryCommand.UsageError("--limit needs a positive number, not 0")) {
        try HistoryCommand.parse(.activities, ["--limit", "0"])
    }
    #expect(throws: HistoryCommand.UsageError("--lines needs a value")) {
        try HistoryCommand.parse(.logs, ["--lines"])
    }
    #expect(throws: HistoryCommand.UsageError("unknown option --follow")) {
        try HistoryCommand.parse(.last, ["--follow"])
    }
    #expect(throws: HistoryCommand.UsageError("unknown option --json")) {
        try HistoryCommand.parse(.logs, ["--json"])
    }
}

@Test @MainActor func lastAndActivitiesReadTheHistory() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")

    let empty = await fixture.history(.last)
    #expect(empty.status == 1)
    #expect(empty.errors.contains("No activities yet for App.xcodeproj."))
    let emptyJSON = try JSONValue.decode(Data(await fixture.history(.last, ["--json"]).output.utf8))
    #expect(emptyJSON["status"].string == "not_found")
    #expect(emptyJSON["exitCode"].number == 1)
    #expect(await fixture.history(.activities).status == 1)

    await fixture.xcode.failBuild("/src/App.swift:3:5: error: cannot find 'x' in scope\n** BUILD FAILED **\n")
    #expect(await fixture.run(.build).status == 1)
    await fixture.xcode.failBuild("Testing failed:\n** TEST FAILED **\n")
    #expect(await fixture.run(.test).status == 1)
    let records = try fixture.history()
    let test = try #require(records.first)
    let build = try #require(records.last)

    let last = await fixture.history(.last)
    #expect(last.status == 0)
    #expect(last.output.hasPrefix("Test · App · iPhone 16 (18.4) · started "))
    #expect(last.output.contains("ID \(test.id)"))
    #expect(
        last.output.contains(
            "Failed tests (1):\n✗ AppTests/Suite/testA()\n    /src/AppTests.swift:7: error: XCTAssertTrue failed"))
    #expect(last.output.contains("Tests failed in "))
    #expect(last.output.contains("Result: \(test.resultBundlePath!)"))
    #expect(!last.output.contains("✓ "))

    let json = try JSONValue.decode(Data(await fixture.history(.last, ["--json"]).output.utf8))
    #expect(json["id"].string == test.id)
    #expect(json["operation"].string == "test")
    #expect(json["status"].string == "test_failed")
    #expect(json["tests"]["failed"].number == 1)
    #expect(json["failedTests"].array.first?["identifier"].string == "AppTests/Suite/testA()")
    #expect(json["logPath"].string == test.logPath)
    #expect(json["resultBundlePath"].string == test.resultBundlePath)

    let lastBuild = await fixture.history(.last, ["--kind", "build"])
    #expect(lastBuild.output.contains("ID \(build.id)"))
    #expect(lastBuild.output.contains("/src/App.swift:3:5: error: cannot find 'x' in scope"))
    #expect(lastBuild.output.contains("Build failed in "))
    let byID = await fixture.history(.last, ["--id", String(build.id.prefix(8)).lowercased()])
    #expect(byID.output.contains("ID \(build.id)"))
    let missing = await fixture.history(.last, ["--id", "nope"])
    #expect(missing.status == 1)
    #expect(missing.errors.contains("No activity with ID nope for App.xcodeproj."))
    let noRun = await fixture.history(.last, ["--kind", "run"])
    #expect(noRun.status == 1)
    #expect(noRun.errors.contains("No run activity yet for App.xcodeproj."))

    let activities = await fixture.history(.activities)
    #expect(activities.status == 0)
    let rows = activities.output.split(separator: "\n")
    #expect(rows[0].hasPrefix("ID        KIND   STATUS"))
    #expect(rows[1].hasPrefix(String(test.id.prefix(8)) + "  test   test_failed"))
    #expect(rows[2].hasPrefix(String(build.id.prefix(8)) + "  build  build_failed"))
    let limited = try JSONValue.decode(
        Data(await fixture.history(.activities, ["--json", "--limit", "1"]).output.utf8))
    #expect(limited["project"].string == (try fixture.container.path))
    #expect(limited["activities"].array.map { $0["id"].string } == [test.id])
    #expect(limited["activities"].array.first?["destination"]["name"].string == "iPhone 16")
}

@Test @MainActor func logsPrintTheLatestAppConsole() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let none = await fixture.history(.logs)
    #expect(none.status == 1)
    #expect(none.errors.contains("No app has run for App.xcodeproj yet."))
    #expect(await fixture.run(.run).status == 0)
    let logs = await fixture.history(.logs)
    #expect(logs.status == 0)
    #expect(logs.output == "hello from the app\n")
    // Nothing is running now.
    let follow = await fixture.history(.logs, ["--follow"])
    #expect(follow.status == 1)
    #expect(follow.errors.contains("No app is running for App.xcodeproj."))
    // A later run whose build failed falls back to the earlier output and says so.
    await fixture.xcode.failBuild("** BUILD FAILED **\n")
    #expect(await fixture.run(.run).status == 1)
    let earlier = await fixture.history(.logs, ["--lines", "1"])
    #expect(earlier.output == "hello from the app\n")
    #expect(earlier.errors.contains("didn't start the app"))
}

@Test @MainActor func logsFollowStreamsTheRunningAppUntilItExits() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.keepAppRunning()
    let run = Task { await fixture.run(.run) }
    let deadline = Date().addingTimeInterval(60)
    while await !fixture.xcode.launched && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(await fixture.xcode.launched)
    let captured = Captured()
    let follow = Task { await fixture.history(.logs, ["--follow"], captured: captured) }
    func wait(for text: String) async throws {
        while !captured.standard.withLock({ $0.contains(text) }) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    try await wait(for: "hello from the app\n")
    await fixture.xcode.appPrints("second line\n")
    try await wait(for: "second line\n")
    run.cancel()
    #expect(await run.value.status == 0)
    let result = await follow.value
    #expect(result.status == 0)
    #expect(result.output == "hello from the app\nsecond line\n")
    #expect(result.errors.contains("App exited."))
}

@Test func appConsoleReadsOnlyTheConsoleFromARunLog() {
    let log = """
        SwiftCompile normal arm64 /src/App.swift
        [lazyxcode:step] done 12 3 Compile sources

        [lazyxcode 2026-12-18T10:00:00Z] running
        first\r
        [lazyxcode] not a phase line

        partial
        [lazyxcode 2026-12-18T10:00:05Z] cancelled: Cancelled
        [lazyxcode:step] done 1 9 Run
        after

        """
    // Any chunking gives the same lines.
    for size in [1, 7, 4096] {
        var reader = AppConsole()
        var lines: [Data] = []
        let data = Data(log.utf8)
        var index = data.startIndex
        while index < data.endIndex {
            let end = min(index + size, data.endIndex)
            lines += reader.feed(data[index..<end])
            index = end
        }
        lines += reader.finish()
        #expect(reader.started && reader.ended)
        #expect(reader.endPhase == .cancelled && reader.endError == "Cancelled")
        #expect(
            lines.map { String(decoding: $0, as: UTF8.self) } == [
                "first\n", "[lazyxcode] not a phase line\n", "\n", "partial\n",
            ])
    }
    // The blank line the last phase line starts with isn't console output, and an unfinished line is.
    var reader = AppConsole()
    let lines =
        reader.feed(Data("[lazyxcode 2026-12-18T10:00:00Z] running\nhello\n\n[lazyxcode x] succeeded\n".utf8))
    #expect(lines == [Data("hello\n".utf8)])
    var open = AppConsole()
    _ = open.feed(Data("[lazyxcode] App console\nno newline".utf8))
    #expect(open.finish() == [Data("no newline\n".utf8)])
    #expect(!open.ended)
}

@Test func aRunWhoseProcessDiedReadsAsCancelledWithAStableDuration() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let store = ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    var record = BuildRecord(
        container: try fixture.container, scheme: "App",
        destination: Destination(id: "SIM-1", name: "iPhone 16", os: "18.4", platform: "iOS Simulator"),
        operation: .run, derivedData: store.derivedData(slot: 0).path, logPath: store.logURL(id: "ORPHAN").path)
    record.id = "ORPHAN"
    record.phase = .running
    record.processID = 0
    // The history saves whole seconds.
    record.startedAt = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 60).rounded(.down))
    let log = try ActivityLog(url: store.logURL(id: "ORPHAN"))
    log.append(Data("\n[lazyxcode 2026-12-18T10:00:00Z] running\nhello\n".utf8))
    try store.save([record])
    try FileManager.default.setAttributes(
        [.modificationDate: record.startedAt.addingTimeInterval(5)], ofItemAtPath: record.logPath)

    let first = await fixture.history(.last)
    #expect(first.output.contains("Run cancelled after 5.0s\nlazyxcode exited before the activity completed"))
    try await Task.sleep(for: .milliseconds(1100))
    #expect(await fixture.history(.last).output == first.output)
    let json = try JSONValue.decode(Data(await fixture.history(.last, ["--json"]).output.utf8))
    #expect(json["appLaunched"] == .bool(false))
    #expect(json["exitCode"].number == 130)
    // Reading never writes the history.
    #expect(try store.records().first?.phase == .cancelled)
    #expect(
        try Store.read(ProjectStoreHistory.self, from: store.state.appendingPathComponent("builds.json")).builds.first?
            .phase == .running)
}

@Test func followingARunWhoseProcessDiesFails() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let store = ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    var record = BuildRecord(
        container: try fixture.container, scheme: "App",
        destination: Destination(id: "SIM-1", name: "iPhone 16", os: "18.4", platform: "iOS Simulator"),
        operation: .run, derivedData: store.derivedData(slot: 0).path, logPath: store.logURL(id: "DIES").path)
    record.id = "DIES"
    record.phase = .running
    let log = try ActivityLog(url: store.logURL(id: "DIES"))
    log.append(Data("\n[lazyxcode 2026-12-18T10:00:00Z] running\nhello\n".utf8))
    // This test process owns the run, so it reads as running until the process ID changes.
    try store.save([record])
    let captured = Captured()
    let follow = Task { await fixture.history(.logs, ["--follow"], captured: captured) }
    let deadline = Date().addingTimeInterval(30)
    while !captured.standard.withLock({ $0.contains("hello") }) && Date() < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    record.processID = 0
    try store.save([record])
    let result = await follow.value
    #expect(result.status == 1)
    #expect(result.output == "hello\n")
    #expect(result.errors.contains("exited before the run finished"))
}

private struct ProjectStoreHistory: Decodable {
    var builds: [BuildRecord]
}

@Test @MainActor func lastReportsAnActivityInProgressAsRunningWithNoExitCode() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.blockBuilds()
    let build = Task { await fixture.run(.build) }
    let deadline = Date().addingTimeInterval(30)
    while (try? fixture.history().first?.phase) != .building && Date() < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    let output = await fixture.history(.last, ["--json"]).output
    let json = try JSONValue.decode(Data(output.utf8))
    #expect(json["status"] == "running")
    #expect(json["phase"] == "building")
    #expect(json.object["exitCode"] == .some(.null))
    #expect(await fixture.history(.last).output.contains("Build still in progress (building) after"))
    // The MCP tool returns the same document.
    let tool = try await fixture.call("last")
    #expect(!tool.isError)
    #expect(tool.structured?["status"] == "running")
    #expect(tool.structured?.object["exitCode"] == .some(.null))
    let listing = try JSONValue.decode(Data(await fixture.history(.activities, ["--json"]).output.utf8))
    #expect(listing["activities"].array.first?["status"] == "running")
    #expect(listing["activities"].array.first?["phase"] == "building")
    #expect(await fixture.history(.activities).output.split(separator: "\n")[1].contains("  build  building  "))
    build.cancel()
    #expect(await build.value.status == 130)
    // A finished activity keeps its exit code.
    let finished = try JSONValue.decode(Data(await fixture.history(.last, ["--json"]).output.utf8))
    #expect(finished["status"] == "cancelled")
    #expect(finished["exitCode"].number == 130)
    #expect(finished.object["phase"] == nil)
}

@Test @MainActor func logsFollowWaitsForARunThatStartsAfterIt() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    // An earlier run that has finished is never followed.
    #expect(await fixture.run(.run).status == 0)
    await fixture.xcode.keepAppRunning()
    let captured = Captured()
    let follow = Task { await fixture.history(.logs, ["--follow"], captured: captured, startTimeout: .seconds(30)) }
    try await pollUntil { !captured.errors.withLock { $0 }.isEmpty }
    try await Task.sleep(for: .milliseconds(300))
    #expect(captured.errors.withLock { $0 } == "Waiting for a run to start...\n")
    #expect(captured.standard.withLock { $0 }.isEmpty)
    let run = Task { await fixture.run(.run) }
    try await wait(for: "hello from the app\n", in: captured)
    await fixture.xcode.appPrints("second line\n")
    try await wait(for: "second line\n", in: captured)
    run.cancel()
    #expect(await run.value.status == 0)
    let result = await follow.value
    #expect(result.status == 0)
    #expect(result.output == "hello from the app\nsecond line\n")
    #expect(result.errors.contains("App exited."))
}

@Test func logsFollowSkipsARunThatHasFinishedBeforeTheHistorySaysSo() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    // The run wrote its last phase line, but hasn't saved the history yet.
    try fixture.saveRun(
        "ENDED", startedAt: Date().addingTimeInterval(-60),
        log: "\n[lazyxcode 2026-12-18T10:00:00Z] running\nold output\n\n[lazyxcode 2026-12-18T10:00:05Z] succeeded\n")
    let result = await fixture.history(.logs, ["--follow"])
    #expect(result.status == 1)
    #expect(result.output.isEmpty)
    #expect(result.errors.contains("No app is running for App.xcodeproj."))
    // A run whose build failed ended too, though its app never started.
    let history = ActivityHistory(
        store: ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache))
    let failed = try fixture.saveRun(
        "FAILED", startedAt: Date().addingTimeInterval(-60),
        log: "\n[lazyxcode 2026-12-18T10:00:00Z] building\nerror\n\n[lazyxcode 2026-12-18T10:00:05Z] build_failed: "
            + "xcodebuild exited 65:\nerror\n[lazyxcode:step] done 1 2 Compile\n")
    #expect(try history.hasEnded(failed))
    let building = try fixture.saveRun("BUILDING", log: "\n[lazyxcode 2026-12-18T10:00:00Z] building\nCompile\n")
    #expect(try !history.hasEnded(building))
}

@Test @MainActor func logsFollowMovesToTheRunThatReplacedTheOneItFollowed() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.keepAppRunning()
    let first = Task { await fixture.run(.run) }
    let deadline = Date().addingTimeInterval(30)
    while await !fixture.xcode.launched && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    let captured = Captured()
    // The second run may start late on a busy machine, so follow waits longer for it than by default. It waits as long
    // again after the second run ends, so this can't be much longer.
    let follow = Task {
        await fixture.history(
            .logs, ["--follow"], captured: captured, startTimeout: .seconds(30), replacementTimeout: .seconds(10))
    }
    try await wait(for: "hello from the app\n", in: captured)
    // Starting a run on the same scheme and destination cancels the one in progress.
    first.cancel()
    #expect(await first.value.status == 0)
    try await Task.sleep(for: .milliseconds(200))
    let second = Task { await fixture.run(.run) }
    try await wait(for: "hello from the app\nhello from the app\n", in: captured)
    #expect(captured.errors.withLock { $0 }.contains("A new run started"))
    second.cancel()
    #expect(await second.value.status == 0)
    let result = await follow.value
    #expect(result.status == 0)
    #expect(result.output == "hello from the app\nhello from the app\n")
    #expect(result.errors.contains("App exited."))
}

@Test @MainActor func logsFollowEndsSoonAfterTheAppIsStoppedWithoutANewRun() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.keepAppRunning()
    let run = Task { await fixture.run(.run) }
    let deadline = Date().addingTimeInterval(30)
    while await !fixture.xcode.launched && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    let captured = Captured()
    let follow = Task { await fixture.history(.logs, ["--follow"], captured: captured, startTimeout: .seconds(60)) }
    try await wait(for: "hello from the app\n", in: captured)
    let stopped = Date()
    run.cancel()
    #expect(await run.value.status == 0)
    let result = await follow.value
    // It waits a few seconds for a run that replaces this one, not the whole start timeout.
    #expect(Date().timeIntervalSince(stopped) < 10)
    #expect(result.status == 0)
    #expect(result.output == "hello from the app\n")
    #expect(result.errors.contains("App exited."))
    #expect(!result.errors.contains("A new run started"))
}

@Test @MainActor func logsFollowMovesToARunThatStartsSoonAfterIt() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    // Another app is running, such as one on another destination.
    try fixture.saveRun("OTHER", log: "\n[lazyxcode 2026-12-18T10:00:00Z] running\nother app\n")
    await fixture.xcode.keepAppRunning()
    let captured = Captured()
    let follow = Task { await fixture.history(.logs, ["--follow"], captured: captured, startTimeout: .seconds(30)) }
    try await wait(for: "other app\n", in: captured)
    // `lazyxcode run &` saves its run after the follow has started.
    let run = Task { await fixture.run(.run) }
    try await wait(for: "hello from the app\n", in: captured)
    #expect(captured.errors.withLock { $0 }.contains("A new run started"))
    run.cancel()
    #expect(await run.value.status == 0)
    let result = await follow.value
    #expect(result.status == 0)
    #expect(result.output == "other app\nhello from the app\n")
    #expect(result.errors.contains("App exited."))
}

@Test func logsFollowNeverMovesBackToAnOlderNewRun() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let captured = Captured()
    let follow = Task { await fixture.history(.logs, ["--follow"], captured: captured, startTimeout: .seconds(30)) }
    try await Task.sleep(for: .milliseconds(100))
    // Two runs start close together, and the older is saved last. Whether a poll falls between the saves or not,
    // following stays on the newer.
    let started = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    try fixture.saveRun(
        "NEWER", startedAt: started.addingTimeInterval(1), log: "\n[lazyxcode 2026-12-18T10:00:01Z] running\nnewer\n")
    try fixture.saveRun("OLDER", startedAt: started, log: "\n[lazyxcode 2026-12-18T10:00:00Z] running\nolder\n")
    try await wait(for: "newer\n", in: captured)
    // Following checks for a newer run once a second.
    try await Task.sleep(for: .milliseconds(1500))
    try fixture.saveRun(
        "NEWER", phase: .succeeded, startedAt: started.addingTimeInterval(1),
        log: "\n[lazyxcode 2026-12-18T10:00:09Z] succeeded\n")
    let result = await follow.value
    #expect(result.status == 0)
    #expect(result.output == "newer\n")
    #expect(!result.errors.contains("A new run started"))
}
