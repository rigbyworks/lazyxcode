import Foundation
import Testing

@testable import LazyXcodeCore

/// Records every command, and answers build settings with one app.
private actor ConfigurationRunner: CommandRunning {
    var calls: [[String]] = []
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        calls.append([executable] + arguments)
        if arguments.contains("-showBuildSettings") {
            return Data(
                #"[{"buildSettings":{"WRAPPER_EXTENSION":"app","PRODUCT_BUNDLE_IDENTIFIER":"com.example.app","FULL_PRODUCT_NAME":"App.app","TARGET_BUILD_DIR":"/build"}}]"#
                    .utf8)
        }
        return Data()
    }
}

/// Gives the project at `bundle` these build configurations, as Xcode lists them in its project.pbxproj.
private func writeConfigurations(_ names: [String], in bundle: URL) throws {
    var objects: [String: Any] = [:]
    let ids = names.indices.map { "CONFIG\($0)" }
    for (id, name) in zip(ids, names) { objects[id] = ["isa": "XCBuildConfiguration", "name": name] }
    objects["LIST"] = ["isa": "XCConfigurationList", "buildConfigurations": ids]
    objects["PROJECT"] = ["isa": "PBXProject", "buildConfigurationList": "LIST"]
    try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    try PropertyListSerialization.data(
        fromPropertyList: ["objects": objects, "rootObject": "PROJECT"], format: .xml, options: 0
    ).write(to: bundle.appendingPathComponent("project.pbxproj"))
}

private func writeScheme(
    _ name: String, in bundle: URL, user: Bool = false, run: String, test: String, analyze: String = "Debug"
) throws {
    let directory = bundle.appendingPathComponent(
        user ? "xcuserdata/\(NSUserName()).xcuserdatad/xcschemes" : "xcshareddata/xcschemes")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try """
    <?xml version="1.0" encoding="UTF-8"?>
    <Scheme version="1.7">
       <BuildAction/>
       <TestAction buildConfiguration="\(test)"/>
       <LaunchAction buildConfiguration="\(run)"/>
       <AnalyzeAction buildConfiguration="\(analyze)"/>
       <ArchiveAction buildConfiguration="Release"/>
    </Scheme>
    """.write(to: directory.appendingPathComponent(name + ".xcscheme"), atomically: true, encoding: .utf8)
}

@Test func configurationIsPassedToBuildsAndToTheProductLookup() async throws {
    let runner = ConfigurationRunner()
    let client = XcodeClient(runner: runner)
    var record = BuildRecord(
        container: Container(kind: .project, name: "App", path: "/App.xcodeproj"), scheme: "App",
        destination: Destination(id: "phone", name: "Phone"), operation: .run, derivedData: "/slot-0",
        logPath: "/log")
    #expect(!client.arguments(for: record).contains("-configuration"))
    record.configuration = "Release"
    let arguments = client.arguments(for: record)
    #expect(arguments.starts(with: ["-project", "/App.xcodeproj", "-scheme", "App", "-configuration", "Release"]))
    // The app to install is found in the same configuration's products.
    _ = try await client.product(record)
    let lookup = try #require(await runner.calls.first)
    #expect(lookup.contains("-showBuildSettings"))
    #expect(Array(lookup.drop { $0 != "-configuration" }.prefix(2)) == ["-configuration", "Release"])
    // Simulator actions find the app's bundle identifier, which a configuration can change, the same way.
    _ = try await client.appBundleID(
        record.container, scheme: "App", configuration: "Release", destination: record.simulator)
    let settings = try #require(await runner.calls.last)
    #expect(Array(settings.drop { $0 != "-configuration" }.prefix(2)) == ["-configuration", "Release"])
}

@Test func schemeDefaultsComeFromSharedOrPersonalSchemeFilesInAWorkspace() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = root.appendingPathComponent("App.xcworkspace")
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    try """
    <?xml version="1.0" encoding="UTF-8"?>
    <Workspace version="1.0"><FileRef location="group:App.xcodeproj"/><FileRef location="group:Pods/Pods.xcodeproj"/></Workspace>
    """.write(to: workspace.appendingPathComponent("contents.xcworkspacedata"), atomically: true, encoding: .utf8)
    try writeScheme("App", in: root.appendingPathComponent("App.xcodeproj"), run: "Debug", test: "Testing")
    try writeScheme("Mine", in: root.appendingPathComponent("App.xcodeproj"), user: true, run: "Beta", test: "Beta")
    let client = XcodeClient(runner: ConfigurationRunner())
    let container = Container(kind: .workspace, name: "App.xcworkspace", path: workspace.path)
    let app = client.schemeConfigurations(container, scheme: "App")
    #expect(app == SchemeConfigurations(run: "Debug", test: "Testing", analyze: "Debug", archive: "Release"))
    #expect(app.configuration(for: .build) == "Debug")
    #expect(app.configuration(for: .run) == "Debug")
    #expect(app.configuration(for: .test) == "Testing")
    #expect(app.configuration(for: .analyze) == "Debug")
    #expect(app.configuration(for: .archive) == "Release")
    // An export signs an archive that is already built.
    #expect(app.configuration(for: .export) == nil)
    #expect(client.schemeConfigurations(container, scheme: "Mine").run == "Beta")
    // Xcode generates a scheme without a file, so its default isn't known.
    #expect(client.schemeConfigurations(container, scheme: "Generated") == SchemeConfigurations())
}

@Test func resolverUsesTheRequestedThenSavedThenSchemeDefaultConfiguration() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let bundle = URL(fileURLWithPath: fixture.container.path)
    try writeScheme("App", in: bundle, run: "Debug", test: "Testing", analyze: "Testing")
    try writeConfigurations(["Debug", "Testing", "Release"], in: bundle)
    let runner = ConfigurationRunner()
    var preferences = Preferences()
    preferences.schemes[fixture.container.path] = "App"
    let stateRoot = fixture.root.appendingPathComponent("state")
    let cacheRoot = fixture.root.appendingPathComponent("cache")
    DiscoveryCache(store: fixture.store).saveDestinations(
        [Destination(id: "mac", name: "My Mac", platform: "macOS")], scheme: "App")
    preferences.simulators[fixture.container.path + "\0App"] = "mac"
    func plan(_ request: ActivityRequest) async throws -> ActivityPlan {
        try await ActivityResolver(
            client: XcodeClient(runner: runner), preferences: preferences, stateRoot: stateRoot, cacheRoot: cacheRoot
        ).plan(request, container: fixture.container)
    }
    // Each action's own default, as xcodebuild picks without -configuration.
    #expect(try await plan(ActivityRequest(operation: .build)).configuration == "Debug")
    #expect(try await plan(ActivityRequest(operation: .test)).configuration == "Testing")
    #expect(try await plan(ActivityRequest(operation: .analyze)).configuration == "Testing")
    preferences.configurations[fixture.container.path + "\0App"] = "Release"
    #expect(try await plan(ActivityRequest(operation: .test)).configuration == "Release")
    // The saved choice is for builds, runs, and tests. Analyze keeps the scheme's, unless the flag asks.
    #expect(try await plan(ActivityRequest(operation: .analyze)).configuration == "Testing")
    #expect(try await plan(ActivityRequest(operation: .analyze, configuration: "Release")).configuration == "Release")
    // A flag is checked against the project, since xcodebuild quietly builds the default for an unknown name.
    #expect(try await plan(ActivityRequest(operation: .build, configuration: "testing")).configuration == "Testing")
    do {
        _ = try await plan(ActivityRequest(operation: .build, configuration: "Profile"))
        Issue.record("An unknown configuration was accepted")
    } catch let error as ActivityUsageError {
        #expect(error.message.contains("no build configuration named “Profile”"))
        #expect(error.configurations == ["Debug", "Testing", "Release"])
        #expect(ActivityFailure(error).configurations == ["Debug", "Testing", "Release"])
    }
    // The list comes from the project's files, without asking Xcode.
    #expect(await !runner.calls.contains { $0.contains("-list") })
    // A saved configuration that the project no longer has isn't quietly replaced by the default.
    preferences.configurations[fixture.container.path + "\0App"] = "Beta"
    do {
        _ = try await plan(ActivityRequest(operation: .build))
        Issue.record("A deleted saved configuration was accepted")
    } catch let error as ActivityUsageError {
        #expect(error.message.contains("The configuration saved for App, Beta, is no longer in App.xcodeproj."))
    }
}

@Test func configurationsAreCheckedAgainAfterTheProjectChanges() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let bundle = URL(fileURLWithPath: fixture.container.path)
    try writeConfigurations(["Debug", "Beta", "Release"], in: bundle)
    var preferences = Preferences()
    preferences.schemes[fixture.container.path] = "App"
    preferences.simulators[fixture.container.path + "\0App"] = "mac"
    DiscoveryCache(store: fixture.store).saveDestinations(
        [Destination(id: "mac", name: "My Mac", platform: "macOS")], scheme: "App")
    func plan(_ request: ActivityRequest) async throws -> ActivityPlan {
        try await ActivityResolver(
            client: XcodeClient(runner: ConfigurationRunner()), preferences: preferences,
            stateRoot: fixture.root.appendingPathComponent("state"),
            cacheRoot: fixture.root.appendingPathComponent("cache")
        ).plan(request, container: fixture.container)
    }
    #expect(try await plan(ActivityRequest(operation: .build, configuration: "Beta")).configuration == "Beta")

    // Another branch has no Beta. Neither the flag nor a saved choice may keep using it.
    try writeConfigurations(["Debug", "Release"], in: bundle)
    do {
        _ = try await plan(ActivityRequest(operation: .build, configuration: "Beta"))
        Issue.record("A configuration removed from the project was accepted")
    } catch let error as ActivityUsageError {
        #expect(error.message.contains("no build configuration named “Beta”"))
        #expect(error.configurations == ["Debug", "Release"])
    }
    preferences.configurations[fixture.container.path + "\0App"] = "Beta"
    do {
        _ = try await plan(ActivityRequest(operation: .build))
        Issue.record("A saved configuration removed from the project was accepted")
    } catch let error as ActivityUsageError {
        #expect(error.message.contains("The configuration saved for App, Beta, is no longer in App.xcodeproj."))
    }
    // Back on the first branch, Beta is accepted again.
    try writeConfigurations(["Debug", "Beta", "Release"], in: bundle)
    #expect(try await plan(ActivityRequest(operation: .build)).configuration == "Beta")
}

@Test @MainActor func reusedAppsAreTheOnesBuiltInTheConfiguration() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let phone = Destination(id: "phone", name: "Phone")
    func run(_ configuration: String?, bundleID: String) -> BuildRecord {
        var record = fixture.record()
        record.operation = .run
        record.phase = .succeeded
        record.configuration = configuration
        record.product = Product(appPath: "/Build/\(configuration ?? "Default")/App.app", bundleID: bundleID)
        return record
    }
    try fixture.store.save([run("Release", bundleID: "com.example.app"), run("Debug", bundleID: "com.example.app.dev")])
    let manager = try BuildManager(store: fixture.store, client: XcodeClient(runner: ConfigurationRunner()))
    func reused(_ configuration: String?) async -> String? {
        await manager.lastBuiltApp(scheme: "App", configuration: configuration, destination: phone)?.product.bundleID
    }
    #expect(await reused("Debug") == "com.example.app.dev")
    #expect(await reused("Release") == "com.example.app")
    // Nothing was built in Beta, so there is nothing to reuse.
    #expect(await reused("Beta") == nil)
    #expect(
        BuildManager.buildRequired(scheme: "App", configuration: "Beta", destination: phone).localizedDescription
            == "Build required: lazyxcode has no build of App in Beta for Phone. Press r to build and run it.")
}

@Test @MainActor func configurationsShareTheDerivedDataSlotAndAreRecorded() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let runner = ConfigurationRunner()
    let manager = try BuildManager(store: fixture.store, client: XcodeClient(runner: runner))
    let mac = Destination(id: "mac", name: "My Mac", platform: "macOS")
    for configuration in ["Release", "Debug"] {
        let id = try await manager.start(
            container: fixture.container, scheme: "App", configuration: configuration, destination: mac,
            operation: .build)
        await manager.wait(id)
    }
    // Xcode keeps each configuration's products and intermediates in their own folders of one DerivedData, so a
    // build in one configuration leaves the other's in place for an incremental build.
    let records = manager.records
    #expect(records.map(\.configuration) == ["Debug", "Release"])
    #expect(Set(records.map(\.derivedDataKey)) == [fixture.store.derivedData(slot: 0).path])
    let builds = await runner.calls.filter { $0.last == "build" }
    #expect(builds.map { $0[$0.firstIndex(of: "-configuration")! + 1] } == ["Release", "Debug"])
    #expect(try fixture.store.load().map(\.configuration) == ["Debug", "Release"])
}

@Test func preferencesKeepConfigurationsPerProjectAndScheme() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var preferences = Preferences()
    preferences.configurations["/App.xcodeproj\0App"] = "Release"
    preferences.configurations["/App.xcodeproj\0Other"] = "Beta"
    try preferences.save(root: root)
    #expect(try Preferences.load(root: root).configurations == preferences.configurations)
}
