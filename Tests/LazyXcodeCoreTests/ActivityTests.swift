import Foundation
import Testing

@testable import LazyXcodeCore

@Test func diagnosticsKeepFullLocationsForCommandLineOutput() throws {
    var output = BuildOutput()
    output.append(
        Data(
            """
            /src/App/App.swift:12:3: error: cannot find 'x' in scope
            error: cannot find 'x' in scope
            /src/AppTests/AppTests.swift:5: error: -[AppTests testA] : XCTAssertTrue failed
            ld: library 'Missing' not found
            warning: Traditional headermap style is no longer supported

            """.utf8))
    let diagnostics = output.diagnostics
    #expect(
        diagnostics.map(\.compilerStyle) == [
            "/src/App/App.swift:12:3: error: cannot find 'x' in scope",
            "/src/AppTests/AppTests.swift:5: error: -[AppTests testA] : XCTAssertTrue failed",
            "error: ld: library 'Missing' not found",
            "warning: Traditional headermap style is no longer supported",
        ])
    #expect(
        diagnostics[0]
            == Diagnostic(
                file: "/src/App/App.swift", line: 12, column: 3, severity: "error", message: "cannot find 'x' in scope")
    )
    // The Output pane keeps its short form.
    #expect(output.text().contains("error: App.swift:12:3 — cannot find 'x' in scope"))
    #expect(output.text().contains("error: Linker — library 'Missing' not found"))
    #expect(output.text().contains("DIAGNOSTICS (4)"))
    let json = String(decoding: try JSONEncoder().encode(diagnostics[2]), as: UTF8.self)
    #expect(!json.contains("Linker"))
}

@Test func locatedDiagnosticReplacesAnEarlierCopyWithoutALocation() {
    var output = BuildOutput()
    output.append(Data("error: type mismatch\n/src/A.swift:1:2: error: type mismatch\nerror: type mismatch\n".utf8))
    #expect(output.diagnostics.map(\.compilerStyle) == ["/src/A.swift:1:2: error: type mismatch"])
}

@Test func stepTimingsListOnePhasePerRowInBuildOrder() {
    var output = BuildOutput()
    output.append(
        Data(
            """
            [lazyxcode:step] done 1500 5 Link
            [lazyxcode:step] done 12500 4 Compile sources

            """.utf8))
    #expect(
        output.stepTimings() == [
            StepTiming(name: "Compile sources", seconds: 12.5), StepTiming(name: "Link", seconds: 1.5),
        ])
}

@Test func destinationsMatchByUDIDLabelOrNewestName() {
    let destinations = [
        Destination(id: "OLD", name: "iPhone 16", os: "17.5", platform: "iOS Simulator"),
        Destination(id: "NEW", name: "iPhone 16", os: "18.4", platform: "iOS Simulator"),
        Destination(id: "MAC", name: "My Mac", platform: "macOS"),
    ]
    #expect(ActivityResolver.match("old", in: destinations)?.id == "OLD")
    #expect(ActivityResolver.match("iPhone 16 (17.5)", in: destinations)?.id == "OLD")
    #expect(ActivityResolver.match("iphone 16", in: destinations)?.id == "NEW")
    #expect(ActivityResolver.match("my mac", in: destinations)?.id == "MAC")
    #expect(ActivityResolver.match("iPhone 15", in: destinations) == nil)
}

@Test func failedTestsCarryTheirFailureMessages() throws {
    let data = Data(
        #"{"testNodes":[{"nodeType":"Unit test bundle","name":"AppTests","children":[{"nodeType":"Test Case","nodeIdentifier":"Suite/testA()","nodeIdentifierURL":"test://a","result":"Failed","children":[{"nodeType":"Failure Message","name":"XCTAssertTrue failed","sourceLocation":{"filePath":"/src/AppTests.swift","lineNumber":7}}]},{"nodeType":"Test Case","nodeIdentifier":"Suite/testB()","nodeIdentifierURL":"test://b","result":"Skipped"}]}]}"#
            .utf8)
    let tests = try XcodeClient.parseTestResults(data)
    #expect(tests[0].failures.map(\.compilerStyle) == ["/src/AppTests.swift:7: error: XCTAssertTrue failed"])
    #expect(tests[1].failures.isEmpty)
}

@Test func reportExitCodesFollowTheOutcome() throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    var record = fixture.record()
    func report(_ phase: Phase, operation: LazyXcodeCore.Operation = .build, launched: Bool = false)
        -> ActivityReport
    {
        record.phase = phase
        record.operation = operation
        record.finishedAt = record.startedAt.addingTimeInterval(3)
        return ActivityReport(record: record, summary: BuildOutput(), appLaunched: launched)
    }
    #expect(report(.succeeded).exitCode == 0)
    #expect(report(.buildFailed).exitCode == 1)
    #expect(report(.testFailed, operation: .test).exitCode == 1)
    #expect(report(.runFailed, operation: .run).exitCode == 1)
    #expect(report(.cancelled).exitCode == 130)
    // Ctrl-C is how a run normally ends once the app is up.
    #expect(report(.cancelled, operation: .run, launched: true).exitCode == 0)
    #expect(report(.cancelled, operation: .run, launched: true).conciseText().contains("App stopped after 3"))
    #expect(report(.succeeded).appLaunched == nil)
    #expect(report(.succeeded).phase == nil)
}

@Test func reportsOfActivitiesInProgressHaveNoExitCode() throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    var record = fixture.record()
    for phase in [Phase.queued, .building, .testing, .booting, .installing, .launching, .running] {
        record.phase = phase
        let report = ActivityReport(record: record, summary: BuildOutput())
        #expect(report.status == .running)
        #expect(report.phase == phase)
        #expect(report.exitCode == nil)
        #expect(report.conciseText().contains("Build still in progress (\(phase.rawValue)) after"))
        // Scripts can tell "not finished" from a missing field.
        let json = try JSONValue.decode(Data(report.json.utf8))
        #expect(json.object["exitCode"] == .some(.null))
        #expect(json["status"] == "running")
        #expect(json["phase"].string == phase.rawValue)
        #expect(ActivityListing(record).status == .running && ActivityListing(record).phase == phase)
    }
    // Reports cross the control socket as JSON, with or without an exit code.
    record.phase = .building
    let running = ActivityReport(record: record, summary: BuildOutput())
    let decoded = try JSONDecoder.iso8601.decode(ActivityReport.self, from: Data(running.json.utf8))
    #expect(decoded.exitCode == nil && decoded.phase == .building)
    record.phase = .buildFailed
    let failed = ActivityReport(record: record, summary: BuildOutput())
    #expect(try JSONValue.decode(Data(failed.json.utf8)).object["phase"] == nil)
    #expect(try JSONDecoder.iso8601.decode(ActivityReport.self, from: Data(failed.json.utf8)).exitCode == 1)
}

extension JSONDecoder {
    fileprivate static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

@Test func reportErrorsDropXcodebuildOutputThatDiagnosticsExplain() {
    let failure = "xcodebuild exited 65:\n" + (1...40).map { "line \($0)" }.joined(separator: "\n")
    #expect(ActivityReport.shorten(failure, explained: true) == nil)
    #expect(ActivityReport.shorten("Expected one runnable app product, found 2", explained: true) != nil)
    let tail = ActivityReport.shorten(failure, explained: false)
    #expect(tail?.hasPrefix("xcodebuild exited 65:\n…\nline 21") == true)
    #expect(tail?.hasSuffix("line 40") == true)
}

@Test func historySavesKeepOtherProcessesActivities() throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let older = fixture.record(id: "tui")
    try fixture.store.save([older])
    // Another process saved its activity after this one loaded the history.
    var mine = fixture.record(id: "cli")
    mine.phase = .succeeded
    let saved = try fixture.store.save([mine], owned: ["cli"])
    #expect(Set(saved.map(\.id)) == ["tui", "cli"])
    // A process never rewrites activities it doesn't own, even from a stale copy.
    var stale = older
    stale.phase = .cancelled
    let again = try fixture.store.save([stale, mine], owned: ["cli"])
    #expect(again.first { $0.id == "tui" }?.phase == .queued)
}

@Test func loadingLeavesActivitiesOfRunningProcessesActive() throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    var live = fixture.record(id: "live")
    live.phase = .building
    live.processID = 1  // launchd started before any activity.
    var crashed = fixture.record(id: "crashed")
    crashed.phase = .building
    crashed.processID = Int32.max
    var reused = fixture.record(id: "reused")
    reused.phase = .building
    reused.processID = 1
    reused.startedAt = Date(timeIntervalSince1970: 0)  // Before launchd started, so the number was reused.
    try fixture.store.save([live, crashed, reused])
    let loaded = try fixture.store.load()
    #expect(loaded.first { $0.id == "live" }?.phase == .building)
    #expect(loaded.first { $0.id == "crashed" }?.phase == .cancelled)
    #expect(loaded.first { $0.id == "reused" }?.phase == .cancelled)
}

@Test @MainActor func managerStartsBesideAnotherProcessesActivity() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    var other = fixture.record(id: "other")
    other.phase = .building
    other.processID = 1
    try fixture.store.save([other])
    let manager = try BuildManager(store: fixture.store, client: XcodeClient(runner: BlockingRunner()))
    let id = try await manager.start(
        container: fixture.container, scheme: "App", destination: Destination(id: "phone", name: "Phone"),
        operation: .build)
    #expect(manager.records.map(\.id).contains("other"))
    // The other process holds no DerivedData lease here, so this activity uses the first slot.
    #expect(manager.records.first { $0.id == id }?.derivedDataKey == fixture.store.derivedData(slot: 0).path)
    await manager.shutdown()
    let saved = try fixture.store.save([], owned: [])
    #expect(saved.first { $0.id == "other" }?.phase == .building)
    #expect(saved.first { $0.id == id }?.phase == .cancelled)
}

@Test func linkerWarningsKeepTheirSeverity() {
    var output = BuildOutput()
    output.append(Data("ld: warning: object file was built for newer macOS version\nld: library 'X' not found\n".utf8))
    #expect(
        output.diagnostics.map(\.compilerStyle) == [
            "warning: ld: object file was built for newer macOS version", "error: ld: library 'X' not found",
        ])
    #expect(output.text().contains("warning: Linker — object file was built for newer macOS version"))
}

@Test func expectedFailuresAreNotFailures() {
    let test = TestCase(id: "a", identifier: "A/test()", name: "A/test()", result: "Expected Failure", duration: "")
    #expect(!test.failed)
    var failed = test
    failed.result = "Failed"
    #expect(failed.failed)
}

@Test func genericBuildErrorsKeepTheOutputThatExplainsThem() throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    var record = fixture.record()
    record.phase = .buildFailed
    record.error = "xcodebuild exited 65:\nmy-script.sh: config.json is missing\n** BUILD FAILED **"
    var summary = BuildOutput()
    summary.append(Data("Command PhaseScriptExecution failed with a nonzero exit code\n".utf8))
    let report = ActivityReport(record: record, summary: summary)
    #expect(report.error?.contains("config.json is missing") == true)
    summary.append(Data("/src/A.swift:1:2: error: broken\n".utf8))
    #expect(ActivityReport(record: record, summary: summary).error == nil)
}

@Test func savingEndsOtherActivitiesWhoseProcessExited() throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    var crashed = fixture.record(id: "crashed")
    crashed.phase = .testing
    crashed.processID = Int32.max
    var running = fixture.record(id: "running")
    running.phase = .building  // Started by this process, which is alive.
    try fixture.store.save([crashed, running])
    let saved = try fixture.store.save([], owned: [])
    #expect(saved.first { $0.id == "crashed" }?.phase == .cancelled)
    #expect(saved.first { $0.id == "running" }?.phase == .building)
}
