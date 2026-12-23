import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Synchronization
import Testing

@testable import LazyXcode

/// Builds and apps that run until cancelled. While stops are held, a cancelled build or app keeps going until the test
/// releases it, like xcodebuild cleaning up after SIGTERM. Ignores nothing for `git check-ignore`.
private actor SlowXcode: CommandRunning {
    var builds: [[String]] = []
    /// Builds finish at once instead, so a run reaches its app.
    var quickBuilds = false
    var holdStops = false
    var gates: [CheckedContinuation<Void, Never>] = []
    var stopping: Int { gates.count }
    /// Package resolution waits until `releasePackages()`, and isn't stopped by cancellation.
    var packageGates: [CheckedContinuation<Void, Never>] = []
    var resolving: Int { packageGates.count }
    func releasePackages() {
        for gate in packageGates { gate.resume() }
        packageGates = []
    }
    func holdStopping() { holdStops = true }
    func finishBuildsAtOnce() { quickBuilds = true }
    func releaseStops() {
        holdStops = false
        for gate in gates { gate.resume() }
        gates = []
    }
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        switch executable {
        case "/bin/sh": throw AppError("git exited 1")
        case "xcode-select": return Data("/nonexistent/Xcode.app/Contents/Developer\n".utf8)
        case "xcodebuild" where arguments.contains("-showBuildSettings"):
            return Data(
                #"[{"buildSettings":{"WRAPPER_EXTENSION":"app","PRODUCT_BUNDLE_IDENTIFIER":"com.example.app","FULL_PRODUCT_NAME":"App.app","TARGET_BUILD_DIR":"/build"}}]"#
                    .utf8)
        case "xcodebuild" where arguments.contains("-resolvePackageDependencies"):
            await withCheckedContinuation { packageGates.append($0) }
            return Data()
        case "xcodebuild" where arguments.last == "build" || arguments.last == "test":
            builds.append(arguments)
            output?(Data("SwiftCompile normal arm64 /src/App.swift\n".utf8))
            if quickBuilds { return Data() }
        case "xcrun" where arguments.starts(with: ["simctl", "launch"]): break
        default: return Data()
        }
        do { try await Task.sleep(for: .seconds(60)) } catch {
            if holdStops { await withCheckedContinuation { gates.append($0) } }
            throw CancellationError()
        }
        return Data()
    }
}

/// A project in a temporary directory, with a model whose file events the test sends.
@MainActor private struct WatchFixture {
    let root: URL
    let project: URL
    let model: WorkspaceModel
    let xcode: SlowXcode
    let events: AsyncStream<[String]>.Continuation
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("App")
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true)
        // Discovered as lazyxcode does, so the path resolves /var to /private/var as FSEvents reports it.
        let container = try #require(try Container.discover(in: directory).first)
        project = URL(fileURLWithPath: container.path).deletingLastPathComponent()
        xcode = SlowXcode()
        let state = root.appendingPathComponent("state")
        let store = ProjectStore(
            container: container, stateRoot: state, cacheRoot: root.appendingPathComponent("cache"))
        model = WorkspaceModel(containers: [container], client: XcodeClient(runner: xcode))
        model.preferencesRoot = state
        let manager = try BuildManager(store: store, client: model.client)
        model.manager = manager
        model.managers[container.path] = manager
        model.scheme = "App"
        model.destinations = [Destination(id: "phone", name: "Phone", platform: "iOS Simulator")]
        model.destinationID = "phone"
        model.status = "Ready"
        model.watchDebounce = .milliseconds(20)
        let (stream, events) = AsyncStream.makeStream(of: [String].self)
        self.events = events
        model.fileEvents = { _ in stream }
    }
    /// One batch of file events, as FSEvents delivers changes made together.
    func save(_ relative: String...) { events.yield(relative.map { project.appendingPathComponent($0).path }) }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func preferences() throws -> Preferences { try Preferences.load(root: root.appendingPathComponent("state")) }
}

/// Waits by counting polls rather than wall time, like `pollUntil`, since the model works on the main actor too.
@MainActor private func waitUntil(_ condition: () -> Bool) async throws { try await pollUntil(condition) }

/// Like `waitUntil`, for a condition that asks an actor, such as the builds `xcodebuild` has started. A record says
/// `building` slightly before its build starts.
@MainActor private func waitUntilAsync(_ condition: () async -> Bool) async throws {
    var remaining = 3000
    while await !condition() && remaining > 0 {
        remaining -= 1
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await condition())
}

/// Waits until a cancelled build or app is held from stopping.
@MainActor private func waitUntilStopping(_ xcode: SlowXcode) async throws {
    var stopping = await xcode.stopping
    var remaining = 3000
    while stopping == 0 && remaining > 0 {
        remaining -= 1
        try await Task.sleep(for: .milliseconds(10))
        stopping = await xcode.stopping
    }
    #expect(stopping == 1)
}

@MainActor private func render(_ model: WorkspaceModel) -> String {
    RenderOnce.render(
        WorkspaceView(model: model, live: false).frame(width: 110, height: 28), width: 110,
        environment: ["NO_COLOR": "1"], isStdoutTTY: false)
}

@Test @MainActor func watchIsOffByDefaultAndTheBuildPaneShowsTheChosenAction() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let model = fixture.model
    #expect(model.watchMode == .off)
    #expect(!render(model).contains("Watch:"))
    // Off: a saved file starts nothing.
    model.startWatching()
    #expect(model.watchTask == nil)
    let view = WorkspaceView(model: model, live: false)
    #expect(view.handle(KeyPress(.character("w"))) == .handled)
    #expect(model.menu?.title == "Watch files")
    #expect(model.menu?.items.map(\.title) == ["Off", "Build", "Build and run", "Test: All tests"])
    #expect(model.menu?.filtered[model.menu?.index ?? 0].id == "off")
    _ = view.handle(KeyPress(.arrowDown))
    _ = view.handle(KeyPress(.return))
    #expect(model.watchMode == .build)
    #expect(model.status == "Watching for changes: build after each save")
    // Plain-text rendering replaces the title's "·" with "?".
    #expect(render(model).contains("[1] Build ? Watch: Build"))
    // Saved per project.
    #expect(try fixture.preferences().watch == [model.container.path: "build"])

    _ = view.handle(KeyPress(.character("w")))
    #expect(model.menu?.filtered[model.menu?.index ?? 0].id == "build")
    model.setWatchMode(.off)
    #expect(model.watchTask == nil)
    #expect(!render(model).contains("Watch:"))
    #expect(try fixture.preferences().watch.isEmpty)
    await model.shutdown()
}

@Test @MainActor func savingAFileStartsTheWatchedActionOnce() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let model = fixture.model
    model.setWatchMode(.build)
    // Changes in build output and version control start nothing.
    fixture.save(".git/index")
    fixture.save("DerivedData/App/Build.o")
    try await Task.sleep(for: .milliseconds(150))
    #expect(model.records.isEmpty)
    fixture.save("Sources/App.swift", "Sources/Model.swift")
    try await waitUntil { model.records.first?.phase == .building }
    try await Task.sleep(for: .milliseconds(150))
    #expect(model.records.count == 1)
    #expect(model.records.first?.operation == .build)
    #expect(model.status == "2 files changed · started build")
    #expect(model.watchRecordID == model.records.first?.id)
    await model.shutdown()
}

@Test @MainActor func aChangeDuringASlowCancellationRestartsTheActivityOnce() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let model = fixture.model
    let xcode = fixture.xcode
    model.setWatchMode(.build)
    fixture.save("Sources/App.swift")
    try await waitUntil { model.records.first?.phase == .building }
    let first = try #require(model.records.first?.id)

    // The build takes a while to stop. Changes meanwhile wait for it rather than failing to start over it.
    await xcode.holdStopping()
    fixture.save("Sources/App.swift")
    try await waitUntilStopping(xcode)
    fixture.save("Sources/Model.swift")
    fixture.save("Sources/View.swift")
    try await waitUntil { model.watchChanges.count == 3 }
    #expect(model.records.count == 1)
    #expect(model.records.first?.phase == .building)
    #expect(model.status == "Stopping the previous build for new changes...")

    // Once it has stopped, one build starts for all three changes.
    await xcode.releaseStops()
    try await waitUntil { model.records.count == 2 && model.watchRestart == nil }
    try await Task.sleep(for: .milliseconds(100))
    #expect(model.records.count == 2)
    #expect(model.records.first { $0.id == first }?.phase == .cancelled)
    #expect(model.records.first?.phase == .building)
    #expect(model.watchRecordID == model.records.first?.id)
    #expect(model.status == "3 files changed · started build")
    try await waitUntilAsync { await xcode.builds.count == 2 }
    await model.shutdown()
}

@Test @MainActor func watchedBuildsUseTheChosenConfigurationAndTheBuildPaneShowsBoth() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let model = fixture.model
    model.chooseConfiguration("Release")
    model.setWatchMode(.build)
    let screen = render(model)
    // Plain-text rendering replaces the title's "·" with "?".
    #expect(screen.contains("[1] Build ? Watch: Build"))
    #expect(screen.contains("Configuration"))
    #expect(screen.contains("Release"))
    fixture.save("Sources/App.swift")
    try await waitUntil { model.records.first?.phase == .building }
    #expect(model.records.first?.configuration == "Release")
    try await waitUntilAsync { await fixture.xcode.builds.count == 1 }
    let build = try #require(await fixture.xcode.builds.last)
    #expect(Array(build.drop { $0 != "-configuration" }.prefix(2)) == ["-configuration", "Release"])
    await model.shutdown()
}

@Test @MainActor func watchedRunsUseTheSelectedSchemesLaunchSettingsAndConfiguration() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let store = ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    let client = XcodeClient(runner: fixture.xcode)
    let model = WorkspaceModel(containers: [store.container], client: client)
    model.preferencesRoot = fixture.state
    let manager = try BuildManager(store: store, client: client)
    model.manager = manager
    model.preferences.watch[store.container.path] = WatchMode.run.rawValue
    let directory = fixture.project.appendingPathComponent("App.xcodeproj/xcshareddata/xcschemes")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for scheme in ["App", "Other"] {
        let xml = """
            <Scheme><LaunchAction buildConfiguration="Debug"><CommandLineArguments>
              <CommandLineArgument argument="-\(scheme)" isEnabled="YES"/>
            </CommandLineArguments></LaunchAction></Scheme>
            """
        try Data(xml.utf8).write(to: directory.appendingPathComponent(scheme + ".xcscheme"))
        model.chooseScheme(scheme)
        await model.destinationRefresh?.value
        model.chooseDestination("SIM-1")
        if scheme == "App" {
            model.chooseConfiguration("Release")
            let view = WorkspaceView(model: model, live: false)
            for key in "eeMODE=preview" { _ = view.handle(KeyPress(.character(key))) }
            _ = view.handle(KeyPress(.return))
            _ = view.handle(KeyPress(.escape))
            let screen = render(model)
            #expect(screen.contains("Watch: Run"))
            #expect(screen.contains("Overrides"))
            #expect(screen.contains("Release"))
        }
        model.runWatchedAction(changed: ["App.swift"])
        await model.watchRestart?.value
        let id = try #require(model.watchRecordID)
        await manager.wait(id)
        #expect(model.selectedRecord?.phase == .succeeded)
        #expect(model.selectedRecord?.scheme == scheme)
        #expect(model.selectedRecord?.configuration == (scheme == "App" ? "Release" : "Debug"))
    }
    let launches = await fixture.xcode.calls.filter { $0.starts(with: ["xcrun", "simctl", "launch"]) }
    #expect(launches.map { Array($0.dropFirst(6)) } == [["com.example.app", "-App"], ["com.example.app", "-Other"]])
    #expect(await fixture.xcode.environments == [["SIMCTL_CHILD_MODE": "preview"], [:]])
    await model.shutdown()
}

@Test @MainActor func turningWatchOffDuringACancellationStartsNothing() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let model = fixture.model
    model.setWatchMode(.build)
    fixture.save("Sources/App.swift")
    try await waitUntil { model.records.first?.phase == .building }
    await fixture.xcode.holdStopping()
    fixture.save("Sources/App.swift")
    // Wait until the restart has cancelled the build and is waiting for it to stop. `watchRestart` alone is set
    // before the restart runs, and turning watch off before then rightly leaves the build running.
    try await waitUntilStopping(fixture.xcode)
    #expect(model.watchRestart != nil)
    model.setWatchMode(.off)
    await fixture.xcode.releaseStops()
    try await waitUntil { model.records.first?.phase.active == false }
    try await Task.sleep(for: .milliseconds(100))
    #expect(model.records.count == 1)
    #expect(model.records.first?.phase == .cancelled)
    await model.shutdown()
}

/// Starting a watched build cancels a run of the same scheme and destination and waits for its app to stop. Turning
/// watch mode off meanwhile must keep the build from starting.
@Test(arguments: [false, true]) @MainActor
func turningWatchOffWhileARunStopsCancelsThePendingStart(turnOff: Bool) async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let model = fixture.model
    let xcode = fixture.xcode
    await xcode.finishBuildsAtOnce()
    model.queue(.run)
    try await waitUntil { model.records.first?.phase == .running }
    let run = try #require(model.records.first?.id)
    model.setWatchMode(.build)
    await xcode.holdStopping()
    fixture.save("Sources/App.swift")
    try await waitUntilStopping(xcode)
    #expect(model.queuedRequests.count == 1)
    if turnOff { model.setWatchMode(.off) }
    await xcode.releaseStops()
    try await waitUntil { model.queuedRequests.isEmpty && model.records.first { $0.id == run }?.phase.active == false }
    if turnOff {
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.records.map(\.id) == [run])
        #expect(model.status == "Watch off")
    } else {
        try await waitUntil { model.records.count == 2 }
        #expect(model.records.first?.operation == .build)
        #expect(model.status == "Sources/App.swift changed · started build")
    }
    #expect(model.records.first { $0.id == run }?.phase == .cancelled)
    await model.shutdown()
}

@Test @MainActor func aSaveWhileTheSimulatorIsErasedStartsNothing() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let model = fixture.model
    model.setWatchMode(.build)
    let erase = Task<Void, Never> {}
    model.erasing = (try #require(model.destination), erase)
    fixture.save("Sources/App.swift")
    try await waitUntil { model.status == "Wait for Phone to finish erasing" && model.watchRestart == nil }
    #expect(model.records.isEmpty)
    // Once erasing has ended, the next save builds.
    model.erasing = nil
    fixture.save("Sources/App.swift")
    try await waitUntil { model.records.count == 1 }
    await model.shutdown()
}

@Test @MainActor func watchUsesPinnedSanitizersForEveryActivity() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let model = fixture.model
    let flags = Sanitizers(mode: .address, undefinedBehavior: true)
    model.sanitizers = flags
    model.pinSanitizers = true
    model.setWatchMode(.build)
    fixture.save("Sources/App.swift")
    try await waitUntil { model.records.first?.phase == .building }
    fixture.save("Sources/App.swift")
    try await waitUntil { model.records.count == 2 && model.records.first?.phase == .building }
    #expect(model.records.map(\.sanitizers) == [flags, flags])
    #expect(model.sanitizers == flags)
    try await waitUntilAsync { await fixture.xcode.builds.count == 2 }
    let builds = await fixture.xcode.builds
    #expect(builds.count == 2)
    #expect(
        builds.allSatisfy { $0.contains("-enableAddressSanitizer") && $0.contains("-enableUndefinedBehaviorSanitizer") }
    )
    await model.shutdown()
}

@Test @MainActor func watchUsesOneShotSanitizersForTheNextActivityOnly() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let model = fixture.model
    let flags = Sanitizers(mode: .thread)
    model.sanitizers = flags
    model.setWatchMode(.build)
    fixture.save("Sources/App.swift")
    try await waitUntil { model.records.first?.phase == .building }
    #expect(model.records.first?.sanitizers == flags)
    #expect(model.sanitizers == Sanitizers())
    // The restart after the next save builds without them, as a second b would.
    fixture.save("Sources/App.swift")
    try await waitUntil { model.records.count == 2 && model.records.first?.phase == .building }
    #expect(model.records.first?.sanitizers == nil)
    #expect(model.sanitizers == Sanitizers())
    try await waitUntilAsync { await fixture.xcode.builds.count == 2 }
    let builds = await fixture.xcode.builds
    #expect(builds.first?.contains("-enableThreadSanitizer") == true)
    #expect(builds.last?.contains("-enableThreadSanitizer") == false)
    await model.shutdown()
}

/// A watched start that never begins, because watch mode stopped while it waited, gives back one-shot sanitizers.
@Test @MainActor func aCancelledWatchedStartKeepsOneShotSanitizers() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let model = fixture.model
    let xcode = fixture.xcode
    await xcode.finishBuildsAtOnce()
    model.queue(.run)
    try await waitUntil { model.records.first?.phase == .running }
    let flags = Sanitizers(undefinedBehavior: true)
    model.sanitizers = flags
    model.setWatchMode(.build)
    await xcode.holdStopping()
    fixture.save("Sources/App.swift")
    try await waitUntilStopping(xcode)
    // Reserved for the waiting start.
    #expect(model.sanitizers == Sanitizers())
    model.setWatchMode(.off)
    await xcode.releaseStops()
    try await waitUntil { model.queuedRequests.isEmpty && model.manager?.active == false }
    #expect(model.records.count == 1)
    #expect(model.sanitizers == flags)
    await model.shutdown()
}

@Test @MainActor func watchedTestsRunTheLatestTestSet() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let model = fixture.model
    let repetition = TestRepetition(.fixed(3), relaunch: true)
    model.queue(.test, targets: ["AppTests/LoginTests"], scope: "AppTests/LoginTests", repetition: repetition)
    try await waitUntil { model.records.first?.phase == .testing || model.records.first?.phase == .building }
    try await waitUntilAsync { await fixture.xcode.builds.count == 1 }
    model.cancelSelected()
    try await waitUntil { model.manager?.active == false }
    model.setWatchMode(.test)
    model.watchMenu()
    #expect(model.menu?.items.last?.title == "Test: AppTests/LoginTests · Run 3 times")
    model.closeMenu()
    // Plain-text rendering replaces the title's "·" with "?".
    #expect(render(model).contains("[1] Build ? Watch: Test"))
    fixture.save("Sources/App.swift")
    try await waitUntil { model.records.count == 2 }
    let watched = try #require(model.records.first)
    #expect(watched.operation == .test)
    #expect(watched.testTargets == ["AppTests/LoginTests"])
    #expect(watched.testScope == "AppTests/LoginTests")
    #expect(watched.repetition == repetition)
    try await waitUntilAsync { await fixture.xcode.builds.count == 2 }
    let test = try #require(await fixture.xcode.builds.last)
    #expect(test.contains("-only-testing:AppTests/LoginTests"))
    #expect(test.contains("-test-iterations"))
    #expect(test.contains("-test-repetition-relaunch-enabled"))
    // A save during the watched test cancels it and runs the same set again.
    fixture.save("Sources/App.swift")
    try await waitUntil { model.records.count == 3 }
    #expect(model.records.first?.testTargets == ["AppTests/LoginTests"])
    #expect(model.records.first?.repetition == repetition)
    await model.shutdown()
}

@Test @MainActor func aSaveDuringAPackageActionBuildsOnceItFinishes() async throws {
    let fixture = try WatchFixture()
    defer { fixture.remove() }
    let model = fixture.model
    model.setWatchMode(.build)
    model.queue(.resolvePackages)
    try await waitUntilAsync { await fixture.xcode.resolving == 1 }
    // The build waits for the package action, which keeps going, rather than being refused and dropping the change.
    fixture.save("Sources/App.swift")
    try await waitUntil { model.status == "Waiting for Resolve packages before the build..." }
    #expect(model.records.map(\.operation) == [.resolvePackages])
    #expect(model.records.first?.phase == .resolving)
    // The package checkout and Package.resolved that the action writes don't start another build.
    fixture.save(
        "App.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
        "SourcePackages/checkouts/Kit/Package.swift")
    await fixture.xcode.releasePackages()
    try await waitUntil { model.records.count == 2 && model.records.first?.phase == .building }
    #expect(model.records.map(\.operation) == [.build, .resolvePackages])
    #expect(model.records.last?.phase == .succeeded)
    #expect(model.status == "Sources/App.swift changed · started build")
    try await Task.sleep(for: .milliseconds(200))
    #expect(model.records.count == 2)
    try await waitUntilAsync { await fixture.xcode.builds.count == 1 }
    await model.shutdown()
}
