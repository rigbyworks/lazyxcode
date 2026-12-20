import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode

/// A project directory with a failed build whose summary lists `diagnostics`.
@MainActor private final class FailedBuild {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lazyxcode links \(UUID().uuidString)")
    let model: WorkspaceModel
    var opened: [EditorCommand] = []

    init(log: String, files: [String] = ["App/App.swift"]) throws {
        for file in files {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "".write(to: url, atomically: true, encoding: .utf8)
        }
        let container = Container(
            kind: .project, name: "App.xcodeproj", path: root.appendingPathComponent("App.xcodeproj").path)
        model = WorkspaceModel(containers: [container])
        let state = root.appendingPathComponent("state")
        let store = ProjectStore(container: container, stateRoot: state, cacheRoot: state)
        let destination = Destination(id: "phone", name: "iPhone 17 Pro", os: "26.0", platform: "iOS Simulator")
        var record = BuildRecord(
            id: "failed-001", container: container, scheme: "App", destination: destination, operation: .build,
            derivedData: "/cache", logPath: store.logURL(id: "failed-001").path)
        record.phase = .buildFailed
        record.startedAt = Date(timeIntervalSince1970: 1000)
        record.finishedAt = Date(timeIntervalSince1970: 1010)
        try store.save([record])
        model.manager = try BuildManager(store: store)
        var summary = BuildOutput()
        summary.append(Data((log + "\n** BUILD FAILED **\n").utf8))
        model.outputSummary = summary
        model.editorEnvironment = ["EDITOR": "nvim"]
        model.launchEditor = { [unowned self] command in
            opened.append(command)
            return 0
        }
    }

    func path(_ file: String = "App/App.swift") -> String { root.appendingPathComponent(file).path }

    func render(_ environment: [String: String]) -> String {
        RenderOnce.render(
            WorkspaceView(model: model, live: false).frame(width: 120, height: 30), width: 120,
            environment: environment, isStdoutTTY: true)
    }

    /// Waits for the editor task that Enter starts.
    func waitForEditor() async {
        for _ in 0..<100 where opened.isEmpty { await Task.yield() }
    }

    deinit { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func diagnosticsLinkToTheirFilesOnlyInTerminalsWithHyperlinks() throws {
    let build = try FailedBuild(log: "")
    build.model.outputSummary?.append(
        Data("\(build.path()):4:35: error: cannot convert return expression\n".utf8))
    build.model.pane = 2
    let link = "\u{1B}]8;;" + URL(fileURLWithPath: build.path()).absoluteString + "\u{1B}\\"

    let linked = build.render(["TERM": "xterm-256color", "LANG": "en_US.UTF-8"])
    #expect(linked.contains(link))
    #expect(linked.contains("\u{1B}]8;;\u{1B}\\"), "the link is closed after the row")

    for environment in [["TERM": "vt100"], ["TERM": "dumb"], ["TERM": "xterm-256color", "NO_COLOR": "1"]] {
        let plain = build.render(environment.merging(["LANG": "en_US.UTF-8"]) { $1 })
        if environment["NO_COLOR"] == nil { #expect(!plain.contains("\u{1B}]8;"), "\(environment)") }
        #expect(plain.contains("App.swift:4:35"))
    }
}

@Test @MainActor func testFailureLocationsInResultDetailsAreLinked() throws {
    let build = try FailedBuild(log: "", files: ["AppTests/AppTests.swift"])
    build.model.showDetail(
        "testAdd()  [Failure]  XCTAssertEqual failed: (\"1/2\") is not equal to (\"3\")  \(build.path("AppTests/AppTests.swift")):27"
    )
    #expect(
        build.render(["TERM": "xterm-256color"]).contains(
            "\u{1B}]8;;" + URL(fileURLWithPath: build.path("AppTests/AppTests.swift")).absoluteString))
    let view = WorkspaceView(model: build.model, live: false)
    _ = view.handle(KeyPress(.character("n")))
    #expect(build.model.highlightedLocation == CodeLocation(file: build.path("AppTests/AppTests.swift"), line: 27))
}

@Test @MainActor func enterOpensTheHighlightedDiagnosticInTheEditor() async throws {
    let build = try FailedBuild(log: "")
    var summary = BuildOutput()
    summary.append(
        Data(
            """
            \(build.path()):4:35: error: first
            ld: warning: no location
            \(build.path()):9:2: warning: second
            ** BUILD FAILED **

            """.utf8))
    build.model.outputSummary = summary
    let view = WorkspaceView(model: build.model, live: false)

    // Enter in the Output pane keeps its old meaning until a location is highlighted.
    build.model.pane = 2
    _ = view.handle(KeyPress(.return))
    await build.waitForEditor()
    #expect(build.opened.isEmpty)
    #expect(build.model.status == "This activity has no retained result bundle")

    build.model.pane = 1
    #expect(view.handle(KeyPress(.character("n"))) == .handled)
    #expect(build.model.pane == 2)
    #expect(build.model.highlightedLocation == CodeLocation(file: build.path(), line: 4, column: 35))
    #expect(build.model.footer(width: 120).contains("[Enter] Open in editor"))
    _ = view.handle(KeyPress(.character("n")))
    #expect(build.model.highlightedLocation == CodeLocation(file: build.path(), line: 9, column: 2))
    _ = view.handle(KeyPress(.character("n")))
    #expect(build.model.highlightedLocation?.line == 4, "n wraps to the first location")
    _ = view.handle(KeyPress(.character("N")))
    #expect(build.model.highlightedLocation?.line == 9, "N wraps to the last location")

    #expect(view.handle(KeyPress(.return)) == .handled)
    await build.waitForEditor()
    #expect(build.opened.map(\.arguments) == [["+9", build.path()]])
    #expect(build.model.status == "Closed App.swift:9:2")

    #expect(view.handle(KeyPress(.escape)) == .handled)
    #expect(build.model.outputHighlight == nil)
    #expect(build.model.highlightedLocation == nil)

    // Selecting another view of the output drops the highlight.
    _ = view.handle(KeyPress(.character("n")))
    #expect(build.model.outputHighlight != nil)
    build.model.toggleOutput()
    #expect(build.model.outputHighlight == nil)
    build.model.toggleOutput()
    _ = view.handle(KeyPress(.character("n")))
    build.model.toggleMode()
    #expect(build.model.outputHighlight == nil)
    build.model.toggleMode()

    // The unified log holds the app's messages, so it has no build locations to highlight.
    _ = view.handle(KeyPress(.character("n")))
    build.model.toggleUnifiedLog()
    #expect(build.model.showingUnifiedLog)
    #expect(build.model.outputHighlight == nil)
    _ = view.handle(KeyPress(.character("n")))
    #expect(build.model.outputHighlight == nil)
    #expect(build.model.status == "No file locations in this output")
    build.model.toggleUnifiedLog()
    _ = view.handle(KeyPress(.character("n")))
    #expect(build.model.outputHighlight != nil)
}

@Test @MainActor func aHighlightThatLeftTheOutputNeitherShowsHintsNorUsesUpEsc() throws {
    let build = try FailedBuild(log: "")
    build.model.outputSummary?.append(Data("\(build.path()):3:1: error: oops\n".utf8))
    build.model.highlightLocation(1)
    #expect(build.model.footer(width: 120).contains("[Enter] Open in editor"))
    build.model.showDetail("Details without locations")
    build.model.outputHighlight = OutputHighlight(line: 0, text: "  error: App.swift:3:1 — oops")
    #expect(build.model.highlightedLocation == nil)
    #expect(!build.model.footer(width: 120).contains("[Enter] Open in editor"))
    build.model.back()
    #expect(build.model.detailText == nil, "one Esc leaves the details")
}

@Test @MainActor func enterFallsBackToXcodeWithoutAnEditor() async throws {
    let build = try FailedBuild(log: "")
    build.model.outputSummary?.append(Data("\(build.path()):12:3: error: oops\n".utf8))
    build.model.editorEnvironment = [:]
    build.model.highlightLocation(1)
    build.model.activate()
    #expect(build.model.status == "Opening App.swift:12:3 in Xcode...")
    await build.waitForEditor()
    #expect(build.opened.first?.argv == ["/bin/sh", "-c", "/usr/bin/xed \"$@\"", "xed", "-l", "12", build.path()])
    #expect(build.model.status == "Opened App.swift:12:3 in Xcode")
}

@Test @MainActor func editorFailuresAndMissingFilesShowInTheStatus() async throws {
    let build = try FailedBuild(log: "")
    build.model.launchEditor = { _ in 127 }
    build.model.openInEditor(file: build.path(), line: 2)
    for _ in 0..<100 where !build.model.status.contains("exited") { await Task.yield() }
    #expect(build.model.status == "nvim exited with status 127")
    build.model.openInEditor(file: build.path("App/Gone.swift"), line: 2)
    #expect(build.model.status.hasSuffix("App/Gone.swift no longer exists"))
    build.model.openInEditor(file: "Nowhere.swift", line: 2)
    #expect(build.model.status.hasPrefix("Could not find exactly one Nowhere.swift"))
}

@Test @MainActor func identicalSummaryRowsOpenTheirOwnFiles() async throws {
    let build = try FailedBuild(log: "", files: ["ModuleA/Info.swift", "ModuleB/Info.swift"])
    var summary = BuildOutput()
    summary.append(
        Data(
            """
            \(build.path("ModuleA/Info.swift")):3:1: error: missing import
            \(build.path("ModuleB/Info.swift")):3:1: error: missing import

            """.utf8))
    build.model.outputSummary = summary
    build.model.highlightLocation(1)
    #expect(build.model.highlightedLocation?.file == build.path("ModuleA/Info.swift"))
    build.model.highlightLocation(1)
    #expect(build.model.highlightedLocation?.file == build.path("ModuleB/Info.swift"))
    build.model.activate()
    await build.waitForEditor()
    #expect(build.opened.first?.arguments == ["+3", build.path("ModuleB/Info.swift")])
}

@Test @MainActor func swiftTestingFailuresFindTheirFileInTheProject() async throws {
    let build = try FailedBuild(
        log: "✘ Test example() recorded an issue at AppTests.swift:4:24: Expectation failed: one() == 2",
        files: ["AppTests/AppTests.swift"])
    func located() -> [CodeLocation] {
        Array(build.model.outputLocations(in: build.model.outputLines(width: 120)).values)
    }
    #expect(located().isEmpty)
    build.model.findSourceFiles()
    await build.model.sourceFileSearch?.value
    // The search reports the resolved path, such as /private/var for /var.
    let file = try #require(build.model.sourceFiles["AppTests.swift"] ?? nil)
    #expect(file.hasSuffix("/AppTests/AppTests.swift"))
    let location = CodeLocation(file: file, line: 4, column: 24)
    #expect(located() == [location])
    build.model.pane = 2
    #expect(build.render(["TERM": "xterm-256color"]).contains("\u{1B}]8;;" + location.url))

    build.model.highlightLocation(1)
    build.model.activate()
    await build.waitForEditor()
    #expect(build.opened.first?.arguments == ["+4", location.file])
}

@Test @MainActor func helpListsTheEditorKeys() {
    #expect(WorkspaceView.help.contains("n / N           Highlight the next / previous file location"))
    #expect(WorkspaceView.help.contains("$EDITOR, or Xcode"))
}

@Test @MainActor func sanitizerDiagnosticOpensTheReportedStackFrame() async throws {
    let build = try FailedBuild(log: "")
    build.model.outputSummary?.append(
        Data(
            "[lazyxcode] App console\n==7==ERROR: AddressSanitizer: stack-buffer-overflow\n    #0 in load \(build.path()):16:3\n"
                .utf8))
    let view = WorkspaceView(model: build.model, live: false)
    #expect(outputStyle("==7==ERROR: AddressSanitizer: stack-buffer-overflow") == .danger)
    #expect(outputStyle("WARNING: ThreadSanitizer: data race") == .warning)
    #expect(outputStyle("App.m:2:3: runtime error: division by zero") == .danger)
    _ = view.handle(KeyPress(.character("n")))
    #expect(build.model.outputHighlight?.text.contains("error: App.swift:16:3") == true)
    _ = view.handle(KeyPress(.return))
    await build.waitForEditor()
    #expect(build.opened.first?.arguments == ["+16", build.path()])
}
