import Foundation
import Testing

@testable import LazyXcodeCore

/// What `xcodebuild analyze` printed for `main.c` with Xcode 27.2: a compiler warning, then the analyzer's
/// warnings, each with its checker, once per architecture.
let analyzeLog = """
    CompileC /dd/Build/Intermediates.noindex/Tool.build/Debug/Tool.build/Objects-normal/arm64/main.o /src/main.c normal arm64 c com.apple.compilers.llvm.clang.1_0.compiler (in target 'Tool' from project 'Tool')
    /src/main.c:2:5: warning: unused variable 'y' [-Wunused-variable]
    Analyze /src/main.c normal arm64 (in target 'Tool' from project 'Tool')
    /src/main.c:4:10: warning: Value stored to 'p' during its initialization is never read [deadcode.DeadStores]
    /src/main.c:12:14: warning: The left operand of '+' is a garbage value [core.UndefinedBinaryOperatorResult]
    Analyze /src/main.c normal x86_64 (in target 'Tool' from project 'Tool')
    /src/main.c:4:10: warning: Value stored to 'p' during its initialization is never read [deadcode.DeadStores]
    /src/main.c:12:14: warning: The left operand of '+' is a garbage value [core.UndefinedBinaryOperatorResult]
    ** ANALYZE SUCCEEDED **

    """

/// `xcresulttool get build-results` for the same analysis. Lines and columns in `sourceURL` count from zero.
let analyzeBuildResults = #"""
    {"actionTitle":"Build for Analyzing \"Tool\"","analyzerWarningCount":2,"analyzerWarnings":[{"className":"DVTTextDocumentLocation","issueType":"Unused code","message":"Value stored to 'p' during its initialization is never read","sourceURL":"file:///src/main.c#EndingColumnNumber=9&EndingLineNumber=3&StartingColumnNumber=9&StartingLineNumber=3"},{"className":"DVTTextDocumentLocation","issueType":"Logic error","message":"The left operand of '+' is a garbage value","sourceURL":"file:///src/main.c#EndingColumnNumber=13&EndingLineNumber=11&StartingColumnNumber=13&StartingLineNumber=11"}],"destination":{"architecture":"arm64","deviceId":"MAC","deviceName":"My Mac","modelName":"Mac Mini","osVersion":"27.0.1","platform":"macOS"},"endTime":1797798957.027,"errorCount":0,"errors":[],"startTime":1797798954.861,"status":"succeeded","warningCount":1,"warnings":[{"issueType":"Warning","message":"unused variable 'y'","sourceURL":"file:///src/main.c#StartingLineNumber=1&StartingColumnNumber=4"}]}
    """#

@Test func resultBundleIssuesCountLinesFromOne() throws {
    let issues = try XcodeClient.parseAnalyzerIssues(Data(analyzeBuildResults.utf8))
    #expect(
        issues == [
            AnalyzerIssue(
                file: "/src/main.c", line: 4, column: 10, category: "Unused code",
                message: "Value stored to 'p' during its initialization is never read"),
            AnalyzerIssue(
                file: "/src/main.c", line: 12, column: 14, category: "Logic error",
                message: "The left operand of '+' is a garbage value"),
        ])
    let spaced =
        #"{"analyzerWarnings":[{"issueType":"Logic error","message":"m","sourceURL":"file:///My%20App/a.m#StartingLineNumber=0"}],"warnings":[]}"#
    #expect(try XcodeClient.parseAnalyzerIssues(Data(spaced.utf8)).first?.file == "/My App/a.m")
    #expect(throws: AppError.self) { try XcodeClient.parseAnalyzerIssues(Data(#"{"testNodes":[]}"#.utf8)) }
}

@Test func onlyAnalyzerCheckersMarkAWarningAsTheAnalyzers() {
    #expect(AnalyzerIssue.checker(in: "Division by zero [core.DivideZero]")! == ("Division by zero", "core.DivideZero"))
    #expect(AnalyzerIssue.checker(in: "Leak [osx.cocoa.RetainCount]")?.checker == "osx.cocoa.RetainCount")
    #expect(AnalyzerIssue.checker(in: "unused variable 'y' [-Wunused-variable]") == nil)
    #expect(AnalyzerIssue.checker(in: "'v4' is deprecated [#DeprecatedDeclaration]") == nil)
    #expect(AnalyzerIssue.checker(in: "see [Foo.bar]") == nil)
    #expect(AnalyzerIssue.checker(in: "array [a.]") == nil)
}

@Test func theLogListsAnalyzerIssuesApartFromCompilerWarnings() {
    var summary = BuildOutput()
    summary.append(Data(analyzeLog.utf8))
    summary.finish()
    #expect(
        summary.analyzerIssues == [
            AnalyzerIssue(
                file: "/src/main.c", line: 4, column: 10, checker: "deadcode.DeadStores",
                message: "Value stored to 'p' during its initialization is never read"),
            AnalyzerIssue(
                file: "/src/main.c", line: 12, column: 14, checker: "core.UndefinedBinaryOperatorResult",
                message: "The left operand of '+' is a garbage value"),
        ])
    // A build keeps every warning together, as before.
    #expect(summary.diagnostics.count == 3)
    #expect(summary.compilerDiagnostics.map(\.message) == ["unused variable 'y' [-Wunused-variable]"])
    #expect(summary.stepTimings().map(\.name) == ["Compile sources", "Analyze"])
    #expect(summary.text().contains("DIAGNOSTICS (3)"))
    #expect(!summary.text().contains("ANALYZER ISSUES"))

    let text = summary.text(phase: .succeeded, analyzer: AnalyzerResults(issues: summary.analyzerIssues))
    #expect(text.contains("DIAGNOSTICS (1)\n  warning: main.c:2:5 — unused variable 'y' [-Wunused-variable]\n"))
    #expect(
        text.contains(
            """
            ANALYZER ISSUES (2)
              main.c:4:10 · deadcode.DeadStores — Value stored to 'p' during its initialization is never read
              main.c:12:14 · core.UndefinedBinaryOperatorResult — The left operand of '+' is a garbage value
            """))
    #expect(BuildOutput().text(phase: .building, analyzer: AnalyzerResults(issues: [])).hasSuffix("  ● Analyzing..."))
    #expect(
        BuildOutput().text(phase: .succeeded, analyzer: AnalyzerResults(issues: [])).hasSuffix("  No analyzer issues"))
}

@Test func resultBundleIssuesTakeTheirCheckersFromTheLog() throws {
    var summary = BuildOutput()
    summary.append(Data(analyzeLog.utf8))
    let issues = AnalyzerIssue.merging(
        try XcodeClient.parseAnalyzerIssues(Data(analyzeBuildResults.utf8)), log: summary.analyzerIssues)
    #expect(issues.map(\.checker) == ["deadcode.DeadStores", "core.UndefinedBinaryOperatorResult"])
    #expect(issues.map(\.category) == ["Unused code", "Logic error"])
    #expect(
        issues[1].compilerStyle
            == "/src/main.c:12:14: warning: The left operand of '+' is a garbage value [core.UndefinedBinaryOperatorResult]"
    )
    // Without the log, the category says what kind of issue it is.
    let unmatched = AnalyzerIssue.merging(
        issues.map {
            var issue = $0
            issue.checker = nil
            return issue
        }, log: [])
    #expect(
        unmatched[0].summary
            == "main.c:4:10 · Unused code — Value stored to 'p' during its initialization is never read")
}

@Test func issuesAreNewUnchangedOrResolvedByFileAndMessage() throws {
    func issue(_ line: Int, _ message: String, file: String = "/src/main.c") -> AnalyzerIssue {
        AnalyzerIssue(file: file, line: line, column: 5, checker: "core.Check", message: message)
    }
    let baseline = AnalyzerResults.Baseline(id: "1875FC7F-0000", startedAt: Date(timeIntervalSince1970: 0))
    let results = AnalyzerResults(
        issues: [issue(30, "Moved down"), issue(8, "Twice"), issue(9, "Twice"), issue(2, "Brand new")],
        baseline: (
            baseline,
            [issue(20, "Moved down"), issue(8, "Twice"), issue(4, "Fixed"), issue(20, "Moved down", file: "/src/b.c")]
        ))
    #expect(results.baseline == baseline)
    #expect(results.counts == .init(total: 4, new: 2, unchanged: 2, resolved: 2))
    #expect(results.issues.map(\.change) == [.new, .new, .unchanged, .unchanged])
    #expect(results.issues.map(\.message) == ["Twice", "Brand new", "Moved down", "Twice"])
    #expect(results.resolved.map(\.file) == ["/src/main.c", "/src/b.c"])
    #expect(
        results.lines() == [
            "ANALYZER ISSUES (4) · 2 new, 2 unchanged, 2 resolved",
            "  new       main.c:9:5 · core.Check — Twice",
            "  new       main.c:2:5 · core.Check — Brand new",
            "  unchanged main.c:30:5 · core.Check — Moved down",
            "  unchanged main.c:8:5 · core.Check — Twice",
            "  resolved  main.c:4:5 · core.Check — Fixed",
            "  resolved  b.c:20:5 · core.Check — Moved down",
        ])
    #expect(results.text.hasPrefix("Analyzer issues (4): 2 new, 2 unchanged, 2 resolved since analysis 1875FC7F\n"))
    #expect(results.text.contains("\n  new       /src/main.c:2:5: warning: Brand new [core.Check]\n"))

    let first = AnalyzerResults(issues: [issue(1, "Only")])
    #expect(first.issues.map(\.change) == [nil])
    #expect(first.lines() == ["ANALYZER ISSUES (1)", "  main.c:1:5 · core.Check — Only"])
    #expect(first.text.hasPrefix("Analyzer issues (1). No earlier analysis of this scheme to compare with.\n"))
}

@Test func analyzeRunsTheSchemesAnalyzeActionIntoAResultBundle() {
    var record = BuildRecord(
        container: Container(kind: .project, name: "Tool.xcodeproj", path: "/src/Tool.xcodeproj"), scheme: "Tool",
        destination: Destination(id: "MAC", name: "My Mac", platform: "macOS"), operation: .analyze,
        derivedData: "/dd", logPath: "/log")
    record.resultBundlePath = "/results/Analysis.xcresult"
    let arguments = XcodeClient().arguments(for: record)
    #expect(arguments.suffix(3) == ["-resultBundlePath", "/results/Analysis.xcresult", "analyze"])
    #expect(!arguments.contains("build"))
}

@Test func analyzerResultsAreRemovedSoEveryFileIsAnalyzedAgain() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let target = root.appendingPathComponent("Build/Intermediates.noindex/Tool.build/Debug/Tool.build")
    let results = target.appendingPathComponent("StaticAnalyzer/Tool/Tool/normal/arm64/main.plist")
    let objects = target.appendingPathComponent("Objects-normal/arm64/main.o")
    for file in [results, objects] {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: file.path, contents: Data())
    }
    XcodeClient.removeAnalyzerResults(in: root.path)
    #expect(!FileManager.default.fileExists(atPath: target.appendingPathComponent("StaticAnalyzer").path))
    #expect(FileManager.default.fileExists(atPath: objects.path), "compiled objects stay, so nothing recompiles")
    XcodeClient.removeAnalyzerResults(in: root.appendingPathComponent("missing").path)
}

@Test func onlyAnAnalysisWithResultsListsItsIssuesApart() throws {
    var summary = BuildOutput()
    summary.append(Data(analyzeLog.utf8))
    var record = BuildRecord(
        container: Container(kind: .project, name: "Tool.xcodeproj", path: "/src/Tool.xcodeproj"), scheme: "Tool",
        destination: Destination(id: "MAC", name: "My Mac", platform: "macOS"), operation: .analyze,
        derivedData: "/dd", logPath: "/log")
    record.phase = .buildFailed
    record.finishedAt = record.startedAt
    let failed = ActivityReport(record: record, summary: summary)
    #expect(failed.diagnostics.count == 3)
    #expect(failed.conciseText().contains("Analysis failed in "))

    record.phase = .succeeded
    let results = AnalyzerResults(issues: summary.analyzerIssues)
    let succeeded = ActivityReport(record: record, summary: summary, analysis: results)
    #expect(succeeded.diagnostics.map(\.line) == [2])
    #expect(succeeded.conciseText().contains("Analysis succeeded in 0ms: 2 issues\nLog: /log"))
}

@Test func analyzerIssuesAreAllKeptPastTheDiagnosticsLimit() {
    var summary = BuildOutput()
    let warnings = (1...300).map { "/src/a.c:\($0):1: warning: unused variable 'v\($0)' [-Wunused-variable]\n" }
    summary.append(Data((warnings.joined() + analyzeLog).utf8))
    summary.finish()
    #expect(summary.diagnostics.count == 256)
    #expect(summary.analyzerIssues.map(\.checker) == ["deadcode.DeadStores", "core.UndefinedBinaryOperatorResult"])
    #expect(!summary.analyzerIssuesLimited)
    #expect(summary.text().contains("[Summary limit reached"))
}

private actor RecordingRunner: CommandRunning {
    var commands: [[String]] = []
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        commands.append([executable] + arguments)
        return Data()
    }
}

@Test @MainActor func anAnalysisLeavesTheLastBuiltAppAndCompileCommandsAlone() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lazyxcode \(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let container = Container(
        kind: .project, name: "App.xcodeproj", path: root.appendingPathComponent("App.xcodeproj").path)
    let store = ProjectStore(
        container: container, stateRoot: root.appendingPathComponent("state"),
        cacheRoot: root.appendingPathComponent("cache"))
    let phone = Destination(id: "PHONE", name: "iPhone 17", platform: "iOS Simulator")
    let slot = store.derivedData(slot: 0).path
    var run = BuildRecord(
        id: "run-001", container: container, scheme: "App", destination: phone, operation: .run, derivedData: slot,
        logPath: store.logURL(id: "run-001").path)
    run.phase = .succeeded
    run.product = Product(appPath: slot + "/Build/Products/Debug-iphonesimulator/App.app", bundleID: "com.example.App")
    var analysis = BuildRecord(
        id: "analysis-001", container: container, scheme: "App", destination: phone, operation: .analyze,
        derivedData: slot, logPath: store.logURL(id: "analysis-001").path)
    analysis.phase = .succeeded
    analysis.startedAt = run.startedAt.addingTimeInterval(60)
    try store.save([analysis, run])
    let runner = RecordingRunner()
    let manager = try BuildManager(store: store, client: XcodeClient(runner: runner))
    #expect(manager.records.first?.operation == .analyze)
    // Reset and relaunch find the run's app past the newer analysis, without asking Xcode where an analysis put one.
    let app = await manager.lastBuiltApp(scheme: "App", configuration: nil, destination: phone)
    #expect(app?.product == run.product)
    #expect(await runner.commands.isEmpty)
    // Editor build settings come from compile steps: the analyzer's Analyze steps add no compile commands.
    let analyzeSteps = analyzeLog.split(separator: "\n").drop { !$0.hasPrefix("Analyze ") }.joined(separator: "\n")
    #expect(BuildLogCommands.parse(analyzeSteps).isEmpty)
}
