import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode

/// What `xcodebuild analyze` prints and `xcresulttool get build-results` reports for `file`: a compiler warning on
/// line 2, then each analyzer issue as `(line, checker, category, message)`.
private func analysis(
    _ file: String, _ issues: [(line: Int, checker: String, category: String, message: String)]
) -> (log: String, results: String) {
    var log = "CompileC /dd/main.o \(file) normal arm64 c (in target 'App' from project 'App')\n"
    log += "\(file):2:5: warning: unused variable 'y' [-Wunused-variable]\n"
    log += "Analyze \(file) normal arm64 (in target 'App' from project 'App')\n"
    var warnings: [JSONValue] = []
    for issue in issues {
        log += "\(file):\(issue.line):9: warning: \(issue.message) [\(issue.checker)]\n"
        warnings.append(
            .object([
                "issueType": .string(issue.category), "message": .string(issue.message),
                "sourceURL": .string(
                    URL(fileURLWithPath: file).absoluteString
                        + "#StartingLineNumber=\(issue.line - 1)&StartingColumnNumber=8"),
            ]))
    }
    log += "** ANALYZE SUCCEEDED **\n"
    let results: JSONValue = .object([
        "analyzerWarnings": .array(warnings), "warnings": .array([]), "errors": .array([]),
    ])
    return (log, String(decoding: try! JSONEncoder().encode(results), as: UTF8.self))
}

@Test @MainActor func analyzeMarksIssuesAgainstTheSchemesPreviousAnalysis() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let first = analysis(
        "/src/main.c",
        [
            (4, "deadcode.DeadStores", "Unused code", "Value stored to 'p' is never read"),
            (9, "core.DivideZero", "Logic error", "Division by zero"),
        ])
    await fixture.xcode.analyzerFinds(log: first.log, results: first.results)
    let firstRun = await fixture.run(.analyze, ["--json"])
    #expect(firstRun.status == 0)
    let report = try JSONValue.decode(Data(firstRun.output.utf8))
    #expect(report["operation"].string == "analyze")
    #expect(report["status"].string == "succeeded")
    #expect(report["resultBundlePath"].string.hasSuffix("Analysis.xcresult"))
    // Analyzer issues are listed apart from the compiler's warnings.
    #expect(report["diagnostics"].array.map { $0["message"].string } == ["unused variable 'y' [-Wunused-variable]"])
    #expect(report["analysis"]["baseline"] == .null)
    let issue = try #require(report["analysis"]["issues"].array.first)
    #expect(issue["file"].string == "/src/main.c")
    #expect(issue["line"].number == 4)
    #expect(issue["column"].number == 9)
    #expect(issue["checker"].string == "deadcode.DeadStores")
    #expect(issue["category"].string == "Unused code")
    #expect(issue["message"].string == "Value stored to 'p' is never read")
    #expect(issue["change"] == .null)
    let call = try #require(await fixture.xcode.calls.first { $0.last == "analyze" })
    #expect(call.contains("-resultBundlePath"))
    #expect(call.contains("id=SIM-1"))

    // The dead store moved down a line, the division by zero is fixed, and a leak is new.
    let second = analysis(
        "/src/main.c",
        [
            (5, "deadcode.DeadStores", "Unused code", "Value stored to 'p' is never read"),
            (12, "unix.Malloc", "Memory error", "Potential leak of memory pointed to by 'q'"),
        ])
    await fixture.xcode.analyzerFinds(log: second.log, results: second.results)
    let secondRun = await fixture.run(.analyze)
    #expect(secondRun.status == 0)
    let firstID = String(report["id"].string.prefix(8))
    #expect(secondRun.output.hasPrefix("Analyzing App on iPhone 16 (18.4)...\n"))
    #expect(
        secondRun.output.contains(
            """
            /src/main.c:2:5: warning: unused variable 'y' [-Wunused-variable]

            Analyzer issues (2): 1 new, 1 unchanged, 1 resolved since analysis \(firstID)
              new       /src/main.c:12:9: warning: Potential leak of memory pointed to by 'q' [unix.Malloc]
              unchanged /src/main.c:5:9: warning: Value stored to 'p' is never read [deadcode.DeadStores]
              resolved  /src/main.c:9:9: warning: Division by zero [core.DivideZero]

            Analysis succeeded in
            """))
    #expect(secondRun.output.contains(": 2 issues, 1 new\nLog: "))

    // `lazyxcode last` reads the same comparison back from the history.
    let last = await fixture.history(.last, ["--kind", "analyze", "--json"])
    #expect(last.status == 0)
    let lastReport = try JSONValue.decode(Data(last.output.utf8))
    #expect(lastReport["analysis"]["baseline"]["id"].string == report["id"].string)
    #expect(lastReport["analysis"]["counts"]["new"].number == 1)
    #expect(lastReport["analysis"]["counts"]["unchanged"].number == 1)
    #expect(lastReport["analysis"]["counts"]["resolved"].number == 1)
    #expect(lastReport["analysis"]["issues"].array.map { $0["change"].string } == ["new", "unchanged"])
    #expect(lastReport["analysis"]["resolved"].array.first?["checker"].string == "core.DivideZero")
}

@Test @MainActor func analyzeHelpDescribesTheComparison() throws {
    #expect(ActivityCommand.operations["analyze"] == .analyze)
    let help = ActivityCommand.help(.analyze)
    #expect(
        help.hasPrefix(
            "Usage: lazyxcode analyze [--scheme <name>] [--destination <udid|name>] [--configuration <name>]\n"
                + "                         [--json] [--standalone]\n"))
    #expect(help.contains("instead of the scheme's"))
    #expect(help.contains("new, unchanged, or resolved"))
    #expect(!help.contains("--only"))
    #expect(CLI.help.contains("lazyxcode build | run | test | analyze"))
    #expect(try ActivityCommand.parse(.analyze, ["--scheme", "App", "--json"]).request.operation == .analyze)
    // Test-only flags are refused rather than ignored.
    for (arguments, message) in [
        (["--only", "AppTests"], "--only applies to lazyxcode test"),
        (["--repeat", "3"], "--repeat applies to lazyxcode test"),
        (["--retry", "2"], "--retry applies to lazyxcode test"),
        (["--until-failure"], "--until-failure applies to lazyxcode test"),
        (["--relaunch"], "--relaunch requires --repeat, --retry or --until-failure"),
    ] {
        #expect(throws: ActivityCommand.UsageError(message)) { try ActivityCommand.parse(.analyze, arguments) }
    }
}

@Test func theResolverRefusesToRepeatAnAnalysis() async throws {
    var request = ActivityRequest(operation: .analyze)
    request.repetition = TestRepetition(.fixed(2))
    let resolver = ActivityResolver(
        client: XcodeClient(runner: ResultBundles(results: [:])), preferences: Preferences())
    let container = Container(kind: .project, name: "App.xcodeproj", path: "/App.xcodeproj")
    await #expect(throws: ActivityUsageError.self) { try await resolver.plan(request, container: container) }
}

/// Answers `xcresulttool get build-results` with each result bundle's own issues.
private struct ResultBundles: CommandRunning {
    let results: [String: String]
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        if arguments.starts(with: ["xcresulttool", "get", "build-results"]),
            let index = arguments.firstIndex(of: "--path"), let result = results[arguments[index + 1]]
        {
            return Data(result.utf8)
        }
        return Data()
    }
}

/// Two analyses of `App/main.c` in the history, the newer one selected.
@MainActor private final class AnalyzedProject {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lazyxcode analyze \(UUID().uuidString)")
    let model: WorkspaceModel
    var opened: [EditorCommand] = []
    var source: String { root.appendingPathComponent("App/main.c").path }

    init() throws {
        let source = root.appendingPathComponent("App/main.c")
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "".write(to: source, atomically: true, encoding: .utf8)
        let container = Container(
            kind: .project, name: "App.xcodeproj", path: root.appendingPathComponent("App.xcodeproj").path)
        let state = root.appendingPathComponent("state")
        let store = ProjectStore(container: container, stateRoot: state, cacheRoot: state)
        let destination = Destination(id: "MAC-1", name: "My Mac", platform: "macOS")
        let analyses = [
            analysis(
                source.path,
                [
                    (4, "deadcode.DeadStores", "Unused code", "Value stored to 'p' is never read"),
                    (9, "core.DivideZero", "Logic error", "Division by zero"),
                ]),
            analysis(
                source.path,
                [
                    (12, "unix.Malloc", "Memory error", "Potential leak"),
                    (5, "deadcode.DeadStores", "Unused code", "Value stored to 'p' is never read"),
                ]),
        ]
        var records: [BuildRecord] = []
        var results: [String: String] = [:]
        for (index, analyzed) in analyses.enumerated() {
            let id = "analysis-00\(index + 1)"
            var record = BuildRecord(
                id: id, container: container, scheme: "App", destination: destination, operation: .analyze,
                derivedData: "/cache", logPath: store.logURL(id: id).path)
            record.phase = .succeeded
            record.startedAt = Date(timeIntervalSince1970: 1000 * Double(index + 1))
            record.finishedAt = record.startedAt.addingTimeInterval(5)
            let bundle = try store.resultDirectory(id: id).appendingPathComponent("Analysis.xcresult")
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            record.resultBundlePath = bundle.path
            results[bundle.path] = analyzed.results
            try FileManager.default.createDirectory(
                at: store.logURL(id: id).deletingLastPathComponent(), withIntermediateDirectories: true)
            try analyzed.log.write(to: store.logURL(id: id), atomically: true, encoding: .utf8)
            records.insert(record, at: 0)
        }
        try store.save(records)
        model = WorkspaceModel(containers: [container], client: XcodeClient(runner: ResultBundles(results: results)))
        model.manager = try BuildManager(store: store, client: model.client)
        model.scheme = "App"
        model.destinations = [destination]
        model.destinationID = destination.id
        model.editorEnvironment = ["EDITOR": "nvim"]
        model.launchEditor = { [unowned self] command in
            opened.append(command)
            return 0
        }
    }

    /// Selects the newer analysis and waits for its log and its comparison with the older one.
    func selectNewest() async {
        model.selectRecord("analysis-002")
        let loads = [model.historyLoad, model.analysisLoad]
        for load in loads { await load?.value }
    }

    func render() -> String {
        RenderOnce.render(
            WorkspaceView(model: model, live: false).frame(width: 140, height: 36), width: 140,
            environment: ["NO_COLOR": "1", "LANG": "en_US.UTF-8"], isStdoutTTY: false)
    }

    deinit { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func anAnalysisListsItsIssuesApartAndOpensThemInTheEditor() async throws {
    let project = try AnalyzedProject()
    await project.selectNewest()
    let model = project.model
    #expect(model.selectedRecord?.operationLabel == "Analyze")
    let text = model.displayedText
    #expect(text.contains("DIAGNOSTICS (1)\n  warning: main.c:2:5 — unused variable 'y' [-Wunused-variable]\n"))
    #expect(
        text.contains(
            """
            ANALYZER ISSUES (2) · 1 new, 1 unchanged, 1 resolved
              new       main.c:12:9 · unix.Malloc — Potential leak
              unchanged main.c:5:9 · deadcode.DeadStores — Value stored to 'p' is never read
              resolved  main.c:9:9 · core.DivideZero — Division by zero
            """))
    #expect(!text.contains("[Enter] Results, rerun failures"))
    let screen = project.render()
    #expect(screen.contains("Analyze · App"))
    #expect(screen.contains("ANALYZER ISSUES (2) · 1 new, 1 unchanged, 1 resolved"))
    #expect(screen.contains("new       main.c:12:9 · unix.Malloc — Potential leak"))
    #expect(outputStyle("  new       main.c:12:9 · unix.Malloc — Potential leak") == .warning)
    #expect(outputStyle("  resolved  main.c:9:9 · core.DivideZero — Division by zero") == .muted)

    // n steps through the compiler warning and the current issues. A resolved issue isn't linked, since its line
    // may have changed.
    let view = WorkspaceView(model: model, live: false)
    var visited: [CodeLocation?] = []
    for _ in 0..<4 {
        _ = view.handle(KeyPress(.character("n")))
        visited.append(model.highlightedLocation)
    }
    #expect(
        visited == [
            CodeLocation(file: project.source, line: 2, column: 5),
            CodeLocation(file: project.source, line: 12, column: 9),
            CodeLocation(file: project.source, line: 5, column: 9),
            CodeLocation(file: project.source, line: 2, column: 5),
        ])
    _ = view.handle(KeyPress(.character("n")))
    _ = view.handle(KeyPress(.return))
    for _ in 0..<100 where project.opened.isEmpty { await Task.yield() }
    #expect(project.opened.first?.argv.suffix(2) == ["+12", project.source])
}

@Test @MainActor func theFirstAnalysisOfASchemeHasNothingToCompareWith() async throws {
    let project = try AnalyzedProject()
    project.model.selectRecord("analysis-001")
    let loads = [project.model.historyLoad, project.model.analysisLoad]
    for load in loads { await load?.value }
    #expect(
        project.model.displayedText.contains(
            """
            ANALYZER ISSUES (2)
              main.c:4:9 · deadcode.DeadStores — Value stored to 'p' is never read
              main.c:9:9 · core.DivideZero — Division by zero
            """))
}

@Test @MainActor func zStartsAnAnalysisActivity() async throws {
    let project = try AnalyzedProject()
    let model = project.model
    let view = WorkspaceView(model: model, live: false)
    #expect(WorkspaceView.help.contains("z               Analyze with Xcode's static analyzer"))
    // A is left for other actions, such as Archive, which only opens a menu.
    _ = view.handle(KeyPress(.character("A")))
    #expect(model.queuedRequests.isEmpty)
    #expect(model.menu?.title == "Archives")
    _ = view.handle(KeyPress(.escape))
    #expect(model.menu == nil)
    _ = view.handle(KeyPress(.character("z")))
    for request in Array(model.queuedRequests.values) { await request.value }
    let record = try #require(model.manager?.records.first)
    #expect(record.operation == .analyze)
    #expect(record.resultBundlePath?.hasSuffix("/Analysis.xcresult") == true)
    #expect(model.selectedRecordID == record.id)
    await model.manager?.wait(record.id)
    #expect(model.manager?.records.first?.phase == .succeeded)
    await model.shutdown()
}
