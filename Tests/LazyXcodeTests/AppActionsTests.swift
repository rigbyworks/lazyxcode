import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode

/// Records every command and stands in for simctl, devicectl, and xcodebuild, so no simulator or device is touched.
private actor AppActionsRunner: CommandRunning {
    static let dataFolder = "/Users/me/Library/Developer/CoreSimulator/Devices/PHONE/data/Containers/Data/Application/1"
    var commands: [[String]] = []
    var launchEnvironment: [String: String] = [:]
    let appPath: String
    /// Whether `simctl shutdown` reports that the simulator is already shut down.
    let shutDown: Bool
    init(appPath: String, shutDown: Bool = false) {
        self.appPath = appPath
        self.shutDown = shutDown
    }
    func run(
        _ executable: String, _ arguments: [String], environment: [String: String], output: (@Sendable (Data) -> Void)?
    ) async throws -> Data {
        if arguments.starts(with: ["simctl", "launch"]) { launchEnvironment = environment }
        return try await run(executable, arguments, output: output)
    }
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        commands.append([executable] + arguments)
        if executable == "xcode-select" { return Data("/missing/Xcode.app/Contents/Developer\n".utf8) }
        if arguments.contains("-showBuildSettings") {
            let directory = URL(fileURLWithPath: appPath).deletingLastPathComponent().path
            let settings: [String: String] = [
                "WRAPPER_EXTENSION": "app", "PRODUCT_BUNDLE_IDENTIFIER": "com.example.App",
                "FULL_PRODUCT_NAME": "App.app", "TARGET_BUILD_DIR": directory,
            ]
            return try JSONSerialization.data(withJSONObject: [["buildSettings": settings]])
        }
        if arguments.starts(with: ["simctl", "get_app_container"]) { return Data((Self.dataFolder + "\n").utf8) }
        if arguments.starts(with: ["simctl", "shutdown"]) && shutDown {
            throw AppError("Unable to shutdown device in current state: Shutdown")
        }
        return Data()
    }
    /// The commands other than those that boot and open a simulator.
    var actions: [[String]] {
        commands.filter {
            !["xcode-select", "open"].contains($0[0]) && !$0.starts(with: ["xcrun", "simctl", "boot"])
                && !$0.starts(with: ["xcrun", "simctl", "bootstatus"])
        }
    }
}

private let phone = Destination(
    id: "PHONE", name: "iPhone 17", os: "27.0", platform: "iOS Simulator", state: "Booted")
private let device = Destination(id: "DEVICE", name: "Test iPhone", os: "27.0", platform: "iOS", physical: true)
private let mac = Destination(id: "MAC", name: "My Mac", platform: "macOS")

/// A project whose App scheme was last built and run on `destination` by an activity that recorded its app.
@MainActor private final class AppProject {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lazyxcode apps \(UUID().uuidString)")
    let runner: AppActionsRunner
    let model: WorkspaceModel
    let store: ProjectStore
    let appPath: String
    var copied: [String] = []

    /// - Parameters:
    ///   - history: The operation of the activity in the history, or nil for none. A build doesn't record its app.
    ///   - built: Whether the app is still in DerivedData.
    init(
        on destination: Destination = phone, history: LazyXcodeCore.Operation? = .run, built: Bool = true,
        shutDown: Bool = false
    ) throws {
        let container = Container(
            kind: .project, name: "App.xcodeproj", path: root.appendingPathComponent("App.xcodeproj").path)
        store = ProjectStore(
            container: container, stateRoot: root.appendingPathComponent("state"),
            cacheRoot: root.appendingPathComponent("cache"))
        let slot = store.derivedData(slot: 0)
        appPath = slot.appendingPathComponent("Build/Products/Debug-iphonesimulator/App.app").path
        try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)
        if built { try FileManager.default.createDirectory(atPath: appPath, withIntermediateDirectories: true) }
        if let history {
            var record = BuildRecord(
                id: "built-001", container: container, scheme: "App", destination: destination, operation: history,
                derivedData: slot.path, logPath: store.logURL(id: "built-001").path)
            record.phase = .succeeded
            record.startedAt = Date(timeIntervalSinceNow: -60)
            record.finishedAt = Date(timeIntervalSinceNow: -30)
            if history == .run { record.product = Product(appPath: appPath, bundleID: "com.example.App") }
            try store.save([record])
        }
        runner = AppActionsRunner(appPath: appPath, shutDown: shutDown)
        let client = XcodeClient(runner: runner)
        model = WorkspaceModel(containers: [container], client: client)
        model.preferencesRoot = root.appendingPathComponent("state")
        model.manager = try BuildManager(store: store, client: client)
        model.scheme = "App"
        model.destinations = [destination]
        model.destinationID = destination.id
        model.status = "Ready"
        model.copyToClipboard = { [unowned self] text in
            copied.append(text)
            return true
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// Chooses the App actions menu item whose title starts with `title`, and waits for what it starts to finish.
    func choose(_ title: String, view: WorkspaceView? = nil) async throws {
        let view = view ?? WorkspaceView(model: model, live: false)
        _ = view.handle(KeyPress(.character("a")))
        let index = try #require(model.menu?.filtered.firstIndex { $0.title.hasPrefix(title) })
        model.menu?.index = index
        _ = view.handle(KeyPress(.return))
        await model.pending?.value
        for record in model.records { await model.manager?.wait(record.id) }
        await model.erasing?.task.value
    }

    func render() -> String {
        RenderOnce.render(
            WorkspaceView(model: model, live: false).frame(width: 110, height: 26), width: 110,
            environment: ["NO_COLOR": "1"], isStdoutTTY: false)
    }
}

@Test @MainActor func aOffersTheActionsThatSuitTheSelectedDestination() throws {
    let simulator = try AppProject(on: phone)
    _ = WorkspaceView(model: simulator.model, live: false).handle(KeyPress(.character("a")))
    #expect(simulator.model.menu?.title == "App on iPhone 17 (27.0)")
    #expect(
        simulator.model.menu?.items.map(\.title) == [
            "Relaunch without building", "Reinstall without building: uninstall, install, launch", "Uninstall",
            "Show and copy app data folder", "Erase simulator...",
        ])
    let screen = simulator.render()
    #expect(screen.contains("Relaunch without building"))
    if let directory = ProcessInfo.processInfo.environment["LAZYXCODE_SNAPSHOT_DIR"] {
        let directory = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try screen.write(to: directory.appendingPathComponent("app-actions.txt"), atomically: true, encoding: .utf8)
    }

    let onDevice = try AppProject(on: device)
    onDevice.model.openAppActions()
    #expect(onDevice.model.menu?.items.map(\.title).last == "Uninstall")
    let computer = try AppProject(on: mac)
    computer.model.openAppActions()
    #expect(computer.model.menu?.items.map(\.title) == ["Relaunch without building"])
}

@Test(arguments: ["Relaunch", "Reinstall"]) @MainActor
func appActionsUseCurrentLaunchSettings(action: String) async throws {
    let app = try AppProject()
    let directory = app.root.appendingPathComponent("App.xcodeproj/xcshareddata/xcschemes")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let xml = """
        <Scheme><LaunchAction>
          <CommandLineArguments><CommandLineArgument argument="-scheme" isEnabled="YES"/></CommandLineArguments>
          <EnvironmentVariables><EnvironmentVariable key="MODE" value="preview" isEnabled="YES"/></EnvironmentVariables>
        </LaunchAction></Scheme>
        """
    try Data(xml.utf8).write(to: directory.appendingPathComponent("App.xcscheme"))
    let view = WorkspaceView(model: app.model, live: false)
    func type(_ text: String) { for character in text { _ = view.handle(KeyPress(.character(character))) } }

    type("ea-extra")
    _ = view.handle(KeyPress(.return))
    type("eLOG=1")
    _ = view.handle(KeyPress(.return))
    _ = view.handle(KeyPress(.escape))
    try await app.choose(action, view: view)

    #expect(app.model.selectedRecord?.phase == .succeeded)
    let commands = await app.runner.actions
    #expect(!commands.contains { $0.first == "xcodebuild" })
    #expect(commands.last?.suffix(3) == ["com.example.App", "-scheme", "-extra"])
    #expect(await app.runner.launchEnvironment == ["SIMCTL_CHILD_MODE": "preview", "SIMCTL_CHILD_LOG": "1"])
}

@Test @MainActor func relaunchReflectsLaunchSettingsChangedInAnotherWindow() async throws {
    let app = try AppProject()
    var settings = try app.store.launchSettings(for: "App", client: app.model.client)
    settings.rows.append(.init(value: "-preview"))
    try app.store.saveLaunchSettings(&settings, for: "App")
    try await app.choose("Relaunch")
    #expect(app.render().contains("Overrides"))
    settings.reset()
    try app.store.saveLaunchSettings(&settings, for: "App")
    try await app.choose("Relaunch")
    #expect(!app.render().contains("Overrides"))
}

@Test @MainActor func relaunchStartsTheLastBuiltAppWithoutBuildingOrInstalling() async throws {
    let app = try AppProject()
    try await app.choose("Relaunch")
    let record = try #require(app.model.selectedRecord)
    #expect(record.id != "built-001")
    #expect(record.reuse == .relaunch)
    #expect(record.operationLabel == "Relaunch")
    #expect(record.phase == .succeeded)
    #expect(record.product?.appPath == app.appPath)
    #expect(record.derivedDataKey == app.store.derivedData(slot: 0).path)
    #expect(app.model.status == "Started relaunch")
    #expect(
        await app.runner.actions == [
            ["xcrun", "simctl", "launch", "--console-pty", "--terminate-running-process", "PHONE", "com.example.App"]
        ])
    #expect(app.render().contains("OK Relaunch"))
}

@Test @MainActor func reinstallUninstallsThenInstallsAndLaunchesTheLastBuild() async throws {
    let app = try AppProject()
    try await app.choose("Reinstall")
    #expect(app.model.selectedRecord?.reuse == .reinstall)
    #expect(app.model.selectedRecord?.phase == .succeeded)
    #expect(
        await app.runner.actions == [
            ["xcrun", "simctl", "uninstall", "PHONE", "com.example.App"],
            ["xcrun", "simctl", "install", "PHONE", app.appPath],
            ["xcrun", "simctl", "launch", "--console-pty", "--terminate-running-process", "PHONE", "com.example.App"],
        ])
}

@Test(arguments: [nil, LazyXcodeCore.Operation.run]) @MainActor
func relaunchAndReinstallSayABuildIsRequiredWithoutOne(history: LazyXcodeCore.Operation?) async throws {
    for action in ["Relaunch", "Reinstall"] {
        // No activity built the app, or its DerivedData has been cleared since.
        let app = try AppProject(history: history, built: false)
        try await app.choose(action)
        #expect(
            app.model.status
                == "Build required: lazyxcode has no build of App for iPhone 17 (27.0). Press r to build and run it.")
        #expect(app.model.records.count == (history == nil ? 0 : 1))
        #expect(await app.runner.commands.isEmpty)
    }
}

@Test @MainActor func relaunchAsksXcodeWhereABuildPutTheApp() async throws {
    // A build in the TUI doesn't record its app, so its path comes from the build settings, as for a run.
    let app = try AppProject(history: .build)
    try await app.choose("Relaunch")
    #expect(app.model.selectedRecord?.reuse == .relaunch)
    let commands = await app.runner.commands
    #expect(commands.first?.contains("-showBuildSettings") == true)
    #expect(!commands.contains { $0.last == "build" })
    #expect(app.model.selectedRecord?.product?.appPath == app.appPath)
}

@Test @MainActor func uninstallRemovesTheAppFromASimulatorOrDevice() async throws {
    let simulator = try AppProject(on: phone)
    try await simulator.choose("Uninstall")
    #expect(await simulator.runner.actions == [["xcrun", "simctl", "uninstall", "PHONE", "com.example.App"]])
    #expect(simulator.model.status == "Uninstalled com.example.App from iPhone 17")

    let onDevice = try AppProject(on: device)
    try await onDevice.choose("Uninstall")
    #expect(
        await onDevice.runner.commands == [
            ["xcrun", "devicectl", "device", "uninstall", "app", "--device", "DEVICE", "com.example.App"]
        ])

    // Without a build, the bundle ID comes from the scheme's build settings.
    let unbuilt = try AppProject(history: nil, built: false)
    try await unbuilt.choose("Uninstall")
    let commands = await unbuilt.runner.actions
    #expect(commands.first?.contains("-showBuildSettings") == true)
    #expect(commands.last == ["xcrun", "simctl", "uninstall", "PHONE", "com.example.App"])
}

@Test @MainActor func appActionsUseTheAppOfTheChosenConfiguration() async throws {
    // The history has a Debug run. Release is chosen, and nothing was built in it yet.
    let app = try AppProject()
    let container = app.model.container
    app.model.preferences.configurations[container.path + "\0App"] = "Release"
    try await app.choose("Relaunch")
    #expect(
        app.model.status
            == "Build required: lazyxcode has no build of App in Release for iPhone 17 (27.0). Press r to build and run it."
    )
    #expect(await app.runner.commands.isEmpty)
    // Uninstall asks Xcode for Release's bundle ID, which may differ from Debug's.
    try await app.choose("Uninstall")
    let lookup = try #require(await app.runner.actions.first)
    #expect(lookup.contains("-showBuildSettings"))
    #expect(Array(lookup.drop { $0 != "-configuration" }.prefix(2)) == ["-configuration", "Release"])

    // Once Release has run there, Relaunch reuses that app and records the configuration.
    var release = BuildRecord(
        id: "release-001", container: container, scheme: "App", destination: phone, operation: .run,
        derivedData: app.store.derivedData(slot: 0).path, logPath: app.store.logURL(id: "release-001").path)
    release.configuration = "Release"
    release.phase = .succeeded
    release.product = Product(appPath: app.appPath, bundleID: "com.example.App.release")
    try app.store.save([release] + app.model.records)
    app.model.manager = try BuildManager(store: app.store, client: app.model.client)
    try await app.choose("Relaunch")
    let record = try #require(app.model.selectedRecord)
    #expect(record.reuse == .relaunch)
    #expect(record.configuration == "Release")
    #expect(record.product?.bundleID == "com.example.App.release")
    #expect(await app.runner.actions.last?.last == "com.example.App.release")
}

@Test @MainActor func appDataFolderIsShownAndCopied() async throws {
    let app = try AppProject()
    try await app.choose("Show and copy app data folder")
    #expect(
        await app.runner.actions == [["xcrun", "simctl", "get_app_container", "PHONE", "com.example.App", "data"]])
    #expect(app.copied == [AppActionsRunner.dataFolder])
    #expect(app.model.status == "Copied \(AppActionsRunner.dataFolder)")
    #expect(app.model.displayedText.contains("App data folder of com.example.App on iPhone 17 (27.0)"))
    #expect(app.model.displayedText.contains(AppActionsRunner.dataFolder + "\n\nCopied to the clipboard."))
}

@Test(arguments: [false, true]) @MainActor
func eraseAsksFirstThenShutsDownAndErasesTheSimulator(alreadyShutDown: Bool) async throws {
    let app = try AppProject(shutDown: alreadyShutDown)
    let view = WorkspaceView(model: app.model, live: false)
    _ = view.handle(KeyPress(.character("a")))
    let erase = try #require(app.model.menu?.filtered.firstIndex { $0.title == "Erase simulator..." })
    app.model.menu?.index = erase
    _ = view.handle(KeyPress(.return))
    #expect(app.model.menu?.title == "Erase iPhone 17?")
    #expect(app.model.menu?.promptKind == .permission)
    #expect(await app.runner.commands.isEmpty)

    // Keeping it, the default, erases nothing.
    _ = view.handle(KeyPress(.return))
    #expect(app.model.menu == nil)
    #expect(await app.runner.commands.isEmpty)

    app.model.requestErase(phone)
    app.model.menu?.index = 1
    _ = view.handle(KeyPress(.return))
    #expect(app.model.status == "Erasing iPhone 17...")
    // Nothing starts on the simulator while it is erased.
    _ = view.handle(KeyPress(.character("b")))
    #expect(app.model.status == "Wait for iPhone 17 to finish erasing")
    // Nor do simulator actions, or opening it from the Devices window.
    app.model.appearanceMenu(phone)
    app.model.activateMenu()
    #expect(app.model.status == "Wait for iPhone 17 to finish erasing")
    #expect(!app.model.loading)
    app.model.physicalDevices = [phone]
    app.model.showingDevices = true
    app.model.openDeviceActions()
    let open = try #require(app.model.menu?.items.first { $0.title == "Open simulator" })
    app.model.status = ""
    open.action()
    #expect(app.model.deviceStatus == "Wait for iPhone 17 to finish erasing")
    #expect(!app.model.loading)
    app.model.showingDevices = false
    await app.model.erasing?.task.value
    #expect(app.model.erasing == nil)
    #expect(app.model.status == "Erased iPhone 17")
    #expect(app.model.records.count == 1)
    #expect(
        await app.runner.commands == [
            ["xcrun", "simctl", "shutdown", "PHONE"], ["xcrun", "simctl", "erase", "PHONE"],
        ])
}

@Test @MainActor func eraseIsUnavailableWhileAnActivityUsesTheSimulator() async throws {
    let app = try AppProject()
    var record = BuildRecord(
        container: app.store.container, scheme: "Other", destination: phone, operation: .test,
        derivedData: app.store.derivedData(slot: 1).path, logPath: app.store.logURL(id: "busy").path)
    record.phase = .testing
    try app.store.save([record] + app.model.records)
    app.model.manager = try BuildManager(store: app.store, client: app.model.client)
    #expect(app.model.records.contains { $0.phase.active })

    try await app.choose("Erase simulator")
    #expect(app.model.menu == nil)
    #expect(app.model.status == "Can't erase iPhone 17 while the test of Other is using it. Stop it with x first.")

    // The Devices window offers erasing too, under the same rule.
    app.model.physicalDevices = [phone]
    app.model.showingDevices = true
    app.model.openDeviceActions()
    let erase = try #require(app.model.menu?.items.first { $0.title == "Erase content and settings..." })
    erase.action()
    #expect(app.model.deviceStatus.hasPrefix("Can't erase iPhone 17 while the test of Other"))
    #expect(await app.runner.commands.isEmpty)
}

@Test @MainActor func reinstallFailsSafelyWhileAnotherActivityHoldsTheBuildsSlot() async throws {
    let app = try AppProject()
    // Another activity, such as a build of another scheme, is writing to the slot.
    let held = try #require(app.store.leaseDerivedData(at: app.store.derivedData(slot: 0).path))
    try await app.choose("Reinstall")
    #expect(
        app.model.status
            == "Another activity is using the DerivedData of App's last build. Try again when it finishes.")
    #expect(app.model.records.count == 1)
    #expect(await app.runner.commands.isEmpty)

    // A relaunch on a simulator reads nothing from the slot, so it goes ahead.
    try await app.choose("Relaunch")
    #expect(app.model.selectedRecord?.reuse == .relaunch)
    #expect(await app.runner.actions.map { $0[2] } == ["launch"])
    held.release()
}

@Test(arguments: [Reuse.reinstall, .relaunch]) @MainActor
func aReusedAppIsCheckedAgainOnceItsSlotIsHeld(kind: Reuse) async throws {
    let app = try AppProject()
    let manager = try #require(app.model.manager)
    let slot = app.store.derivedData(slot: 0).path
    let product = Product(appPath: app.appPath, bundleID: "com.example.App")
    // The app was removed after it was found, or its whole slot was.
    for built in [
        BuiltApp(product: Product(appPath: slot + "/Gone.app", bundleID: "com.example.App"), derivedData: slot),
        BuiltApp(product: product, derivedData: app.store.derivedData(slot: 5).path),
    ] where kind == .reinstall || built.derivedData == slot {
        await #expect(throws: AppError.self) {
            try await manager.start(
                container: app.store.container, scheme: "App", destination: phone, operation: .run,
                reusing: (built, kind))
        }
    }
    #expect(manager.records.count == 1)
    #expect(await app.runner.commands.isEmpty)
    // Nothing kept the slot.
    let free = app.store.leaseDerivedData(at: slot)
    #expect(free != nil)
    free?.release()
}
