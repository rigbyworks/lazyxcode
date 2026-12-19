import Foundation
import Testing

@testable import LazyXcodeCore

@Test func repeatedBuildWorkStaysInOneRowPerPhase() {
    var output = BuildOutput()
    for _ in 0..<400 {
        output.append(Data("SwiftCompile App.swift\nLd App\nCompileAssetCatalog Assets\n".utf8))
    }
    let text = output.text()
    #expect(text.contains("BUILD STEPS"))
    #expect(text.components(separatedBy: "Compile sources").count == 2)
    #expect(text.components(separatedBy: "Compile resources").count == 2)
    #expect(!text.contains("→"))
    #expect(!text.contains("limit"))
    #expect(text.split(separator: "\n").count < 15)
}

@Test func compilerCommandLengthDoesNotTruncateConciseOutput() {
    var output = BuildOutput()
    output.append(Data(("    /usr/bin/swiftc " + String(repeating: "-I/path ", count: 2000) + "\n").utf8))
    output.append(Data("/src/App.swift:12:3: warning: unused value\n/src/App.swift:12:3: warning: unused value\n".utf8))
    let text = output.text()
    #expect(text.contains("DIAGNOSTICS (1)"))
    #expect(text.contains("warning: App.swift:12:3 — unused value"))
    #expect(!text.contains("limit"))
    #expect(!text.contains("/src/"))
}

@Test func diagnosticFilterKeepsLinkerAndBuildFailures() {
    var output = BuildOutput()
    let messages = [
        "ld: library not found", "Undefined symbols for architecture arm64:", "duplicate symbol '_main'",
        "Command SwiftCompile failed with a nonzero exit code", "WARNING: check settings",
        "fatal error: missing input",
    ]
    output.append(Data((messages.joined(separator: "\n") + "\n").utf8))
    #expect(output.text().contains("DIAGNOSTICS (\(messages.count))"))
}

/// What `xcodebuild test` prints when the test target doesn't compile, trimmed from a real Xcode 27.2 log.
let testTargetCompileErrorOutput = """
    SwiftDriver SmokeTests normal arm64 com.apple.xcode.tools.swift.compiler (in target 'SmokeTests' from project 'Smoke')
        cd /src
    /src/SmokeTests.swift:5:52: error: Consecutive statements on a line must be separated by ';' (in target 'SmokeTests' from project 'Smoke')

    Test session results, code coverage, and logs:
    \t/results/TestResults.xcresult

    Testing failed:
    \tConsecutive statements on a line must be separated by ';'
    \tTesting cancelled because the build failed.

    ** TEST FAILED **


    The following build commands failed:
    \tSwiftDriver SmokeTests normal arm64 com.apple.xcode.tools.swift.compiler (in target 'SmokeTests' from project 'Smoke')
    \tTesting project Smoke with scheme Smoke
    (2 failures)

    """

@Test func testTargetCompileErrorIsABuildFailure() {
    var output = BuildOutput()
    let start = Date(timeIntervalSince1970: 1000)
    output.append(Data("[lazyxcode 2026-12-19T08:08:51Z] testing\n".utf8), at: start)
    output.append(Data(testTargetCompileErrorOutput.utf8), at: start)
    // The failed commands Xcode lists afterwards aren't more compiling.
    output.append(Data("[lazyxcode 2026-12-19T08:09:51Z] build_failed\n".utf8), at: start.addingTimeInterval(60))
    output.finish(at: start.addingTimeInterval(60))
    #expect(output.buildFailedBeforeTests)
    #expect(
        output.diagnostics == [
            Diagnostic(
                file: "/src/SmokeTests.swift", line: 5, column: 52, severity: "error",
                message:
                    "Consecutive statements on a line must be separated by ';' (in target 'SmokeTests' from project 'Smoke')"
            )
        ])
    #expect(output.stepTimings() == [StepTiming(name: "Compile sources", seconds: 0)])
    let text = output.text()
    #expect(text.hasPrefix("BUILD STEPS"))
    #expect(!text.contains("TEST SUITES"))
    #expect(!text.contains("build commands failed"))
    #expect(text.contains("** TEST FAILED **"))

    // Test discovery (`-enumerate-tests`) doesn't say that testing was cancelled. The failed build commands do.
    var discovery = BuildOutput()
    discovery.append(
        Data(
            testTargetCompileErrorOutput.replacingOccurrences(
                of: "\tTesting cancelled because the build failed.\n", with: ""
            ).utf8))
    discovery.finish()
    #expect(discovery.buildFailedBeforeTests)
}

@Test func failedBuildCommandsExplainAFailureWithoutErrors() {
    var output = BuildOutput()
    output.append(
        Data(
            """
            Command SwiftCompile failed due to signal: Segmentation fault: 11
            ** BUILD FAILED **


            The following build commands failed:
            \tSwiftCompile normal arm64 /src/A.swift (in target 'App' from project 'App')
            \tSwiftCompile normal arm64 /src/B.swift (in target 'App' from project 'App')
            \tSwiftCompile normal arm64 /src/C.swift (in target 'App' from project 'App')
            \tSwiftCompile normal arm64 /src/D.swift (in target 'App' from project 'App')
            \tBuilding project App with scheme App
            (5 failures)

            """.utf8))
    #expect(
        output.diagnostics.map(\.compilerStyle) == [
            "error: Build commands failed: SwiftCompile normal arm64 /src/A.swift (in target 'App' from project 'App'); "
                + "SwiftCompile normal arm64 /src/B.swift (in target 'App' from project 'App'); "
                + "SwiftCompile normal arm64 /src/C.swift (in target 'App' from project 'App'); and 2 more"
        ])
}

@Test func failingTestsAreNotABuildFailure() {
    var output = BuildOutput()
    output.append(
        Data(
            """
            [lazyxcode 2026-12-19T08:08:51Z] testing
            Test Case '-[AppTests.Suite testA]' started.
            /src/AppTests.swift:7: error: -[AppTests.Suite testA] : XCTAssertTrue failed
            Test Case '-[AppTests.Suite testA]' failed (0.100 seconds).

            Testing failed:
            \tXCTAssertTrue failed
            \tTesting cancelled because the build failed.

            ** TEST FAILED **

            """.utf8))
    // Tests that started mean the build succeeded, whatever the rest of the output says.
    #expect(!output.buildFailedBeforeTests)
    #expect(output.text().contains("TEST SUITES (1)"))

    // A test runner that can't launch fails the test action before any test starts, but the build succeeded.
    for container in ["project", "workspace"] {
        var launch = BuildOutput()
        launch.append(
            Data(
                """
                Testing failed:
                \tApp (12345) encountered an error (Early unexpected exit, operation never finished bootstrapping)

                ** TEST FAILED **


                The following build commands failed:
                \tTesting \(container) App with scheme App
                (1 failure)

                """.utf8))
        launch.finish()
        #expect(!launch.buildFailedBeforeTests)
        #expect(launch.diagnostics.isEmpty)
    }
}

@Test func oldGoProgressMarkersKeepRecordedDurations() {
    var output = BuildOutput()
    output.append(
        Data(
            """
            [lazyxcode:step] start 1000000 4 Compile sources
            [lazyxcode:step] done 12500 4 Compile sources
            [lazyxcode:step] start 1012500 5 Link
            [lazyxcode:step] done 1500 5 Link
            ** BUILD SUCCEEDED **

            """.utf8))
    let text = output.text(now: Date(timeIntervalSince1970: 5000))
    #expect(text.contains("12.5s"))
    #expect(text.contains("1.5s"))
    #expect(!text.contains("[lazyxcode:step]"))
}

@Test func testOutputGroupsCasesAndShowsSourceFailures() {
    var output = BuildOutput()
    output.append(
        Data(
            """
            Test Suite 'AppTests.xctest' started at now
            Test Suite 'AccountTests' started at now
            Test Case '-[AppTests.AccountTests testLogin]' started.
            Test Case '-[AppTests.AccountTests testLogin]' passed (0.250 seconds).
            Test Case '-[AppTests.AccountTests testLogout]' started.
            /src/AccountTests.swift:42:7: error: expected signed out
            Test Case '-[AppTests.AccountTests testLogout]' failed (0.125 seconds).
            Test Suite 'AccountTests' failed at now
            ** TEST FAILED **

            """.utf8))
    let text = output.text()
    #expect(text.contains("TEST SUITES (1)"))
    #expect(text.contains("1 passed, 1 failed"))
    #expect(text.contains("375ms"))
    #expect(text.contains("AccountTests.swift:42:7"))
    #expect(!text.contains("Test Case '-["))
}

@Test func consoleWithoutNewlineIsVisibleAndGoConsoleMarkerWorks() {
    var output = BuildOutput()
    output.append(Data("[lazyxcode] App console\npartial console message".utf8))
    #expect(output.text().contains("APP CONSOLE\npartial console message"))
}

@Test func summaryHandlesSplitEscapesUTF8AndOverlongLines() {
    var output = BuildOutput()
    output.append(Data("skip\u{1B}[".utf8).dropFirst(4))
    output.append(Data("31m/src/App.swift:12:3: warning: café".utf8).dropLast())
    output.append(Data([0xA9]) + Data("\u{1B}[0m\r\n[lazyxcode] App console\n\n".utf8))
    let line = String(repeating: "x", count: 4096)
    output.append(Data(line.utf8))
    output.append(Data("discarded\nlast".utf8))
    output.finish()
    let text = output.text()
    #expect(text.contains("warning: App.swift:12:3 — café"))
    #expect(text.contains("Earlier console output omitted"))
    #expect(text.hasSuffix("\n\n" + line + "\nlast"))
}

@Test func liveProgressDurationsSurviveLogReplay() throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let url = fixture.store.logURL(id: "timings")
    let log = try ActivityLog(url: url)
    log.append(Data("SwiftCompile A.swift\nLd App\nSwiftCompile B.swift\n** BUILD SUCCEEDED **\n".utf8))
    log.finish()
    let recorded = try Data(contentsOf: url)
    #expect(String(decoding: recorded, as: UTF8.self).contains("[lazyxcode:step] done"))
    var restored = BuildOutput()
    restored.append(recorded)
    restored.finish()
    #expect(restored.text() == log.summary().text())
}

@Test func appendReturnsEveryTimingMarkerInOrder() {
    var output = BuildOutput()
    let start = Date(timeIntervalSince1970: 1000)
    output.append(Data("SwiftCompile A.swift\n".utf8), at: start)
    let markers = output.append(Data("Ld App\nCodeSign App\n".utf8), at: start.addingTimeInterval(3))
    let expected = """
        [lazyxcode:step] done 3000 4 Compile sources
        [lazyxcode:step] start 1003000 5 Link
        [lazyxcode:step] done 0 5 Link
        [lazyxcode:step] start 1003000 7 Sign

        """
    #expect(markers == Data(expected.utf8))
}

@Test func liveLogInsertsTimingMarkersAfterTheMatchingLineAcrossChunks() throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let url = fixture.store.logURL(id: "chunks")
    let log = try ActivityLog(url: url)
    let compile = Data("SwiftCompile A.swift B.swift\n".utf8)
    let link = Data([0xFF, 0x00, 0x0A]) + Data("Ld App normal arm64\n".utf8)
    let tail = Data("trailing partial line".utf8)
    let data = compile + link + tail
    log.append(data.prefix(8))
    log.append(data.dropFirst(8))

    // Both phases start in the second chunk, so only the shared timestamp varies.
    let text = log.snapshot().text
    let time = try #require(text.firstMatch(of: /start ([0-9]+) 4 Compile sources/)?.1)
    var expected = compile
    expected.append(contentsOf: "[lazyxcode:step] start \(time) 4 Compile sources\n".utf8)
    expected.append(link)
    expected.append(contentsOf: "[lazyxcode:step] done 0 4 Compile sources\n".utf8)
    expected.append(contentsOf: "[lazyxcode:step] start \(time) 5 Link\n".utf8)
    expected.append(tail)
    #expect(try Data(contentsOf: url) == expected)
    #expect(text == String(decoding: expected, as: UTF8.self))
}

@Test func timingAccumulatesRepeatedPhasesAndStopsDuringTests() {
    var output = BuildOutput()
    let start = Date(timeIntervalSince1970: 1000)
    output.append(Data("SwiftCompile A.swift\n".utf8), at: start)
    output.append(Data("Ld App\n".utf8), at: start.addingTimeInterval(3))
    output.append(Data("SwiftCompile B.swift\n".utf8), at: start.addingTimeInterval(5))
    output.append(Data("Test Suite 'Checks' started\n".utf8), at: start.addingTimeInterval(9))
    let text = output.text(now: start.addingTimeInterval(100))
    #expect(text.contains("7.0s"))
    #expect(text.contains("2.0s"))
    #expect(!text.contains("1m"))
}

@Test func resultsAndCoverageAreReadableWithoutJSON() throws {
    let detail = try JSONValue.decode(
        Data(
            #"{"testName":"testLogin()","testResult":"Failed","duration":"0.1s","testRuns":[{"name":"Expected true","sourceLocation":{"filePath":"/src/App.swift","lineNumber":12}}]}"#
                .utf8))
    let text = XcodeClient.testDetailsText(detail)
    #expect(text.contains("Failed  0.1s"))
    #expect(text.contains("Expected true  /src/App.swift:12"))
    #expect(!text.contains("sourceLocation"))
    let change = try JSONValue.decode(
        Data(
            #"{"lineCoverageDelta":{"lineCoverageDelta":0.25},"targetDeltas":[{"name":"App","lineCoverageDelta":{"lineCoverageDelta":0.25}}],"addedFiles":["New.swift"]}"#
                .utf8))
    let comparison = XcodeClient.coverageDifferenceText(change)
    #expect(comparison.contains("+25.00 pp  Overall"))
    #expect(comparison.contains("Added file: New.swift"))
}
