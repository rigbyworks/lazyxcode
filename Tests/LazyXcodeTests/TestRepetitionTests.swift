import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode

@Test @MainActor func repeatFlagsReachXcodeAndHistory() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "MAC-1")
    for (flags, mode, arguments) in [
        (["--repeat=5"], TestRepetition.Mode.fixed(5), ["-test-iterations", "5"]),
        (["--retry", "2"], .retry(2), ["-retry-tests-on-failure", "-test-iterations", "3"]),
        (["--until-failure"], .untilFailure, ["-run-tests-until-failure"]),
    ] {
        let outcome = await fixture.run(.test, ["--only", "AppTests", "--relaunch"] + flags)
        #expect(outcome.status == 0)
        let call = try #require(await fixture.xcode.calls.last { $0.last == "test" })
        #expect(call.contains("-only-testing:AppTests"))
        #expect(call.firstRange(of: arguments + ["-test-repetition-relaunch-enabled", "YES"]) != nil)
        #expect(try fixture.history().first?.repetition == TestRepetition(mode, relaunch: true))
    }
}

@Test func repeatFlagsRejectInvalidCombinations() {
    for flags in [
        ["--repeat"], ["--repeat", "0"], ["--retry", "-1"], ["--retry=abc"], ["--retry", String(Int.max)],
        ["--retry", "2", "--repeat", "2"], ["--until-failure", "--retry", "1"], ["--until-failure=2"], ["--relaunch"],
    ] {
        #expect(throws: ActivityCommand.UsageError.self) { try ActivityCommand.parse(.test, flags) }
    }
    #expect(throws: ActivityCommand.UsageError.self) { try ActivityCommand.parse(.build, ["--repeat", "2"]) }
}

/// Mirrors xcresulttool's test tree and attachment manifest for an XCTest failing on its second run.
private struct RepeatedTests: CommandRunning {
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        if executable == "xcodebuild", let index = arguments.firstIndex(of: "-resultBundlePath") {
            try FileManager.default.createDirectory(atPath: arguments[index + 1], withIntermediateDirectories: true)
            output?(Data("Test Case '-[Fixture testExample]' failed (0.1 seconds).\n** TEST FAILED **\n".utf8))
            throw AppError("Tests failed")
        }
        if arguments.starts(with: ["xcresulttool", "get", "test-results", "tests"]) {
            return Data(
                """
                {"testNodes":[{"nodeType":"Test Case","nodeIdentifier":"Fixture/testExample()",
                    "nodeIdentifierURL":"test://fixture","result":"Failed","children":[
                    {"nodeType":"Repetition","nodeIdentifier":"1","result":"Passed","duration":"0.1s"},
                    {"nodeType":"Repetition","nodeIdentifier":"2","result":"Failed","duration":"0.2s","children":[
                        {"nodeType":"Failure Message","name":"Wrong count",
                         "sourceLocation":{"filePath":"Fixture.swift","lineNumber":9}}]}]}]}
                """.utf8)
        }
        if arguments.starts(with: ["xcresulttool", "export", "attachments"]),
            let index = arguments.firstIndex(of: "--output-path")
        {
            #expect(arguments.contains("test://fixture"))
            let directory = URL(fileURLWithPath: arguments[index + 1])
            try Data(
                """
                [{"attachments":[{"exportedFileName":"pass.txt","repetitionNumber":1},
                                 {"exportedFileName":"failure.json","repetitionNumber":2}]}]
                """.utf8
            ).write(to: directory.appendingPathComponent("manifest.json"))
            for file in ["pass.txt", "failure.json"] { try Data().write(to: directory.appendingPathComponent(file)) }
            return Data()
        }
        throw AppError("Unexpected command: \(executable) \(arguments)")
    }
}

@Test @MainActor func pickerRetainsFirstFailureAndSelectsItsAttachment() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let client = XcodeClient(runner: RepeatedTests())
    let container = try fixture.container
    let model = WorkspaceModel(containers: [container], client: client)
    let manager = try BuildManager(
        store: ProjectStore(container: container, stateRoot: fixture.state, cacheRoot: fixture.cache), client: client)
    model.manager = manager
    model.scheme = "App"
    model.destinations = [Destination(id: "MAC-1", name: "My Mac", platform: "macOS")]
    model.destinationID = "MAC-1"
    let view = WorkspaceView(model: model, live: false)
    func choose(_ filter: String = "") {
        for character in filter { _ = view.handle(KeyPress(.character(character))) }
        _ = view.handle(KeyPress(.return))
    }
    func render() -> String {
        RenderOnce.render(
            view.frame(width: 120, height: 30), width: 120,
            environment: ["LANG": "en_US.UTF-8", "NO_COLOR": "1"], isStdoutTTY: false)
    }
    _ = view.handle(KeyPress(.character("t")))
    choose("mode")
    #expect(render().contains("Retry failures up to N times"))
    choose("retry")
    choose("0")
    #expect(model.menu?.title == "Repeat tests")
    _ = view.handle(KeyPress(.backspace))
    choose("12")
    #expect(render().contains("Retry failures up to 12 times"))
    choose("mode")
    choose("Run N")
    choose("5")
    #expect(render().contains("Run 5 times"))
    choose("mode")
    choose("until")
    choose("relaunch")
    #expect(render().contains("Relaunch app between repetitions: on"))
    choose("all")
    for task in model.queuedRequests.values { await task.value }
    let id = try #require(manager.records.first?.id)
    await manager.wait(id)
    let record = try #require(try fixture.history().first)
    #expect(record.phase == .testFailed)
    #expect(record.repetition == TestRepetition(.untilFailure, relaunch: true))
    #expect(record.testIterations == 2)
    #expect(render().contains("Until fail ×2"))
    _ = view.handle(KeyPress(.character("2")))
    choose()
    choose("browse test")
    await model.pending?.value
    #expect(render().contains("Flaky · Failed · Fixture/testExample()"))
    choose()
    let iterations = render()
    #expect(iterations.contains("Iteration 1 · Passed"))
    #expect(iterations.contains("› Iteration 2 · Failed"))
    if let directory = ProcessInfo.processInfo.environment["LAZYXCODE_SNAPSHOT_DIR"] {
        let url = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try iterations.write(to: url.appendingPathComponent("iterations.txt"), atomically: true, encoding: .utf8)
    }
    choose()
    #expect(model.detailText?.contains("Fixture.swift:9: error: Wrong count") == true)
    choose()
    choose("export")
    await model.pending?.value
    #expect(render().contains("› Iteration 2 · failure.json"))
    #expect(model.menu?.items.count == 2)
    await model.shutdown()
}

@Test func retryResultsKeepTheCaseOutcomeSeparateFromFlakiness() throws {
    let tree = """
        {"testNodes":[{"nodeType":"Test Case","nodeIdentifier":"Recovered","result":"Passed","children":[
            {"nodeType":"Device","children":[
                {"nodeType":"Repetition","nodeIdentifier":"2","result":"Passed"},
                {"nodeType":"Repetition","nodeIdentifier":"1","result":"Failed"}]}]},
            {"nodeType":"Test Case","nodeIdentifier":"Known","result":"Passed","children":[
                {"nodeType":"Repetition","result":"Expected Failure"},
                {"nodeType":"Repetition","result":"Skipped"},
                {"nodeType":"Repetition","result":"Passed"}]}]}
        """
    let tests = try XcodeClient.parseTestResults(Data(tree.utf8))
    #expect(tests.map(\.flaky) == [false, true])
    #expect(tests.map(\.failed) == [false, false])
    #expect(tests.last?.iterations.map(\.result) == ["Failed", "Passed"])
}
