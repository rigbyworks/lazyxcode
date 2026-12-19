import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode

/// A run whose app crashed in `App/Model.swift` at line 42.
@MainActor private final class CrashedRun {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lazyxcode crash \(UUID().uuidString)")
    let model: WorkspaceModel
    var opened: [EditorCommand] = []
    var source: String { root.appendingPathComponent("App/Model.swift").path }

    init(reportPath: String? = "/Users/me/Library/Logs/DiagnosticReports/App-2026-12-19-030843.ips") throws {
        let source = root.appendingPathComponent("App/Model.swift")
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "".write(to: source, atomically: true, encoding: .utf8)
        let container = Container(
            kind: .project, name: "App.xcodeproj", path: root.appendingPathComponent("App.xcodeproj").path)
        model = WorkspaceModel(containers: [container])
        let state = root.appendingPathComponent("state")
        let store = ProjectStore(container: container, stateRoot: state, cacheRoot: state)
        let destination = Destination(id: "phone", name: "iPhone 17 Pro", os: "26.0", platform: "iOS Simulator")
        var record = BuildRecord(
            id: "crashed-001", container: container, scheme: "App", destination: destination, operation: .run,
            derivedData: "/cache", logPath: store.logURL(id: "crashed-001").path)
        let crash = CrashSummary(
            exceptionType: "EXC_BAD_ACCESS (SIGSEGV)", terminationReason: "Namespace SIGNAL, Code 11", crashedThread: 0,
            frames: [
                .init(index: 0, image: "libsystem_kernel.dylib", symbol: "__pthread_kill + 8"),
                .init(
                    index: 1, image: "App.debug.dylib", symbol: "Model.load()", file: source.path, line: 42, inApp: true
                ),
            ], reportPath: reportPath)
        record.phase = .crashed
        record.crash = crash
        record.error = crash.headline
        record.startedAt = Date(timeIntervalSince1970: 1000)
        record.finishedAt = Date(timeIntervalSince1970: 1010)
        try store.save([record])
        model.manager = try BuildManager(store: store)
        var summary = BuildOutput()
        summary.append(
            Data(
                ("[lazyxcode 2026-12-19T09:00:00Z] running\nloading\n" + crash.logText
                    + "[lazyxcode 2026-12-19T09:00:05Z] crashed: \(crash.headline)\n").utf8))
        summary.finish()
        model.outputSummary = summary
        model.editorEnvironment = ["EDITOR": "nvim"]
        model.launchEditor = { [unowned self] command in
            opened.append(command)
            return 0
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func aCrashedRunShowsItsCrashAndOpensItsFramesInTheEditor() async throws {
    let run = try CrashedRun()
    #expect(run.model.selectedRecord?.statusLabel == "CRASH")
    let text = run.model.displayedText
    #expect(text.contains("CRASH\n  EXC_BAD_ACCESS (SIGSEGV)\n  Termination: Namespace SIGNAL, Code 11"))
    #expect(text.contains("  ▸ 1  App.debug.dylib         Model.load() at Model.swift:42"))
    #expect(text.contains("  Crash report: /Users/me/Library/Logs/DiagnosticReports/App-2026-12-19-030843.ips"))
    #expect(text.hasSuffix("[CRASH] EXC_BAD_ACCESS (SIGSEGV) at Model.swift:42"))
    #expect(outputStyle("CRASH") == .danger)
    #expect(outputStyle("  ▸ 1  App.debug.dylib         Model.load() at Model.swift:42") == .warning)
    #expect(outputStyle("    0  libsystem_kernel.dylib  __pthread_kill + 8") == .foreground)

    // The app's frame is the output's only file location, and Enter opens it.
    run.model.highlightLocation(1)
    #expect(run.model.highlightedLocation == CodeLocation(file: run.source, line: 42))
    run.model.activate()
    for _ in 0..<100 where run.opened.isEmpty { await Task.yield() }
    #expect(run.opened.first?.argv.suffix(2) == ["+42", run.source])

    run.model.pane = 2
    run.model.outputHighlight = nil
    #expect(run.model.footer(width: 200).contains("[Y] Copy report path"))
}

@Test @MainActor func onlyACrashWithAReportHasAPathToCopy() throws {
    let run = try CrashedRun(reportPath: nil)
    run.model.copyCrashReportPath()
    #expect(run.model.status == "No crash report was found for this run")
    #expect(run.model.displayedText.contains("  No crash report found."))
    run.model.pane = 2
    #expect(!run.model.footer(width: 200).contains("[Y]"))
}
