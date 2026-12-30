import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode

private actor DiscoveryRunner: CommandRunning {
    var destinationCalls = 0
    var schemeCalls = 0
    let fail: Bool
    let holdSchemes: Bool
    private var released = false
    private var schemeReleases: [CheckedContinuation<Void, Never>] = []
    init(fail: Bool = false, holdSchemes: Bool = false) {
        self.fail = fail
        self.holdSchemes = holdSchemes
    }
    func releaseSchemes() {
        released = true
        for release in schemeReleases { release.resume() }
        schemeReleases = []
    }
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        if fail { throw AppError("Discovery unavailable") }
        if executable == "xcrun" { return Data(#"{"devices":{}}"#.utf8) }
        if arguments.contains("-list") {
            schemeCalls += 1
            if holdSchemes && !released {
                await withCheckedContinuation { schemeReleases.append($0) }
            }
            return Data(#"{"project":{"schemes":["App","New"]}}"#.utf8)
        }
        destinationCalls += 1
        return Data("Available destinations for the scheme:\n  { platform:macOS, id:live, name:My Mac }".utf8)
    }
}

/// When these tests happen. The model's clock stands still here, so destinations stay fresh however long a busy machine
/// takes to run a test, and expire only when the test says so.
private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

/// Saves the model's preferences, such as the scheme chosen for /DiscoveryTestApp, to a temporary folder, not the
/// user's, and stops its destination clock at `now`.
@MainActor private func isolated(_ model: WorkspaceModel) -> WorkspaceModel {
    model.preferencesRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
        "lazyxcode-discovery-tests/\(UUID().uuidString)")
    model.destinationClock = { now }
    return model
}

@Test(arguments: [0, 3]) @MainActor
func cachedDiscoveryAppearsImmediatelyThenRefreshesAndPickerReusesResults(daysOld: Int) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let container = Container(kind: .project, name: "App", path: root.appendingPathComponent("App.xcodeproj").path)
    let store = ProjectStore(container: container, stateRoot: root, cacheRoot: root)
    let cache = DiscoveryCache(store: store)
    cache.saveSchemes(["App"])
    cache.saveDestinations([Destination(id: "cached", name: "Cached Mac", platform: "macOS")], scheme: "App")
    if daysOld > 0 {
        let directory = store.cache.appendingPathComponent("discovery")
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            json["savedAt"] = Date().addingTimeInterval(-Double(daysOld) * 86_400).ISO8601Format()
            try JSONSerialization.data(withJSONObject: json).write(to: file)
        }
    }
    let runner = DiscoveryRunner()
    let model = isolated(WorkspaceModel(containers: [container], client: XcodeClient(runner: runner)))
    model.manager = try BuildManager(store: store)

    model.reload(useCache: true)
    #expect(model.schemes == ["App"])
    #expect(model.scheme == "App")
    #expect(model.destination?.id == "cached")
    model.testMenu()
    #expect(model.menu?.title == "Run tests")
    model.closeMenu()
    model.activate()
    #expect(model.menu?.filtered.map(\.id) == ["App"])
    await model.discovery?.value
    await model.destinationRefresh?.value
    #expect(model.schemes == ["App", "New"])
    #expect(model.menu?.filtered.map(\.id) == ["App", "New"])
    model.closeMenu()
    #expect(model.destination?.id == "live")
    #expect(cache.destinations(scheme: "App")?.map(\.id) == ["live"])
    #expect(await runner.destinationCalls == 1)

    model.buildRow = 1
    model.activate()
    #expect(model.destinationRefresh == nil)
    #expect(await runner.destinationCalls == 1)
    model.closeMenu()
    model.reload()
    await model.discovery?.value
    await model.destinationRefresh?.value
    #expect(await runner.destinationCalls == 2)
    #expect(await runner.schemeCalls == 2)

    model.lastDestinationRefresh = now.addingTimeInterval(-16)
    model.refreshDestinations()
    await model.destinationRefresh?.value
    #expect(await runner.destinationCalls == 3)
    await model.shutdown()
}

@Test @MainActor func coldDiscoveryRetainsRememberedDestinationUntilLiveResultsArrive() async throws {
    let runner = DiscoveryRunner()
    let model = isolated(
        WorkspaceModel(
            containers: [Container(kind: .project, name: "App", path: "/DiscoveryTestApp")],
            client: XcodeClient(runner: runner)))
    model.preferences.simulators[model.container.path + "\0App"] = "live"
    model.reload()
    await model.discovery?.value
    await model.destinationRefresh?.value
    #expect(model.scheme == "App")
    #expect(model.destinationID == "live")
    #expect(await runner.destinationCalls == 1)
    await model.shutdown()
}

@Test(arguments: ["App", "Removed"]) @MainActor
func coldStartupShowsLocalSchemesAndStartsDestinationsBeforeXcodeListsSchemes(local: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("App.xcodeproj")
    let directory = project.appendingPathComponent("xcshareddata/xcschemes")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data("<Scheme version=\"1.3\"/>".utf8).write(to: directory.appendingPathComponent(local + ".xcscheme"))
    let runner = DiscoveryRunner(holdSchemes: true)
    let model = isolated(
        WorkspaceModel(
            containers: [Container(kind: .project, name: "App", path: project.path)],
            client: XcodeClient(runner: runner)))
    model.reload(useCache: true)
    #expect(model.schemes == [local])
    #expect(model.scheme == local)
    #expect(model.destinationRefresh != nil)
    await model.destinationRefresh?.value
    #expect(model.destination?.id == "live")
    await runner.releaseSchemes()
    await model.discovery?.value
    await model.destinationRefresh?.value
    #expect(model.schemes == ["App", "New"])
    #expect(model.scheme == "App")
    #expect(await runner.destinationCalls == (local == "App" ? 1 : 2))
    await model.shutdown()
}

@Test @MainActor func automaticAppSchemeStartsDestinationsBeforeXcodeListsSchemes() async throws {
    let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".xcodeproj")
    defer { try? FileManager.default.removeItem(at: project) }
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try Data(
        """
        { objects = {
            A = { isa = PBXNativeTarget; name = App; productType = "com.apple.product-type.application"; };
            B = { isa = PBXNativeTarget; name = ATests; productType = "com.apple.product-type.bundle.unit-test"; };
        }; }
        """.utf8
    ).write(to: project.appendingPathComponent("project.pbxproj"))
    let runner = DiscoveryRunner(holdSchemes: true)
    let model = isolated(
        WorkspaceModel(
            containers: [Container(kind: .project, name: "Example", path: project.path)],
            client: XcodeClient(runner: runner)))
    model.reload(useCache: true)
    #expect(model.schemes == ["App"])
    #expect(model.destinationRefresh != nil)
    await model.destinationRefresh?.value
    #expect(model.destination?.id == "live")
    await runner.releaseSchemes()
    await model.discovery?.value
    await model.destinationRefresh?.value
    #expect(model.schemes == ["App", "New"])
    #expect(await runner.destinationCalls == 1)
    await model.shutdown()
}

@Test @MainActor func applicationStartsDiscoveryBeforeRenderingFirstFrame() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("App.xcodeproj")
    let directory = project.appendingPathComponent("xcshareddata/xcschemes")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data("<Scheme version=\"1.3\"/>".utf8).write(to: directory.appendingPathComponent("FirstFrame.xcscheme"))
    let runner = DiscoveryRunner(holdSchemes: true)
    let container = Container(kind: .project, name: "App", path: project.path)
    let model = isolated(WorkspaceModel(containers: [container], client: XcodeClient(runner: runner)))
    model.managers[project.path] = try BuildManager(
        store: ProjectStore(container: container, stateRoot: root, cacheRoot: root))
    _ = TerminalApplication(model: model)
    #expect(model.discovery != nil)
    #expect(model.destinationRefresh != nil)
    let frame = RenderOnce.render(
        WorkspaceView(model: model, live: false).frame(width: 120, height: 30), width: 120,
        environment: ["NO_COLOR": "1"], isStdoutTTY: false)
    #expect(frame.contains("FirstFrame"))
    await model.destinationRefresh?.value
    await runner.releaseSchemes()
    await model.discovery?.value
    await model.destinationRefresh?.value
    await model.shutdown()
}

@Test @MainActor func failedBackgroundDiscoveryPreservesCachedChoices() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let container = Container(kind: .project, name: "App", path: root.appendingPathComponent("App.xcodeproj").path)
    let store = ProjectStore(container: container, stateRoot: root, cacheRoot: root)
    let cache = DiscoveryCache(store: store)
    cache.saveSchemes(["App"])
    cache.saveDestinations([Destination(id: "cached", name: "My Mac", platform: "macOS")], scheme: "App")
    let model = isolated(
        WorkspaceModel(containers: [container], client: XcodeClient(runner: DiscoveryRunner(fail: true))))
    model.manager = try BuildManager(store: store)
    model.reload(useCache: true)
    await model.discovery?.value
    await model.destinationRefresh?.value
    #expect(model.schemes == ["App"])
    #expect(model.destination?.id == "cached")
    #expect(model.status.contains("Discovery unavailable"))
    #expect(cache.destinations(scheme: "App")?.map(\.id) == ["cached"])
    await model.shutdown()
}

@Test @MainActor func localSchemesPreserveRememberedAutomaticSchemeWhileXcodeValidatesIt() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("App.xcodeproj")
    let directory = project.appendingPathComponent("xcshareddata/xcschemes")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data("<Scheme version=\"1.3\"/>".utf8).write(to: directory.appendingPathComponent("App.xcscheme"))
    let runner = DiscoveryRunner(holdSchemes: true)
    let model = isolated(
        WorkspaceModel(
            containers: [Container(kind: .project, name: "App", path: project.path)],
            client: XcodeClient(runner: runner)))
    model.preferences.schemes[project.path] = "New"
    model.reload(useCache: true)
    #expect(model.scheme == "New")
    await model.destinationRefresh?.value
    await runner.releaseSchemes()
    await model.discovery?.value
    await model.destinationRefresh?.value
    #expect(model.schemes == ["App", "New"])
    #expect(model.scheme == "New")
    #expect(await runner.destinationCalls == 1)
    await model.shutdown()
}

@Test(arguments: ["App", "Removed"]) @MainActor
func rememberedSchemeStartsDestinationsBeforeSchemeListFinishes(remembered: String) async {
    let runner = DiscoveryRunner(holdSchemes: true)
    let model = isolated(
        WorkspaceModel(
            containers: [Container(kind: .project, name: "App", path: "/DiscoveryTestApp")],
            client: XcodeClient(runner: runner)))
    model.preferences.schemes[model.container.path] = remembered
    model.preferences.simulators[model.container.path + "\0" + remembered] = "live"
    model.reload(useCache: true)
    #expect(model.destinationRefresh != nil)
    await model.destinationRefresh?.value
    #expect(model.destination?.id == "live")
    #expect(model.schemes.isEmpty)
    #expect(model.status == "Loading schemes...")
    await runner.releaseSchemes()
    await model.discovery?.value
    await model.destinationRefresh?.value
    #expect(model.scheme == "App")
    #expect(await runner.destinationCalls == (remembered == "App" ? 1 : 2))
    await model.shutdown()
}

@Test(arguments: [false, true]) @MainActor
func discoveryShowsBrailleSpinnerUntilSuccessOrFailure(fail: Bool) async {
    let model = isolated(
        WorkspaceModel(
            containers: [Container(kind: .project, name: "App", path: "/DiscoveryTestApp")],
            client: XcodeClient(runner: DiscoveryRunner(fail: fail))))
    func render() -> String {
        RenderOnce.render(
            WorkspaceView(model: model, live: false).frame(width: 80, height: 20), width: 80,
            environment: ["NO_COLOR": "1", "LANG": "en_US.UTF-8"], isStdoutTTY: false)
    }
    model.reload()
    #expect(render().contains("⠷"))
    #expect(render().contains("Loading"))
    model.activate()
    #expect(render().contains("Loading schemes"))
    #expect(!render().contains("No matches"))
    await model.discovery?.value
    await model.destinationRefresh?.value
    #expect(!render().contains("⠷"))
    model.closeMenu()
    model.chooseScheme("New")
    #expect(render().contains("⠷"))
    #expect(render().contains("Loading destinations"))
    await model.destinationRefresh?.value
    #expect(!render().contains("⠷"))
    #expect(model.status == (fail ? "Destination refresh failed: Discovery unavailable" : "Ready"))
    await model.shutdown()
}

@Test(arguments: [false, true]) @MainActor
func lookupsThatFinishInCloudModeLeaveItsStatusLineAlone(fail: Bool) async {
    let model = isolated(
        WorkspaceModel(
            containers: [Container(kind: .project, name: "App", path: "/DiscoveryTestApp")],
            client: XcodeClient(runner: DiscoveryRunner(fail: fail))))
    model.chooseScheme("New")
    model.cloudMode = true
    await model.destinationRefresh?.value
    #expect(model.status == (fail ? "Destination refresh failed: Discovery unavailable" : "Ready"))
    #expect(model.cloudNotice == nil)
    await model.shutdown()
}

@Test @MainActor func reselectingCurrentSchemeReusesFreshDestinations() async {
    let runner = DiscoveryRunner()
    let model = isolated(
        WorkspaceModel(
            containers: [Container(kind: .project, name: "App", path: "/DiscoveryTestApp")],
            client: XcodeClient(runner: runner)))
    model.chooseScheme("App")
    await model.destinationRefresh?.value
    model.chooseScheme("App")
    #expect(model.destination?.id == "live")
    #expect(model.destinationRefresh == nil)
    await model.destinationRefresh?.value
    #expect(await runner.destinationCalls == 1)
    await model.shutdown()
}

@Test(arguments: [false, true]) @MainActor
func switchingBackToSchemeReusesItsRecentDestinationsUntilExpiredOrReloaded(expired: Bool) async {
    let runner = DiscoveryRunner()
    let model = isolated(
        WorkspaceModel(
            containers: [Container(kind: .project, name: "App", path: "/DiscoveryTestApp")],
            client: XcodeClient(runner: runner)))
    model.chooseScheme("App")
    await model.destinationRefresh?.value
    model.chooseScheme("New")
    await model.destinationRefresh?.value
    if expired { model.recentDestinations["App"]?.refreshedAt = now.addingTimeInterval(-16) }
    model.chooseScheme("App")
    #expect(model.destination?.id == "live")
    #expect((model.destinationRefresh != nil) == expired)
    await model.destinationRefresh?.value
    #expect(await runner.destinationCalls == (expired ? 3 : 2))
    model.reload()
    await model.discovery?.value
    await model.destinationRefresh?.value
    #expect(await runner.destinationCalls == (expired ? 4 : 3))
    model.chooseScheme("New")
    #expect(model.destinationRefresh != nil)
    await model.destinationRefresh?.value
    #expect(await runner.destinationCalls == (expired ? 5 : 4))
    await model.shutdown()
}

@Test @MainActor func discoveryCancellationClearsBothLoadingIndicators() async {
    struct WaitingRunner: CommandRunning {
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            try await Task.sleep(for: .seconds(60))
            return Data()
        }
    }
    let model = isolated(
        WorkspaceModel(
            containers: [Container(kind: .project, name: "App", path: "/DiscoveryTestApp")],
            client: XcodeClient(runner: WaitingRunner())))
    model.preferences.schemes[model.container.path] = "App"
    model.reload()
    #expect(model.discovery != nil)
    #expect(model.destinationRefresh != nil)
    await model.shutdown()
    #expect(model.discoveryStatus == nil)
}

@Test(arguments: [false, true], [false, true]) @MainActor
func emptyOrFailedStartupRetriesAutomaticallyOrWhenOpeningTarget(failure: Bool, openPicker: Bool) async throws {
    actor Runner: CommandRunning {
        let failure: Bool
        var calls = 0
        init(failure: Bool) { self.failure = failure }
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            if executable == "xcrun" { return Data(#"{"devices":{}}"#.utf8) }
            if arguments.contains("-list") { return Data(#"{"project":{"schemes":["App"]}}"#.utf8) }
            calls += 1
            if calls == 1 {
                if failure { throw AppError("Still starting") }
                return Data("Available destinations for the scheme:".utf8)
            }
            return Data("Available destinations for the scheme:\n  { platform:macOS, id:live, name:My Mac }".utf8)
        }
    }
    for cached in [false, true] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let container = Container(kind: .project, name: "App", path: root.appendingPathComponent("App.xcodeproj").path)
        let runner = Runner(failure: failure)
        let model = isolated(WorkspaceModel(containers: [container], client: XcodeClient(runner: runner)))
        if cached {
            let store = ProjectStore(container: container, stateRoot: root, cacheRoot: root)
            model.manager = try BuildManager(store: store)
            let cache = DiscoveryCache(store: store)
            cache.saveSchemes(["App"])
            cache.saveDestinations([Destination(id: "cached", name: "Cached Mac", platform: "macOS")], scheme: "App")
        }
        model.reload(useCache: true)
        await model.discovery?.value
        await model.destinationRefresh?.value
        #expect(model.destination?.id == (cached ? "cached" : nil))
        if openPicker {
            model.openBuildSetting(1)
        } else {
            model.lastDestinationRefresh = Date().addingTimeInterval(-3)
            model.tick()
        }
        await model.destinationRefresh?.value
        if openPicker { #expect(model.menu?.filtered.map(\.id) == ["live"]) }
        #expect(model.destination?.id == "live")
        #expect(model.status == "Ready")
        await model.shutdown()
    }
}

@Test(arguments: [false, true]) @MainActor
func staleDiscoveryDoesNotOverrideRememberedChoices(selectPhone: Bool) async throws {
    struct Runner: CommandRunning {
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            if arguments.contains("-list") { return Data(#"{"project":{"schemes":["App","New"]}}"#.utf8) }
            if executable == "xcrun" {
                return Data(#"{"devices":{"iOS":[{"udid":"sim","isAvailable":true}]}}"#.utf8)
            }
            return Data(
                """
                Available destinations for the scheme:
                  { platform:iOS, id:phone, name:Phone }
                  { platform:iOS Simulator, id:sim, name:Simulator }
                """.utf8)
        }
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let container = Container(kind: .project, name: "App", path: root.appendingPathComponent("App.xcodeproj").path)
    let store = ProjectStore(container: container, stateRoot: root, cacheRoot: root)
    let cache = DiscoveryCache(store: store)
    cache.saveSchemes(["App"])
    cache.saveDestinations([Destination(id: "phone", name: "Phone", platform: "iOS", physical: true)], scheme: "New")
    let model = isolated(WorkspaceModel(containers: [container], client: XcodeClient(runner: Runner())))
    model.manager = try BuildManager(store: store)
    model.preferences.schemes[container.path] = "New"
    model.preferences.simulators[container.path + "\0New"] = "sim"

    model.reload(useCache: true)
    #expect(model.scheme == "New")
    #expect(model.destination == nil)
    if selectPhone {
        model.openBuildSetting(1)
        model.activateMenu()
    }
    await model.discovery?.value
    await model.destinationRefresh?.value
    #expect(model.scheme == "New")
    #expect(model.destination?.id == (selectPhone ? "phone" : "sim"))
    await model.shutdown()
}

@Test @MainActor func testMenuRejectsReplacedDestination() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let container = Container(kind: .project, name: "App", path: root.appendingPathComponent("App.xcodeproj").path)
    let store = ProjectStore(container: container, stateRoot: root, cacheRoot: root)
    let cache = DiscoveryCache(store: store)
    cache.saveSchemes(["App"])
    cache.saveDestinations([Destination(id: "cached", name: "Cached Mac", platform: "macOS")], scheme: "App")
    let model = isolated(WorkspaceModel(containers: [container], client: XcodeClient(runner: DiscoveryRunner())))
    model.manager = try BuildManager(store: store)
    model.reload(useCache: true)
    model.testMenu()
    await model.discovery?.value
    await model.destinationRefresh?.value
    #expect(model.destination?.id == "live")
    model.activateMenu()
    #expect(model.queuedRequests.isEmpty)
    #expect(model.status.contains("changed"))
    await model.shutdown()
}

@Test @MainActor func testTargetLookupRejectsReplacedScheme() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("App.xcodeproj")
    let directory = project.appendingPathComponent("xcshareddata/xcschemes")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let xml = """
        <Scheme><TestAction><Testables><TestableReference>
        <BuildableReference BlueprintName="AppTests"/>
        </TestableReference></Testables></TestAction></Scheme>
        """
    try Data(xml.utf8).write(to: directory.appendingPathComponent("App.xcscheme"))
    let container = Container(kind: .project, name: "App", path: project.path)
    let model = isolated(WorkspaceModel(containers: [container]))
    model.scheme = "App"
    model.testMenu()
    model.menu?.index = 1
    model.activateMenu()
    model.scheme = "New"
    await model.pending?.value
    #expect(model.status.contains("changed"))
    #expect(model.menu == nil)
    await model.shutdown()
}

@Test @MainActor func slowDiscoverySaysWhatItMayBeWaitingFor() async {
    let runner = DiscoveryRunner(holdSchemes: true)
    let model = isolated(
        WorkspaceModel(
            containers: [Container(kind: .project, name: "App", path: "/DiscoveryTestApp")],
            client: XcodeClient(runner: runner)))
    model.gitSignInIsWaiting = { false }
    model.reload()
    while await runner.schemeCalls == 0 { await Task.yield() }
    model.explainSlowDiscovery(now: now)
    model.explainSlowDiscovery(now: now.addingTimeInterval(14))
    #expect(model.discoveryDelay == nil)
    model.explainSlowDiscovery(now: now.addingTimeInterval(16))
    #expect(model.status.hasPrefix("Loading schemes... 15s · Xcode is waiting on packages"))
    model.gitSignInIsWaiting = { true }
    model.explainSlowDiscovery(now: now.addingTimeInterval(21))
    #expect(model.status.hasPrefix("Loading schemes... 20s · Git may need a keychain prompt"))

    // New queries start their own count.
    let restarts: [@MainActor () -> Void] = [{ model.reload() }, { model.chooseScheme("New") }]
    for (index, restart) in restarts.enumerated() {
        let start = now.addingTimeInterval(Double(100 * (index + 1)))
        model.explainSlowDiscovery(now: start)
        #expect(model.discoveryDelay != nil)
        restart()
        #expect(model.discoveryDelay == nil)
        model.explainSlowDiscovery(now: start)
        model.explainSlowDiscovery(now: start.addingTimeInterval(14))
        #expect(model.discoveryDelay == nil)
    }

    await runner.releaseSchemes()
    await model.discovery?.value
    await model.destinationRefresh?.value
    model.explainSlowDiscovery(now: now.addingTimeInterval(30))
    #expect(model.discoveryDelay == nil)
    #expect(model.status == "Ready")
    await model.shutdown()
}

@Test @MainActor func aTerminationSignalStopsQueriesRetriesAndRedrawing() async {
    let runner = DiscoveryRunner(fail: true)
    let model = isolated(
        WorkspaceModel(
            containers: [Container(kind: .project, name: "App", path: "/DiscoveryTestApp")],
            client: XcodeClient(runner: runner)))
    model.chooseScheme("App")
    let refresh = model.destinationRefresh
    model.stopUpdating()
    await refresh?.value
    // A query stopped by the signal must not be retried, and the clock must not redraw the window.
    model.retryInitialDestinations = true
    model.lastDestinationRefresh = .distantPast
    let clock = model.clock
    model.clock = clock.addingTimeInterval(-60)
    model.tick()
    #expect(model.destinationRefresh == nil)
    #expect(model.clock == clock.addingTimeInterval(-60))
    let screen = RenderOnce.render(WorkspaceView(model: model, live: false).frame(width: 110, height: 28), width: 110)
    #expect(screen.contains("Stopping..."))
    #expect(!screen.contains("[1] Build"))
    await model.shutdown()
}

/// Lists a connected phone, which sorts before simulators, with or without a simulator.
private struct PhoneRunner: CommandRunning {
    let simulator: Bool
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        if arguments.first == "devicectl" { throw AppError("No devices") }
        if executable == "xcrun" {
            let device = #"{"udid":"SIM","isAvailable":true,"state":"Shutdown"}"#
            return Data(#"{"devices":{"iOS":[\#(simulator ? device : "")]}}"#.utf8)
        }
        if arguments.contains("-list") { return Data(#"{"project":{"schemes":["App"]}}"#.utf8) }
        return Data(
            """
            Available destinations for the scheme:
              { platform:iOS, arch:arm64, id:PHONE, name:Phone }
              { platform:iOS Simulator, id:\(simulator ? "SIM" : "placeholder:placeholder"), OS:27.3, name:iPhone }
            """.utf8)
    }
}

@Test(
    arguments: [
        (true, nil, "SIM"), (true, "GONE", "SIM"), (true, "PHONE", "PHONE"), (false, nil, nil), (false, "GONE", nil),
        (false, "PHONE", "PHONE"),
    ] as [(Bool, String?, String?)]) @MainActor
func physicalDeviceIsTheTargetOnlyWhenChosen(simulator: Bool, saved: String?, expected: String?) async throws {
    let model = isolated(
        WorkspaceModel(
            containers: [Container(kind: .project, name: "App", path: "/DiscoveryTestApp")],
            client: XcodeClient(runner: PhoneRunner(simulator: simulator))))
    model.preferences.simulators[model.container.path + "\0App"] = saved
    model.reload()
    await model.discovery?.value
    await model.destinationRefresh?.value
    #expect(model.destinations.contains { $0.id == "PHONE" })
    #expect(model.destination?.id == expected)
    // Choosing the scheme again starts from the destinations just found.
    model.scheme = ""
    model.chooseScheme("App")
    #expect(model.destination?.id == expected)
    await model.shutdown()
}
