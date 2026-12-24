import Foundation
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode
@testable import LazyXcodeCore

@MainActor private func sampleModel() -> WorkspaceModel {
    let model = WorkspaceModel(containers: [
        Container(kind: .project, name: "Example.xcodeproj", path: "/Example.xcodeproj")
    ])
    model.scheme = "Example"
    model.status = "Ready"
    return model
}

@Test @MainActor func workspaceRendersPanesAtNormalAndNarrowSizes() {
    for (width, height) in [(110, 28), (60, 15), (80, 12)] {
        let model = sampleModel()
        let output = RenderOnce.render(
            WorkspaceView(model: model, live: false).frame(width: width, height: height), width: width,
            environment: ["NO_COLOR": "1"], isStdoutTTY: false)
        #expect(output.contains("[1] Build"))
        #expect(output.contains("[2] Activity"))
        #expect(output.contains("[3] Output"))
        #expect(output.contains("Example"))
    }
}

@Test @MainActor func keyboardNavigationAndSearchAreScopedToPicker() async {
    let model = deviceModel()
    let view = WorkspaceView(model: model, live: false)
    #expect(view.handle(KeyPress(.character("3"))) == .handled)
    #expect(model.pane == 2)
    _ = view.handle(KeyPress(.tab))
    #expect(model.pane == 0)
    _ = view.handle(KeyPress(.tab, modifiers: .shift))
    #expect(model.pane == 2)
    _ = view.handle(KeyPress(.character("d")))
    #expect(model.showingDevices)
    _ = view.handle(KeyPress(.character("1")))
    #expect(model.pane == 2)
    _ = view.handle(KeyPress(.escape))
    #expect(!model.showingDevices)
    model.showMenu("Example picker", [MenuItem("First") {}, MenuItem("Query") {}])
    #expect(view.handle(KeyPress(.character("q"))) == .handled)
    #expect(model.menu?.filtered.count == 1)
    _ = view.handle(KeyPress(.escape))
    #expect(model.menu == nil)
    #expect(view.handle(KeyPress(.character("q"))) == .ignored)
    await model.shutdown()
}

@Test(arguments: [true, false]) @MainActor
func destinationRefreshPreservesOpenPickerSelection(keepSelection: Bool) async throws {
    struct Destinations: CommandRunning {
        let keepSelection: Bool
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            if executable == "xcrun" { return Data(#"{"devices":{}}"#.utf8) }
            let destinations = """
                Available destinations for the scheme:
                  { platform:macOS, id:mac, name:My Mac }
                  { platform:iOS, id:new, name:iPhone A }
                """
            let selected = keepSelection ? "\n  { platform:iOS, id:selected, name:iPhone C }" : ""
            return Data((destinations + selected).utf8)
        }
    }
    let model = WorkspaceModel(
        containers: [Container(kind: .project, name: "App", path: "/App")],
        client: XcodeClient(runner: Destinations(keepSelection: keepSelection)))
    model.scheme = "App"
    model.destinations = [Destination(id: "selected", name: "iPhone C", platform: "iOS", physical: true)]
    model.destinationID = "selected"
    model.buildRow = 1
    let view = WorkspaceView(model: model, live: false)
    #expect(view.handle(KeyPress(.return)) == .handled)
    model.menu?.query = "iPhone"

    await model.destinationRefresh?.value

    let menu = try #require(model.menu)
    #expect(menu.title == "Destination")
    #expect(menu.query == "iPhone")
    #expect(menu.filtered.map(\.id) == (keepSelection ? ["new", "selected"] : ["new"]))
    #expect(menu.index == (keepSelection ? 1 : 0))
    #expect(model.status == "Ready")
}

@Test @MainActor func emptyFailedTestResultsNeverStartWholeSuite() async throws {
    struct EmptyResults: CommandRunning {
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            Data(#"{"testNodes":[]}"#.utf8)
        }
    }
    let model = WorkspaceModel(
        containers: [Container(kind: .project, name: "App", path: "/App")], client: XcodeClient(runner: EmptyResults()))
    let record = BuildRecord(
        container: model.container, scheme: "App", destination: Destination(id: "phone", name: "Phone"),
        operation: .test, derivedData: "/cache", logPath: "/log")
    model.rerunFailed(path: "/Tests.xcresult", record: record)
    await model.pending?.value
    #expect(model.status.contains("No failed tests"))
    #expect(model.records.isEmpty)
}

@Test @MainActor func cancelledResultLoadCannotReplaceNewSelection() async throws {
    let model = sampleModel()
    model.load("Loading") {
        try await Task.sleep(for: .seconds(60))
        try Task.checkCancellation()
        model.showDetail("stale")
    }
    let pending = model.pending
    model.selectRecord("new")
    await pending?.value
    #expect(!model.loading)
    #expect(model.detailText == nil)
}

@Test @MainActor func testTargetDiscoveryLeavesInputResponsiveAndCanBeCancelled() async {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(containers: [
        Container(
            kind: .project, name: "Example.xcodeproj", path: root.appendingPathComponent("Example.xcodeproj").path)
    ])
    model.scheme = "Example"
    model.testMenu()
    model.menu?.index = 1
    model.activateMenu()
    let pending = model.pending
    #expect(model.loading)
    #expect(pending != nil)
    model.cancelPending()
    await pending?.value
    #expect(!model.loading)
    #expect(model.queuedRequests.isEmpty)
}

@Test func outputStripsTerminalControlSequencesAndBoundsLines() {
    #expect(OutputFormatter.sanitize("\u{1B}[31merror\u{1B}[0m\u{7}") == "error")
    #expect(OutputFormatter.lines(String(repeating: "line\n", count: 3000)).count == 2000)
    #expect(OutputFormatter.lines(String(repeating: "x", count: 5000))[0].count == 4096)
}

@Test @MainActor func shutdownWaitsForDiscoveryAndCancelsQueuedBuilds() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = sampleModel()
    let manager = try BuildManager(store: ProjectStore(container: model.container, stateRoot: root, cacheRoot: root))
    model.manager = manager
    model.managers[model.container.path] = manager
    model.destinations = [Destination(id: "fixture", name: "Fixture")]
    model.destinationID = "fixture"
    var discoveryStopped = false
    model.discovery = Task {
        do { try await Task.sleep(for: .seconds(60)) } catch {}
        discoveryStopped = true
    }
    model.queue(.build)
    await model.shutdown()
    #expect(discoveryStopped)
    #expect(manager.records.isEmpty)
    #expect(!manager.active)
}

@Test @MainActor func legacySmallTerminalAndCenteredPickerKeepWorkspaceVisible() {
    for (width, height) in [(44, 10), (74, 23), (120, 36)] {
        let model = sampleModel()
        let layout = WorkspaceLayout(width: width, height: height, pane: 0)
        #expect(layout.sidebar + layout.outputWidth + 4 == width)
        let output = RenderOnce.render(
            WorkspaceView(model: model, live: false).frame(width: width, height: height), width: width,
            environment: ["NO_COLOR": "1"], isStdoutTTY: false)
        #expect(!output.contains("too small"))
        #expect(output.contains("Scheme"))
        #expect(output.contains("Target"))
        #expect(output.contains("[:] Actions"))
        if width == 120 {
            model.showMenu("Choose target", [MenuItem("Phone") {}])
            let picker = RenderOnce.render(
                WorkspaceView(model: model, live: false).frame(width: width, height: height), width: width,
                environment: ["NO_COLOR": "1"], isStdoutTTY: false)
            #expect(picker.contains("Choose target"))
            #expect(picker.contains("[1] Build"))
        }
    }
}

@Test @MainActor func scrollingPausesOutputUntilFollowIsRequested() {
    let model = sampleModel()
    model.showDetail((0..<100).map { "line \($0)" }.joined(separator: "\n"))
    model.follow = true
    model.outputHeight = 10
    model.move(-1)
    let paused = model.displayedText
    model.detailText = "new live data"
    #expect(model.displayedText == paused)
    model.jump(last: true)
    #expect(model.displayedText == "new live data")
}

@Test @MainActor func modeSwitchRestoresLocalDetailsAndScroll() async {
    let model = sampleModel()
    model.showDetail("Local test details", actions: [MenuItem("Activities") {}])
    model.outputOffset = 7
    model.toggleMode()
    model.showDetail("Cloud details")
    model.toggleMode()
    #expect(model.detailText == "Local test details")
    #expect(model.detailActions.first?.title == "Activities")
    #expect(model.outputOffset == 7)
    #expect(!model.follow)
    await model.shutdown()
}

@Test @MainActor func cacheClearRequiresConfirmationAndConfigRowsWrap() {
    let model = sampleModel()
    let view = WorkspaceView(model: model, live: false)
    _ = view.handle(KeyPress(.character("c")))
    #expect(model.menu?.title == "Clear build cache?")
    #expect(model.menu?.index == 0)
    _ = view.handle(KeyPress(.escape))
    model.buildRow = 0
    model.move(-1)
    #expect(model.buildRow == 2)
    model.move(1)
    #expect(model.buildRow == 0)
    #expect(model.footer(width: 44).contains("[?] Help"))
}

@Test func rawPagesCanDisplayEveryLineAndLiveLimitsAreExplicit() {
    let text = (0..<4000).map { "\($0)" }.joined(separator: "\n")
    #expect(OutputFormatter.wrappedLines(text, width: 60, limit: nil).count == 4000)
    #expect(OutputFormatter.rawWindow(text).contains("Earlier output omitted"))
    #expect(OutputFormatter.rawWindow(text).contains("3999"))
}

@Test @MainActor func quitWithActiveWorkRequiresConfirmation() {
    let model = sampleModel()
    let pending = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
    model.queuedRequests[UUID()] = pending
    defer { pending.cancel() }
    let view = WorkspaceView(model: model, live: false)
    #expect(view.handle(KeyPress(.character("q"))) == .handled)
    #expect(model.menu?.title == "Active Activities")
    #expect(model.menu?.searchable == false)
    _ = view.handle(KeyPress(.arrowDown))
    #expect(view.handle(KeyPress(.return)) == .ignored)
    #expect(model.quitRequested)
}

@Test @MainActor func targetPickerStartsAtCurrentDestination() {
    let model = sampleModel()
    model.scheme = ""
    model.destinations = [Destination(id: "one", name: "One"), Destination(id: "two", name: "Two")]
    model.destinationID = "two"
    model.buildRow = 1
    model.activate()
    #expect(model.menu?.index == 1)
    #expect(model.menu?.filtered[1].id == "two")
}

@Test @MainActor func buildOutputSnapshotUsesCompactRowsAndDiagnostics() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = sampleModel()
    let store = ProjectStore(container: model.container, stateRoot: root, cacheRoot: root)
    let destination = Destination(id: "phone", name: "iPhone 17 Pro", os: "26.0", platform: "iOS Simulator")
    var record = BuildRecord(
        id: "preview-001", container: model.container, scheme: "Example", destination: destination, operation: .build,
        derivedData: "/cache", logPath: store.logURL(id: "preview-001").path)
    record.phase = .succeeded
    record.startedAt = Date(timeIntervalSince1970: 1000)
    record.finishedAt = Date(timeIntervalSince1970: 1026)
    try store.save([record])
    model.manager = try BuildManager(store: store)
    model.destinations = [destination]
    model.destinationID = destination.id
    model.pane = 2
    var summary = BuildOutput()
    summary.append(
        Data(
            """
            [lazyxcode:step] done 8000 0 Resolve packages
            [lazyxcode:step] done 500 1 Plan build
            [lazyxcode:step] done 13000 4 Compile sources
            [lazyxcode:step] done 1000 3 Compile resources
            [lazyxcode:step] done 2000 5 Link
            [lazyxcode:step] done 1500 7 Sign
            /src/Example.swift:42:7: warning: unused value
            ** BUILD SUCCEEDED **

            """.utf8))
    model.outputSummary = summary
    let output = RenderOnce.render(
        WorkspaceView(model: model, live: false).frame(width: 120, height: 30), width: 120,
        environment: ["NO_COLOR": "1"], isStdoutTTY: false)
    #expect(output.contains("BUILD STEPS"))
    #expect(output.contains("Compile sources"))
    #expect(output.contains("13.0s"))
    #expect(output.contains("DIAGNOSTICS (1)"))
    #expect(output.contains("Example.swift:42:7"))
    #expect(!output.contains("limit reached"))
    if let directory = ProcessInfo.processInfo.environment["LAZYXCODE_SNAPSHOT_DIR"] {
        let directory = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try output.write(to: directory.appendingPathComponent("build-output.txt"), atomically: true, encoding: .utf8)
        model.showMenu("Destination", model.destinationItems())
        let picker = RenderOnce.render(
            WorkspaceView(model: model, live: false).frame(width: 120, height: 30), width: 120,
            environment: ["NO_COLOR": "1"], isStdoutTTY: false)
        try picker.write(to: directory.appendingPathComponent("target-picker.txt"), atomically: true, encoding: .utf8)
    }
}

@Test func outputWrappingUsesTerminalCellWidths() {
    #expect(OutputFormatter.wrappedLines("测试文件.swift", width: 4, limit: nil).map(\.text) == ["测试", "文件", ".swi", "ft"])
    #expect(OutputFormatter.wrappedLines("a😀bc", width: 3, limit: nil).map(\.text) == ["a😀", "bc"])
}

@Test func rawWrappingPreservesBlankRowsTabsAndSourceText() {
    let text = "abcdef\n\n\u{1B}[31ma\tb\u{1B}[0m\r\nx\u{7f}y\u{2028}z\n"
    let raw = OutputFormatter.rawWindow(text)
    #expect(raw == "abcdef\n\na\tb\nxy\nz\n")
    let rows = OutputFormatter.wrappedLines(raw, width: 3, limit: nil)
    #expect(rows.map(\.text) == ["abc", "def", "", "a  ", "  b", "xy", "z", ""])
    #expect(rows.map(\.source) == ["abcdef", "abcdef", "", "a\tb", "a\tb", "xy", "z", ""])
}

@Test func wrappedOutputKeepsTheSourceLineStyle() {
    let warning = "  warning: Build — Metadata extraction skipped, no AppIntents.framework dependency found"
    let lines = OutputFormatter.wrappedLines(warning, width: 40, limit: nil)
    #expect(lines.count == 3)
    #expect(lines.allSatisfy { outputStyle($0.source) == .warning })
}

@Test @MainActor func compactWorkspaceKeepsEveryPaneAndCloudSettingReachable() throws {
    for cloud in [false, true] {
        for (width, height) in [(44, 10), (60, 15), (80, 10), (120, 30)] {
            let model = sampleModel()
            model.cloudMode = cloud
            model.buildRow = cloud ? 2 : 1
            model.destinations = [Destination(id: "phone", name: "iPhone 17 Pro Max")]
            model.destinationID = "phone"
            for pane in 0..<3 {
                model.pane = pane
                let output = RenderOnce.render(
                    WorkspaceView(model: model, live: false).frame(width: width, height: height), width: width,
                    environment: ["NO_COLOR": "1"], isStdoutTTY: false)
                #expect(output.contains("lazyxcode"))
                #expect(output.contains("[?] Help"))
                #expect(output.contains("[i] Details"))
                let rows = output.split(separator: "\n", omittingEmptySubsequences: false)
                #expect(rows.count <= height + 1)
                if pane == 0 {
                    #expect(output.contains(cloud ? "Connection" : "iPhone 17 Pro"))
                    if !cloud && (width < 80 || height >= 16) {
                        #expect(output.contains("iPhone 17 Pro Max"))
                    }
                } else if pane == 1 {
                    #expect(output.contains(cloud ? "No Cloud runs" : "No activities yet"))
                } else {
                    #expect(output.contains(cloud ? "Press r to connect" : "Ready when you are"))
                }
                if width < 80 {
                    #expect(output.contains("[1] Build"))
                    #expect(output.contains("[2] Activity"))
                    #expect(output.contains("[3] Output"))
                    if pane == 2 { #expect(!output.contains("Scheme:")) }
                }
                if let directory = ProcessInfo.processInfo.environment["LAZYXCODE_SNAPSHOT_DIR"] {
                    let directory = URL(fileURLWithPath: directory)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try output.write(
                        to: directory.appendingPathComponent(
                            "\(cloud ? "cloud" : "local")-\(width)x\(height)-pane\(pane).txt"), atomically: true,
                        encoding: .utf8)
                }
            }
        }
    }
}

@Test @MainActor func outputViewportMatchesScrollingAtEachLayoutSize() {
    for (width, height) in [(44, 10), (60, 15), (80, 12), (120, 30)] {
        let model = sampleModel()
        model.pane = 2
        let layout = WorkspaceLayout(width: width, height: height, pane: 2)
        model.outputWidth = layout.outputWidth
        model.outputHeight = layout.outputHeight
        model.raw = true
        // Use a fixed snapshot to exercise the same wrapping and scroll calculation as live logs.
        model.pausedOutput = (0..<80).map { "row \($0) " + String(repeating: "x", count: 60) }.joined(separator: "\n")
        model.follow = false
        let lines = model.outputLines(width: layout.outputWidth)
        model.outputOffset = max(0, lines.count - layout.outputHeight)
        let output = RenderOnce.render(
            WorkspaceView(model: model, live: false).frame(width: width, height: height), width: width,
            environment: ["NO_COLOR": "1"], isStdoutTTY: false)
        #expect(output.contains("Paused"))
        #expect(output.contains("\(lines.count)/\(lines.count)"))
        #expect(output.contains("row 79"))
    }
}

@Test @MainActor func pickerShowsMatchCountsAndSelectedRowInSmallTerminal() {
    let model = sampleModel()
    model.showMenu("Scheme", (0..<20).map { MenuItem("Scheme \($0)") {} })
    model.menu?.index = 19
    let view = WorkspaceView(model: model, live: false)
    func render() -> String {
        RenderOnce.render(
            view.frame(width: 44, height: 10), width: 44,
            environment: ["NO_COLOR": "1"], isStdoutTTY: false)
    }
    #expect(render().contains("Scheme 19"))
    #expect(render().contains("20/20"))
    _ = view.handle(KeyPress(.character("z")))
    #expect(render().contains("No matches"))
    #expect(render().contains("0/0"))
    _ = view.handle(KeyPress(.backspace))
    #expect(render().contains("1/20"))
}

@Test @MainActor func buildPaneUpdatesAcrossRetainedFrames() {
    let model = sampleModel()
    let view = WorkspaceView(model: model, live: false).frame(width: 120, height: 30)
    let renderer = DefaultRenderer()
    func frame() -> String {
        renderer.render(view, proposal: .init(width: 120, height: 30)).rasterSurface.lines.joined(separator: "\n")
    }
    #expect(frame().contains("› Example"))
    for index in 0..<5 {
        model.status = "Refresh \(index)"
        _ = frame()
        model.buildRow = 1
        #expect(!frame().contains("› Example"))
        model.scheme = "Updated \(index)"
        #expect(frame().contains("Updated \(index)"))
        model.buildRow = 0
        #expect(frame().contains("› Updated \(index)"))
    }
}

@Test(arguments: [0, 1, 2]) @MainActor
func settingActionsOpenTheirPickerFromEveryPane(pane: Int) async {
    let model = sampleModel()
    model.schemes = ["Example"]
    for (action, title, row) in [
        ("Choose scheme", "Scheme", 0), ("Choose target", "Destination", 1),
        ("Choose configuration", "Configuration", 2),
    ] {
        model.pane = pane
        model.detailText = "Test results"
        model.detailActions = [MenuItem("Result action") {}]
        model.actionMenu()
        model.menu?.query = action
        model.activateMenu()
        #expect(model.menu?.title == title)
        #expect(model.pane == 0)
        #expect(model.buildRow == row)
        model.closeMenu()
        _ = WorkspaceView(model: model, live: false).handle(KeyPress(.return))
        #expect(model.menu?.title == title)
    }
    await model.shutdown()
}

@Test @MainActor func editLaunchSettingsAndRunFromBuildPane() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let store = ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    let directory = fixture.project.appendingPathComponent("App.xcodeproj/xcshareddata/xcschemes")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let scheme = directory.appendingPathComponent("App.xcscheme")
    let data = Data(
        """
        <Scheme><LaunchAction>
          <CommandLineArguments><CommandLineArgument argument="-original" isEnabled="YES"/></CommandLineArguments>
          <EnvironmentVariables><EnvironmentVariable key="MODE" value="old" isEnabled="NO"/></EnvironmentVariables>
        </LaunchAction></Scheme>
        """.utf8)
    try data.write(to: scheme)
    let client = XcodeClient(runner: fixture.xcode)
    let model = WorkspaceModel(containers: [store.container], client: client)
    let manager = try BuildManager(store: store, client: client)
    model.manager = manager
    model.scheme = "App"
    model.destinations = [Destination(id: "SIM-1", name: "Phone", platform: "iOS Simulator")]
    model.destinationID = "SIM-1"
    let view = WorkspaceView(model: model, live: false)
    func render() -> String {
        RenderOnce.render(
            view.frame(width: 110, height: 28), width: 110, environment: ["NO_COLOR": "1"], isStdoutTTY: false)
    }
    func type(_ text: String) { for character in text { _ = view.handle(KeyPress(.character(character))) } }
    func enter() { _ = view.handle(KeyPress(.return)) }
    func toggle() { _ = view.handle(KeyPress(.space)) }
    #expect(render().contains("[e] Launch settings"))
    type("e")
    try #require(render().contains("[ ] Env  MODE=old"))
    toggle()
    type("j")
    enter()
    _ = view.handle(KeyPress(.character("u"), modifiers: .ctrl))
    type("MODE=new")
    enter()
    toggle()
    type("a-debug")
    enter()
    enter()
    type("2")
    enter()
    type("eINVALID")
    enter()
    #expect(render().contains("KEY=VALUE"))
    type("=123")
    enter()
    #expect(render().contains("[x] Env  INVALID=123"))
    type("x")
    _ = view.handle(KeyPress(.escape))
    #expect(render().contains("Overrides"))
    #expect(try Data(contentsOf: scheme) == data)
    #expect(try store.launchSettings(for: "Other", client: client).rows.isEmpty)
    model.sanitizers = Sanitizers(mode: .address)
    type("r")
    for task in model.queuedRequests.values { await task.value }
    let id = try #require(model.selectedRecordID)
    await manager.wait(id)
    #expect(manager.records.first?.phase == .succeeded)
    let build = try #require(await fixture.xcode.calls.first { $0.last == "build" })
    #expect(build.contains("-enableAddressSanitizer"))
    #expect(model.sanitizers == Sanitizers())
    let launch = try #require(await fixture.xcode.calls.first { $0.contains("launch") })
    #expect(Array(launch.dropFirst(6)) == ["com.example.app", "-debug2"])
    #expect(await fixture.xcode.environments == [["SIMCTL_CHILD_MODE": "new"]])
    type("e")
    let editor = render()
    #expect(editor.contains("[ ] Arg  -original"))
    if let directory = ProcessInfo.processInfo.environment["LAZYXCODE_SNAPSHOT_DIR"] {
        let directory = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try editor.write(to: directory.appendingPathComponent("launch-settings.txt"), atomically: true, encoding: .utf8)
    }
    type("x")
    #expect(!render().contains("-original"))
    type("R")
    _ = view.handle(KeyPress(.escape))
    #expect(!render().contains("Overrides"))
    #expect(try store.launchSettings(for: "App", client: client).options.arguments == ["-original"])

    // Reset should also clear edits to rows temporarily absent from the scheme.
    type("e")
    toggle()
    _ = view.handle(KeyPress(.escape))
    try Data("<Scheme/>".utf8).write(to: scheme)
    type("eR")
    _ = view.handle(KeyPress(.escape))
    try data.write(to: scheme)
    #expect(try store.launchSettings(for: "App", client: client).options.arguments == ["-original"])

    model.openURLMenu(model.destinations[0])
    enter()
    type("example://here")
    #expect(model.textPrompt?.text == "example://here")
    #expect(model.launchForm == nil)
    _ = view.handle(KeyPress(.escape))

    model.cloudMode = true
    model.cloudPage.items = [CloudResource(.object(["id": .string("run")]))]
    let artifact = CloudResource(
        .object(["id": .string("file"), "attributes": .object(["fileName": .string("App.zip")])]))
    model.cloudDetails["run"] = CloudDetails(
        run: model.cloudPage.items[0],
        actions: [CloudActionDetails(action: CloudResource(.object([:])), artifacts: [artifact], loaded: true)])
    type("e")
    #expect(model.launchForm == nil)
    type("a")
    #expect(model.menu?.title == "Download artifact")
    #expect(model.menu?.items.first?.id == "file")
    _ = view.handle(KeyPress(.escape))
    model.cloudMode = false
    type("a")
    #expect(model.menu?.items.first?.title == "Relaunch without building")
    #expect(model.launchForm == nil)
    model.closeMenu()
}

@MainActor private func finishSanitizerActivity(_ model: WorkspaceModel) async throws {
    for request in model.queuedRequests.values { await request.value }
    let record = try #require(model.selectedRecord)
    await model.manager?.wait(record.id)
    #expect(model.selectedRecord?.phase == .succeeded)
}

@Test @MainActor func analyzingNeitherUsesNorConsumesTheSanitizerSelection() async throws {
    actor Runner: CommandRunning {
        var builds: [[String]] = []
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            if executable == "xcodebuild" { builds.append(arguments) }
            return Data()
        }
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let runner = Runner()
    let model = sampleModel()
    let store = ProjectStore(container: model.container, stateRoot: root, cacheRoot: root)
    let manager = try BuildManager(store: store, client: XcodeClient(runner: runner))
    model.manager = manager
    model.destinations = [Destination(id: "mac", name: "Mac", platform: "macOS")]
    model.destinationID = "mac"
    let view = WorkspaceView(model: model, live: false)
    model.sanitizers = Sanitizers(mode: .address)
    _ = view.handle(KeyPress(.character("z")))
    try await finishSanitizerActivity(model)
    #expect(model.selectedRecord?.operation == .analyze)
    #expect(model.selectedRecord?.sanitizers == nil)
    #expect(model.sanitizers == Sanitizers(mode: .address))
    #expect(await runner.builds.last?.last == "analyze")
    #expect(await runner.builds.last?.contains("-enableAddressSanitizer") == false)
    // The one-shot selection still applies to the next build.
    _ = view.handle(KeyPress(.character("b")))
    try await finishSanitizerActivity(model)
    #expect(model.selectedRecord?.sanitizers == Sanitizers(mode: .address))
    #expect(await runner.builds.last?.contains("-enableAddressSanitizer") == true)
    #expect(model.sanitizers == Sanitizers())
    // Pinned sanitizers stay pinned, and an analysis started from elsewhere doesn't record them either.
    model.sanitizers = Sanitizers(mode: .thread, undefinedBehavior: true)
    model.pinSanitizers = true
    _ = view.handle(KeyPress(.character("z")))
    try await finishSanitizerActivity(model)
    #expect(model.selectedRecord?.sanitizers == nil)
    #expect(model.sanitizerLabel == "Pinned TSan+UBSan")
    let id = try await manager.start(
        container: model.container, scheme: model.scheme, destination: try #require(model.destination),
        operation: .analyze, sanitizers: Sanitizers(mode: .address))
    await manager.wait(id)
    #expect(manager.records.first { $0.id == id }?.sanitizers == nil)
    #expect(await runner.builds.last?.contains("-enableAddressSanitizer") == false)
}

@Test @MainActor func sanitizerMenusShareOneShotAndPinnedSelections() async throws {
    struct Runner: CommandRunning {
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            #expect(executable == "xcodebuild")
            return Data()
        }
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = sampleModel()
    let store = ProjectStore(container: model.container, stateRoot: root, cacheRoot: root)
    let manager = try BuildManager(store: store, client: XcodeClient(runner: Runner()))
    model.manager = manager
    model.destinations = [Destination(id: "mac", name: "Mac", platform: "macOS")]
    model.destinationID = "mac"
    let view = WorkspaceView(model: model, live: false)
    func type(_ text: String) {
        for character in text { _ = view.handle(KeyPress(.character(character))) }
    }
    func choose(_ text: String) {
        type(text)
        #expect(model.menu?.filtered.count == 1)
        _ = view.handle(KeyPress(.return))
    }
    func render() -> String {
        RenderOnce.render(
            view.frame(width: 120, height: 30), width: 120,
            environment: ["NO_COLOR": "1"], isStdoutTTY: false)
    }
    type(":")
    choose("address sanitizer")
    #expect(render().contains("Next ASan"))
    choose("thread sanitizer")
    #expect(render().contains("ASan off. ASan and TSan cannot run together."))
    _ = view.handle(KeyPress(.escape))
    type("t")
    #expect(render().contains("Thread Sanitizer: on"))
    choose("undefined behavior")
    choose("address sanitizer")
    let picker = render()
    #expect(picker.contains("Thread Sanitizer: off"))
    #expect(picker.contains("Address Sanitizer: on"))
    #expect(picker.contains("Undefined Behavior Sanitizer: on"))
    if let directory = ProcessInfo.processInfo.environment["LAZYXCODE_SNAPSHOT_DIR"] {
        let url = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try picker.write(to: url.appendingPathComponent("sanitizers.txt"), atomically: true, encoding: .utf8)
    }
    choose("all tests")
    try await finishSanitizerActivity(model)
    #expect(model.sanitizers == Sanitizers())
    #expect(render().contains("ASan+UBSan Test"))
    #expect(try store.load().first?.sanitizers == Sanitizers(mode: .address, undefinedBehavior: true))
    type("b")
    try await finishSanitizerActivity(model)
    #expect(model.selectedRecord?.sanitizers == nil)
    type("t")
    choose("thread sanitizer")
    choose("pin sanitizers")
    _ = view.handle(KeyPress(.escape))
    for _ in 0..<2 {
        type("b")
        try await finishSanitizerActivity(model)
        #expect(model.selectedRecord?.sanitizers == Sanitizers(mode: .thread))
        #expect(render().contains("Pinned TSan"))
    }
    type(":")
    choose("pin sanitizers")
    _ = view.handle(KeyPress(.escape))
    type("b")
    try await finishSanitizerActivity(model)
    #expect(model.sanitizerLabel.isEmpty)
    #expect(!sampleModel().pinSanitizers)

    type("t")
    choose("mode")
    choose("until")
    choose("relaunch")
    choose("address sanitizer")
    choose("all tests")
    try await finishSanitizerActivity(model)
    #expect(model.selectedRecord?.repetition == TestRepetition(.untilFailure, relaunch: true))
    #expect(model.selectedRecord?.sanitizers == Sanitizers(mode: .address))
}

@Test @MainActor func sanitizerSelectionSurvivesARejectedBuildAndStaleTestPicker() async throws {
    struct BusyRunner: CommandRunning {
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            try await Task.sleep(for: .seconds(60))
            return Data()
        }
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = sampleModel()
    let store = ProjectStore(container: model.container, stateRoot: root, cacheRoot: root)
    let manager = try BuildManager(store: store, client: XcodeClient(runner: BusyRunner()))
    model.manager = manager
    let destination = Destination(id: "mac", name: "Mac", platform: "macOS")
    model.destinations = [destination]
    model.destinationID = destination.id
    model.testMenu()
    model.destinationID = "changed"
    try #require(model.menu?.items.first { $0.id == "Address Sanitizer" }).action()
    #expect(model.menu == nil)
    #expect(model.status.contains("destination changed"))
    model.destinationID = destination.id
    _ = try await manager.start(
        container: model.container, scheme: model.scheme, destination: destination, operation: .build)
    model.sanitizers = Sanitizers(mode: .address)
    model.queue(.build)
    for request in model.queuedRequests.values { await request.value }
    #expect(model.status.contains("already using"))
    #expect(model.sanitizers == Sanitizers(mode: .address))
    model.queue(.build)
    model.sanitizers = Sanitizers(mode: .thread)
    for request in model.queuedRequests.values { await request.value }
    #expect(model.sanitizers == Sanitizers(mode: .thread))
    await manager.shutdown()
}

@Test(arguments: [
    (Sanitizers(mode: .address, undefinedBehavior: true), Sanitizers()),
    (Sanitizers(mode: .thread), Sanitizers(mode: .address)),
    (Sanitizers(), Sanitizers(mode: .address)),
])
@MainActor func sanitizerRerunFailedTestsUsesRecordedFlags(original: Sanitizers, next: Sanitizers) async throws {
    actor Runner: CommandRunning {
        var attempts: [[String]] = []
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            if executable == "xcrun" {
                return Data(
                    #"{"testNodes":[{"nodeType":"Test Case","nodeIdentifier":"AppTests/Suite/testA()","result":"Failed"}]}"#
                        .utf8)
            }
            #expect(executable == "xcodebuild")
            attempts.append(arguments)
            if attempts.count == 1 { throw AppError("Test failed") }
            return Data()
        }
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let runner = Runner()
    let client = XcodeClient(runner: runner)
    let container = Container(kind: .project, name: "App", path: root.appendingPathComponent("App.xcodeproj").path)
    let store = ProjectStore(container: container, stateRoot: root, cacheRoot: root)
    let model = WorkspaceModel(containers: [container], client: client)
    let manager = try BuildManager(store: store, client: client)
    model.manager = manager
    model.scheme = "App"
    model.destinations = [Destination(id: "mac", name: "Mac", platform: "macOS")]
    model.destinationID = "mac"
    model.sanitizers = original
    model.queue(.test)
    for request in model.queuedRequests.values { await request.value }
    let id = try #require(model.selectedRecordID)
    await manager.wait(id)
    let failed = try #require(try store.records().first)
    #expect(failed.phase == .testFailed)
    #expect((failed.sanitizers ?? Sanitizers()) == original)
    #expect(model.sanitizers == Sanitizers())

    model.sanitizers = next
    model.resultMenu(path: try #require(failed.resultBundlePath), record: failed)
    model.menu?.query = "Rerun failed tests"
    model.activateMenu()
    await model.pending?.value
    try await finishSanitizerActivity(model)
    let attempts = await runner.attempts
    try #require(attempts.count == 2)
    #expect(attempts[1].contains("-only-testing:AppTests/Suite/testA()"))
    #expect(attempts[1].filter { $0.contains("Sanitizer") } == attempts[0].filter { $0.contains("Sanitizer") })
    #expect(model.selectedRecord?.sanitizers == failed.sanitizers)
    #expect(model.sanitizers == next)
}
