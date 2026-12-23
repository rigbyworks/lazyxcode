import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode

@Test func unifiedLogOptionsParse() throws {
    #expect(
        try HistoryCommand.parse(.logs, ["-f", "--unified", "--level", "Error", "--subsystem=com.example.app"])
            == HistoryCommand.Options(follow: true, unified: true, level: .error, subsystem: "com.example.app"))
    #expect(try HistoryCommand.parse(.logs, ["-f", "--unified", "--category", "all"]).category == "")
    #expect(throws: HistoryCommand.UsageError("--unified needs --follow")) {
        try HistoryCommand.parse(.logs, ["--unified"])
    }
    #expect(throws: HistoryCommand.UsageError("--level needs --unified")) {
        try HistoryCommand.parse(.logs, ["--follow", "--level", "info"])
    }
    #expect(throws: HistoryCommand.UsageError("--level must be debug, info, default, error, or fault, not loud")) {
        try HistoryCommand.parse(.logs, ["-f", "--unified", "--level", "loud"])
    }
    #expect(throws: HistoryCommand.UsageError("unknown option --unified")) {
        try HistoryCommand.parse(.last, ["--unified"])
    }
    #expect(HistoryCommand.help(.logs).contains("--unified"))
    #expect(CLI.help.contains("--unified"))
}

/// Counts polls rather than wall time, like `pollUntil`, for a condition that may ask an actor.
@MainActor private func wait(until condition: @MainActor () async -> Bool) async throws {
    var remaining = 3000
    while await !condition() && remaining > 0 {
        remaining -= 1
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(await condition())
}

@Test @MainActor func logsFollowUnifiedStreamsTheRunningAppsMessagesUntilItExits() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    // The saved filter applies, and flags override it for one command.
    try UnifiedLogFilter(level: .fault, subsystem: "com.example.app").save(
        to: ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache))
    await fixture.xcode.keepAppRunning()
    let run = Task { await fixture.run(.run) }
    try await wait { await fixture.xcode.launched }
    let captured = Captured()
    let follow = Task {
        await fixture.history(.logs, ["--follow", "--unified", "--level", "info"], captured: captured)
    }
    try await wait { captured.standard.withLock { $0.contains("Request failed") } }
    await fixture.xcode.logs(
        #"{"eventType":"logEvent","messageType":"Fault","timestamp":"2026-12-19 02:01:18.000000-0600","subsystem":"com.example.app","category":"storage","eventMessage":"Disk full"}"#
            + "\n"
            + #"{"eventType":"logEvent","messageType":"Fault","timestamp":"2026-12-19 02:01:18.100000-0600","subsystem":"com.other","category":"storage","eventMessage":"Not ours"}"#
            + "\n")
    try await wait { captured.standard.withLock { $0.contains("Disk full") } }
    let streams = await fixture.xcode.calls.filter { $0.starts(with: ["xcrun", "simctl", "spawn"]) }
    #expect(
        streams == [
            [
                "xcrun", "simctl", "spawn", "SIM-1", "log", "stream", "--style", "ndjson", "--level", "debug",
                "--predicate", #"process == "App""#,
            ]
        ])
    run.cancel()
    #expect(await run.value.status == 0)
    let result = await follow.value
    #expect(result.status == 0)
    #expect(
        result.output == """
            02:01:17.001 error   [com.example.app:network] Request failed
            02:01:18.000 fault   [com.example.app:storage] Disk full

            """)
    #expect(result.errors.contains("Unified log of App on iPhone 16 (18.4) · info and above · com.example.app"))
    #expect(result.errors.contains("App exited."))
    // The log stream stops with the app.
    try await wait { await fixture.xcode.logStreamsRunning == 0 }
}

/// `lazyxcode run & lazyxcode logs --follow --unified`: the follow starts before the run is in the history.
@Test @MainActor func logsFollowUnifiedWaitsForARunThatStartsAfterIt() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    // An earlier run that has finished is never followed.
    #expect(await fixture.run(.run).status == 0)
    await fixture.xcode.keepAppRunning()
    await fixture.xcode.delayBuilds(.milliseconds(500))
    let captured = Captured()
    let follow = Task {
        await fixture.history(.logs, ["--follow", "--unified"], captured: captured, startTimeout: .seconds(30))
    }
    try await wait { captured.errors.withLock { $0.contains("Waiting for a run to start...") } }
    let run = Task { await fixture.run(.run) }
    try await wait { captured.errors.withLock { $0.contains("Waiting for the app to start (building)...") } }
    #expect(await fixture.xcode.logStreamsRunning == 0)
    try await wait { captured.standard.withLock { $0.contains("Request failed") } }
    run.cancel()
    #expect(await run.value.status == 0)
    let result = await follow.value
    #expect(result.status == 0)
    #expect(
        result.output == """
            02:01:16.630 debug   [com.example.app:network] Request started
            02:01:17.001 error   [com.example.app:network] Request failed

            """)
    #expect(result.errors.contains("Unified log of App on iPhone 16 (18.4)"))
    #expect(result.errors.contains("App exited."))
    #expect(!result.errors.contains("No app is running"))
    // Only the new run's app was streamed.
    #expect(await fixture.xcode.calls.filter { $0.starts(with: ["xcrun", "simctl", "spawn"]) }.count == 1)
    try await wait { await fixture.xcode.logStreamsRunning == 0 }
}

/// Two runs start close together and the newer is saved first, as `logsFollowNeverMovesBackToAnOlderNewRun` has
/// it for the app console.
@Test func logsFollowUnifiedNeverMovesBackToAnOlderNewRun() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let captured = Captured()
    let follow = Task {
        await fixture.history(.logs, ["--follow", "--unified"], captured: captured, startTimeout: .seconds(30))
    }
    try await Task.sleep(for: .milliseconds(100))
    let started = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    let product = Product(appPath: "/build/App.app", bundleID: "com.example.app")
    try fixture.saveRun(
        "NEWER", startedAt: started.addingTimeInterval(1), destination: "SIM-NEW", product: product,
        log: "\n[lazyxcode 2026-12-18T10:00:01Z] running\n")
    try fixture.saveRun(
        "OLDER", startedAt: started, destination: "SIM-OLD", product: product,
        log: "\n[lazyxcode 2026-12-18T10:00:00Z] running\n")
    try await wait { captured.standard.withLock { $0.contains("Request failed") } }
    // Following checks for a newer run once a second.
    try await Task.sleep(for: .milliseconds(1500))
    try fixture.saveRun(
        "NEWER", phase: .succeeded, startedAt: started.addingTimeInterval(1), destination: "SIM-NEW",
        product: product, log: "\n[lazyxcode 2026-12-18T10:00:09Z] succeeded\n")
    let result = await follow.value
    #expect(result.status == 0)
    #expect(result.errors.contains("App exited."))
    #expect(!result.errors.contains("A new run started"))
    let streamed = await fixture.xcode.calls.filter { $0.starts(with: ["xcrun", "simctl", "spawn"]) }.map { $0[3] }
    #expect(streamed == ["SIM-NEW"])
    try await wait { await fixture.xcode.logStreamsRunning == 0 }
}

/// A Mac app that lazyxcode opened on its own outlives its run, which has already finished.
@Test func logsFollowUnifiedFollowsAMacAppThatOutlivedItsRun() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let store = ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    var record = BuildRecord(
        container: try fixture.container, scheme: "App",
        destination: Destination(id: "MAC-1", name: "My Mac", platform: "macOS"), operation: .run,
        derivedData: store.derivedData(slot: 0).path, logPath: store.logURL(id: "MAC").path)
    record.id = "MAC"
    record.phase = .succeeded
    record.finishedAt = Date()
    record.product = Product(appPath: "/build/LazyXcodeFixtureApp.app", bundleID: "com.example.app")
    _ = try ActivityLog(url: store.logURL(id: "MAC"))
    try store.save([record])
    // Its process never appears, so it counts as open only for the launch grace period.
    let result = await fixture.history(.logs, ["--follow", "--unified"])
    #expect(result.status == 0)
    #expect(result.output.contains("Request failed"))
    #expect(result.errors.contains("Unified log of LazyXcodeFixtureApp on My Mac"))
    #expect(result.errors.contains("App exited."))
    #expect(!result.errors.contains("Waiting for a run to start..."))
    try await wait { await fixture.xcode.logStreamsRunning == 0 }
}

@Test func logsFollowUnifiedEndsWhenItsRunLeavesTheHistory() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.saveRun("BUILDING", phase: .building, log: "\n[lazyxcode 2026-12-18T10:00:00Z] building\n")
    let captured = Captured()
    let follow = Task {
        await fixture.history(.logs, ["--follow", "--unified"], captured: captured, startTimeout: .seconds(30))
    }
    try await wait { captured.errors.withLock { $0.contains("Waiting for the app to start (building)...") } }
    let removed = Date()
    try ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache).save([])
    let result = await follow.value
    // It doesn't wait out the start timeout.
    #expect(Date().timeIntervalSince(removed) < 10)
    #expect(result.status == 1)
    #expect(result.errors.contains("The run ended before the app started: building"))
}

@Test @MainActor func logsFollowUnifiedExplainsPhysicalDevicesAndNoRunningApp() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let none = await fixture.history(.logs, ["--follow", "--unified"])
    #expect(none.status == 1)
    #expect(none.errors.contains("No app is running for App.xcodeproj."))
    let store = ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    var record = BuildRecord(
        container: try fixture.container, scheme: "App",
        destination: Destination(id: "PHONE-1", name: "iPhone", os: "18.4", platform: "iOS", physical: true),
        operation: .run, derivedData: store.derivedData(slot: 0).path, logPath: store.logURL(id: "PHONE").path)
    record.id = "PHONE"
    record.phase = .running
    _ = try ActivityLog(url: store.logURL(id: "PHONE"))
    try store.save([record])
    let phone = await fixture.history(.logs, ["--follow", "--unified"])
    #expect(phone.status == 1)
    #expect(phone.errors.contains("Unified logs aren't available for physical devices."))
    #expect(
        await fixture.xcode.calls.allSatisfy { $0.first != "log" && !$0.starts(with: ["xcrun", "simctl", "spawn"]) })
}

/// A model whose project has a manager backed by `fixture`, as the TUI has after it opens a project.
@MainActor private func unifiedModel(_ fixture: CommandFixture) throws -> (WorkspaceModel, BuildManager) {
    let client = XcodeClient(runner: fixture.xcode)
    let container = try fixture.container
    let model = WorkspaceModel(containers: [container], client: client)
    let manager = try BuildManager(
        store: ProjectStore(container: container, stateRoot: fixture.state, cacheRoot: fixture.cache), client: client)
    model.manager = manager
    model.managers[container.path] = manager
    // As opening the project does.
    manager.beforeLaunch = { [weak model] run in await model?.prepareUnifiedLog(for: run) }
    model.scheme = "App"
    model.destinations = [Destination(id: "SIM-1", name: "iPhone 16", os: "18.4", platform: "iOS Simulator")]
    model.destinationID = "SIM-1"
    return (model, manager)
}

@Test @MainActor func unifiedLogViewStreamsOnlyWhileOpenAndTheAppRuns() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let (model, manager) = try unifiedModel(fixture)
    await fixture.xcode.keepAppRunning()
    let id = try await manager.start(
        container: model.container, scheme: "App", destination: model.destinations[0], operation: .run)
    model.selectedRecordID = id
    try await wait { await fixture.xcode.launched }
    // The view is closed, so nothing streams.
    model.tick()
    try await Task.sleep(for: .milliseconds(50))
    #expect(await fixture.xcode.logStreamsRunning == 0)

    model.toggleUnifiedLog()
    #expect(model.showingUnifiedLog && model.pane == 2)
    try await wait { await fixture.xcode.logStreamsRunning == 1 }
    try await wait {
        model.tick()
        return model.displayedText.contains("Request failed")
    }
    #expect(
        model.displayedText.hasPrefix(
            "UNIFIED LOG · App · all levels · all subsystems · all categories\n\n"
                + "02:01:16.630 debug   [com.example.app:network] Request started\n"
                + "02:01:17.001 error   [com.example.app:network] Request failed"))
    let rendered = RenderOnce.render(
        WorkspaceView(model: model, live: false).frame(width: 110, height: 28), width: 110,
        environment: ["NO_COLOR": "1"], isStdoutTTY: false)
    #expect(rendered.contains("[3] Output ? Unified log"))
    #expect(rendered.contains("[f] Filters"))
    #expect(unifiedLogStyle("02:01:17.001 error   [com.example.app:network] Request failed") == .warning)
    #expect(unifiedLogStyle("02:01:17.001 fault   [com.example.app:network] Crash") == .danger)
    #expect(unifiedLogStyle("02:01:16.630 debug   [com.example.app:network] Request started") == .muted)

    // Filters apply to what has arrived and are saved for the project.
    #expect(WorkspaceView(model: model, live: false).handle(KeyPress(.character("f"))) == .handled)
    #expect(model.menu?.title == "Unified log filters")
    model.menu?.items[0].action()
    #expect(model.menu?.title == "Minimum level")
    model.menu?.items.first { $0.id == "error" }?.action()
    #expect(model.menu == nil)
    model.tick()
    #expect(!model.displayedText.contains("Request started"))
    #expect(model.displayedText.contains("Request failed"))
    #expect(UnifiedLogFilter.load(from: manager.store).level == .error)
    model.openUnifiedLogFilters()
    model.menu?.items[1].action()
    #expect(model.menu?.items.map(\.title) == ["All subsystems", "com.example.app"])
    model.menu?.items[1].action()
    #expect(model.unifiedFilter.subsystem == "com.example.app")
    model.openUnifiedLogFilters()
    model.menu?.items[2].action()
    #expect(model.menu?.items.map(\.title) == ["All categories", "network"])
    model.closeMenu()

    // Closing the view stops the stream, and opening it starts one again.
    model.toggleUnifiedLog()
    #expect(!model.showingUnifiedLog)
    try await wait { await fixture.xcode.logStreamsRunning == 0 }
    model.toggleUnifiedLog()
    try await wait { await fixture.xcode.logStreamsRunning == 1 }

    // The stream stops a second after the app exits.
    manager.cancel(id)
    await manager.wait(id)
    model.tick()
    #expect(await fixture.xcode.logStreamsRunning == 1)
    model.updateUnifiedLogs(now: Date().addingTimeInterval(2))
    try await wait { await fixture.xcode.logStreamsRunning == 0 }
    model.tick()
    #expect(model.displayedText.hasSuffix("App exited."))
    await model.shutdown()
}

@Test @MainActor func streamingEveryRunStartsWithoutTheViewAndShutdownStopsIt() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let (model, manager) = try unifiedModel(fixture)
    model.setUnifiedFilter(UnifiedLogFilter(streamEveryRun: true))
    #expect(UnifiedLogFilter.load(from: manager.store).streamEveryRun)
    await fixture.xcode.keepAppRunning()
    let id = try await manager.start(
        container: model.container, scheme: "App", destination: model.destinations[0], operation: .run)
    try await wait { await fixture.xcode.launched }
    // The stream starts before the app launches, without waiting for the view's tick, so it misses no startup
    // messages.
    #expect(await fixture.xcode.logStreamsRunning == 1)
    let calls = await fixture.xcode.calls
    let stream = try #require(calls.firstIndex { $0.starts(with: ["xcrun", "simctl", "spawn"]) })
    let launch = try #require(calls.firstIndex { $0.starts(with: ["xcrun", "simctl", "launch"]) })
    #expect(stream < launch)
    #expect(!model.showingUnifiedLog)
    // Messages logged while the view was closed are there when it opens.
    model.selectedRecordID = id
    try await wait { model.unifiedSessions[id]?.buffer.entries.count == 2 }
    model.toggleUnifiedLog()
    #expect(model.displayedText.contains("Request failed"))
    await model.shutdown()
    #expect(await fixture.xcode.logStreamsRunning == 0)
}

@Test @MainActor func unifiedLogViewExplainsDevicesAndRunsThatArentRunning() throws {
    let device = BuildRecord(
        container: Container(kind: .project, name: "A.xcodeproj", path: "/A.xcodeproj"), scheme: "A",
        destination: Destination(id: "PHONE-1", name: "iPhone", os: "18.4", platform: "iOS", physical: true),
        operation: .run, derivedData: "/d", logPath: "/l")
    let text = WorkspaceModel.unifiedLogText(record: device, session: nil, filter: UnifiedLogFilter(), streaming: false)
    #expect(text.contains("Unified logs aren't available for physical devices."))
    var finished = device
    finished.simulator = Destination(id: "SIM-1", name: "iPhone 16", platform: "iOS Simulator")
    finished.phase = .succeeded
    #expect(
        WorkspaceModel.unifiedLogText(record: finished, session: nil, filter: UnifiedLogFilter(), streaming: false)
            .contains("The app isn't running."))
    var build = finished
    build.operation = .build
    #expect(
        WorkspaceModel.unifiedLogText(record: build, session: nil, filter: UnifiedLogFilter(), streaming: false)
            .contains("Select a run in Activity"))
}

@Test(arguments: [false, true])
@MainActor func logsFollowUnifiedFailsWhenTheRunFailsOrItsProcessDies(orphaned: Bool) async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let store = ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    var record = BuildRecord(
        container: try fixture.container, scheme: "App",
        destination: Destination(id: "SIM-1", name: "iPhone 16", os: "18.4", platform: "iOS Simulator"),
        operation: .run, derivedData: store.derivedData(slot: 0).path, logPath: store.logURL(id: "RUN").path)
    record.id = "RUN"
    record.phase = .running
    record.product = Product(appPath: "/build/App.app", bundleID: "com.example.app")
    _ = try ActivityLog(url: store.logURL(id: "RUN"))
    try store.save([record])
    let captured = Captured()
    let follow = Task { await fixture.history(.logs, ["--follow", "--unified"], captured: captured) }
    try await wait { captured.standard.withLock { $0.contains("Request failed") } }
    if orphaned {
        record.processID = 0
    } else {
        record.phase = .runFailed
        record.error = "The app crashed"
        record.finishedAt = Date()
    }
    try store.save([record])
    let result = await follow.value
    #expect(result.status == 1)
    #expect(
        result.errors.contains(
            orphaned ? "exited before the run finished" : "The app's run failed: The app crashed"))
    #expect(!result.errors.contains("App exited."))
    try await wait { await fixture.xcode.logStreamsRunning == 0 }
}

@Test func continuationLinesOfAMultilineMessageKeepItsStyle() {
    let entry = UnifiedLogEntry(
        timestamp: "2026-12-19 02:01:17.500000-0600", level: .fault, subsystem: "a", category: "b",
        message: "Crash\nframe 1\nframe 2")
    let lines = OutputFormatter.wrappedLines("UNIFIED LOG · App\n\n" + entry.line + "\nnext", width: 30)
    let styles = lines.indices.map { unifiedLogStyle(at: $0, in: lines) }
    #expect(styles.first == .info)
    #expect(lines.filter { $0.source.contains("frame") }.count == 2)
    for (line, style) in zip(lines, styles) where line.source.contains("frame") || line.source.contains("Crash") {
        #expect(style == .danger)
    }
    #expect(styles.last == .foreground)
}

@Test @MainActor func unifiedLogFiltersAreUnavailableInCloudMode() {
    let model = WorkspaceModel(containers: [
        Container(kind: .project, name: "Example.xcodeproj", path: "/Example.xcodeproj")
    ])
    model.cloudMode = true
    model.actionMenu()
    model.menu?.items.first { $0.title == "Unified log filters" }?.action()
    #expect(model.menu == nil)
    #expect(!model.showingUnifiedLog)
    #expect(WorkspaceView(model: model, live: false).handle(KeyPress(.character("f"))) == .ignored)
}
