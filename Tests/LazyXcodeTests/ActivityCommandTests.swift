import Foundation
import LazyXcodeCore
import Synchronization
import Testing

@testable import LazyXcode

/// Answers the commands lazyxcode sends to Xcode, simctl, and xcresulttool for a project with schemes App and
/// Other, a simulator, and a Mac.
actor FakeXcode: CommandRunning {
    let developer: String
    var calls: [[String]] = []
    var environments: [[String: String]] = []
    func run(
        _ executable: String, _ arguments: [String], environment: [String: String], output: (@Sendable (Data) -> Void)?
    ) async throws -> Data {
        environments.append(environment)
        return try await run(executable, arguments, output: output)
    }
    var buildOutput = "SwiftCompile normal arm64 /src/App.swift\nLd App\n** BUILD SUCCEEDED **\n"
    var buildFails = false
    /// What `xcresulttool get build-results` reports for the next analysis, and for each result bundle so far.
    var buildResults = #"{"analyzerWarnings":[],"warnings":[],"errors":[]}"#
    var bundleResults: [String: String] = [:]
    /// Keeps builds going until they are cancelled.
    var buildBlocks = false
    /// How long a build takes.
    var buildDelay: Duration = .zero
    /// Keeps the app running until the run is cancelled, like an app that doesn't quit by itself.
    var appKeepsRunning = false
    var launched = false
    /// How long `simctl launch` takes to start the app and print its first output.
    var launchDelay: Duration = .zero
    /// The running app's console, for printing more output while it runs.
    var appConsole: (@Sendable (Data) -> Void)?
    /// `log stream` processes running now, and the output of the latest one, for logging more while it runs.
    /// Keeps `simctl erase` going until released.
    var eraseHeld = false
    func holdErase(_ held: Bool) { eraseHeld = held }
    var logStreamsRunning = 0
    var logStream: (@Sendable (Data) -> Void)?
    /// What `log stream` prints when it starts: its banner, a stray stderr line, and two of the app's messages.
    static let unifiedLog = """
        Filtering the log data using "process == "App""
        getpwuid_r did not find a match for uid 501
        {"eventType":"logEvent","messageType":"Debug","timestamp":"2026-12-19 02:01:16.630645-0600","subsystem":"com.example.app","category":"network","eventMessage":"Request started","processID":42}
        {"eventType":"activityCreateEvent","messageType":"","timestamp":"2026-12-19 02:01:16.700000-0600","eventMessage":"Activity"}
        {"eventType":"logEvent","messageType":"Error","timestamp":"2026-12-19 02:01:17.001000-0600","subsystem":"com.example.app","category":"network","eventMessage":"Request failed","processID":42}

        """
    func logs(_ text: String) { logStream?(Data(text.utf8)) }
    init(developer: String) { self.developer = developer }
    func appPrints(_ text: String) { appConsole?(Data(text.utf8)) }
    func keepAppRunning() { appKeepsRunning = true }
    func delayLaunch(_ delay: Duration) { launchDelay = delay }
    func blockBuilds() { buildBlocks = true }
    func delayBuilds(_ delay: Duration) { buildDelay = delay }
    /// Makes the next analysis print `log` and report `results` from `xcresulttool get build-results`.
    func analyzerFinds(log: String, results: String) {
        buildOutput = log
        buildResults = results
    }
    func failBuild(_ output: String) {
        buildOutput = output
        buildFails = true
    }
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        calls.append([executable] + arguments)
        switch executable {
        case "xcode-select": return Data((developer + "\n").utf8)
        case "xcrun" where arguments.starts(with: ["simctl", "list"]):
            return Data(#"{"devices":{"iOS":[{"udid":"SIM-1","isAvailable":true,"state":"Shutdown"}]}}"#.utf8)
        case "xcrun" where arguments.starts(with: ["simctl", "erase"]):
            while eraseHeld { try await Task.sleep(for: .milliseconds(10)) }
            return Data()
        case "xcrun" where arguments.starts(with: ["simctl", "launch"]):
            launched = true
            appConsole = output
            try await Task.sleep(for: launchDelay)
            output?(Data("hello from the app\n".utf8))
            if appKeepsRunning { try await Task.sleep(for: .seconds(60)) }
            return Data()
        case "xcrun" where arguments.starts(with: ["simctl", "spawn"]), "log":
            logStreamsRunning += 1
            defer { logStreamsRunning -= 1 }
            logStream = output
            output?(Data(Self.unifiedLog.utf8))
            try await Task.sleep(for: .seconds(60))
            return Data()
        case "xcrun" where arguments.starts(with: ["xcresulttool", "get", "build-results"]):
            let path = arguments.firstIndex(of: "--path").map { arguments[$0 + 1] } ?? ""
            return Data((bundleResults[path] ?? buildResults).utf8)
        case "xcrun" where arguments.starts(with: ["xcresulttool"]):
            return Data(
                #"{"testNodes":[{"nodeType":"Unit test bundle","name":"AppTests","children":[{"nodeType":"Test Case","nodeIdentifier":"Suite/testA()","nodeIdentifierURL":"test://a","result":"Failed","children":[{"nodeType":"Failure Message","name":"XCTAssertTrue failed","sourceLocation":{"filePath":"/src/AppTests.swift","lineNumber":7}}]},{"nodeType":"Test Case","nodeIdentifier":"Suite/testB()","nodeIdentifierURL":"test://b","result":"Passed"}]}]}"#
                    .utf8)
        case "xcodebuild" where arguments.contains("-list"):
            return Data(#"{"project":{"schemes":["App","Other"]}}"#.utf8)
        case "xcodebuild" where arguments.contains("-showdestinations"):
            return Data(
                """
                Available destinations for the scheme:
                  { platform:iOS Simulator, id:SIM-1, OS:18.4, name:iPhone 16 }
                  { platform:macOS, arch:arm64, id:MAC-1, name:My Mac }
                """.utf8)
        case "xcodebuild" where arguments.contains("-showBuildSettings"):
            return Data(
                #"[{"buildSettings":{"WRAPPER_EXTENSION":"app","PRODUCT_BUNDLE_IDENTIFIER":"com.example.app","FULL_PRODUCT_NAME":"App.app","TARGET_BUILD_DIR":"/build"}}]"#
                    .utf8)
        case "xcodebuild":
            if let index = arguments.firstIndex(of: "-resultBundlePath") {
                try FileManager.default.createDirectory(
                    atPath: arguments[index + 1], withIntermediateDirectories: true)
                bundleResults[arguments[index + 1]] = buildResults
            }
            try await Task.sleep(for: buildDelay)
            output?(Data(buildOutput.utf8))
            if buildBlocks { try await Task.sleep(for: .seconds(60)) }
            if buildFails { throw AppError("xcodebuild exited 65:\n" + buildOutput) }
            return Data()
        default: return Data()
        }
    }
}

/// A project directory, an Xcode for `checkEnvironment`, and lazyxcode state, all in a temporary directory.
struct CommandFixture {
    let root: URL
    let project: URL
    let state: URL
    let cache: URL
    let xcode: FakeXcode
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        project = root.appendingPathComponent("App")
        state = root.appendingPathComponent("state")
        cache = root.appendingPathComponent("cache")
        let developer = root.appendingPathComponent("Xcode.app/Contents/Developer")
        try FileManager.default.createDirectory(
            at: developer.appendingPathComponent("usr/bin"), withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: developer.appendingPathComponent("usr/bin/xcodebuild").path, contents: nil)
        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleShortVersionString": "26.0"], format: .xml, options: 0
        ).write(to: developer.deletingLastPathComponent().appendingPathComponent("Info.plist"))
        xcode = FakeXcode(developer: developer.path)
        try writeConfigurations(["Debug", "Release"])
    }
    /// Gives the project these build configurations, as Xcode lists them in its project.pbxproj.
    func writeConfigurations(_ names: [String]) throws {
        let bundle = project.appendingPathComponent("App.xcodeproj")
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
    func remove() { try? FileManager.default.removeItem(at: root) }
    var container: Container { get throws { try #require(try Container.discover(in: project).first) } }
    func savePreferences(scheme: String? = "App", destination: String?, configuration: String? = nil) throws {
        var preferences = Preferences()
        let path = try container.path
        preferences.schemes[path] = scheme
        preferences.simulators[path + "\0App"] = destination
        preferences.configurations[path + "\0App"] = configuration
        try preferences.save(root: state)
    }
    /// Gives the project a shared App scheme that builds and runs in `run` and tests in `test` by default.
    func shareScheme(run: String = "Debug", test: String = "Debug", analyze: String = "Debug") throws {
        let directory = project.appendingPathComponent("App.xcodeproj/xcshareddata/xcschemes")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <Scheme><TestAction buildConfiguration="\(test)"/><LaunchAction buildConfiguration="\(run)"/>\
        <AnalyzeAction buildConfiguration="\(analyze)"/></Scheme>
        """.write(to: directory.appendingPathComponent("App.xcscheme"), atomically: true, encoding: .utf8)
    }
    @MainActor
    func run(_ operation: LazyXcodeCore.Operation, _ arguments: [String] = []) async -> (
        status: Int32, output: String, errors: String
    ) {
        let standard = Mutex("")
        let errors = Mutex("")
        let status = await ActivityCommand.run(
            operation, arguments, directory: project, client: XcodeClient(runner: xcode), stateRoot: state,
            cacheRoot: cache,
            output: ActivityCommand.Output(
                standard: { line in standard.withLock { $0 += line + "\n" } },
                error: { line in errors.withLock { $0 += line + "\n" } },
                console: { data, _ in standard.withLock { $0 += String(decoding: data, as: UTF8.self) } }))
        return (status, standard.withLock { $0 }, errors.withLock { $0 })
    }
    func history() throws -> [BuildRecord] {
        try ProjectStore(container: container, stateRoot: state, cacheRoot: cache).load()
    }
}

@Test func activityOptionsParse() throws {
    let options = try ActivityCommand.parse(
        .test,
        ["--scheme", "App", "--destination=iPhone 16 (18.4)", "--only", "AppTests/A", "--only=AppTests/B", "--json"])
    #expect(
        options
            == ActivityCommand.Options(
                request: ActivityRequest(
                    operation: .test, scheme: "App", destination: "iPhone 16 (18.4)",
                    only: ["AppTests/A", "AppTests/B"]),
                json: true))
    #expect(try ActivityCommand.parse(.build, ["-h"]).help)
    #expect(throws: ActivityCommand.UsageError("--only applies to lazyxcode test")) {
        try ActivityCommand.parse(.build, ["--only", "AppTests"])
    }
    #expect(throws: ActivityCommand.UsageError("--scheme needs a value")) {
        try ActivityCommand.parse(.build, ["--scheme", "--json"])
    }
    #expect(throws: ActivityCommand.UsageError("--destination needs a value")) {
        try ActivityCommand.parse(.build, ["--destination="])
    }
    #expect(try ActivityCommand.parse(.run, ["--configuration", "Release"]).request.configuration == "Release")
    #expect(throws: ActivityCommand.UsageError("--configuration needs a value")) {
        try ActivityCommand.parse(.test, ["--configuration="])
    }
    #expect(throws: ActivityCommand.UsageError("unknown option --verbose")) {
        try ActivityCommand.parse(.run, ["--verbose"])
    }
}

@Test @MainActor func buildUsesSavedChoicesAndPrintsConciseOutput() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let preferences = try Data(contentsOf: fixture.state.appendingPathComponent("preferences.json"))
    await fixture.xcode.failBuild(
        "SwiftCompile normal arm64 /src/App.swift\n/src/App.swift:4:9: error: cannot find 'x' in scope\nerror: cannot find 'x' in scope\n"
    )
    let result = await fixture.run(.build)
    #expect(result.status == 1)
    #expect(result.output.hasPrefix("Building App on iPhone 16 (18.4)...\n✓ Compile sources"))
    #expect(result.output.contains("\n\n/src/App.swift:4:9: error: cannot find 'x' in scope\n\nBuild failed in "))
    #expect(!result.output.contains("xcodebuild exited"))
    let build = try #require(await fixture.xcode.calls.first { $0.last == "build" })
    #expect(build.contains("id=SIM-1"))
    // Shares the project's first DerivedData slot with the TUI, so its builds are incremental.
    let store = ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    #expect(build.contains(store.derivedData(slot: 0).path))
    // Saved in the Activity history the TUI loads.
    let history = try fixture.history()
    #expect(history.map(\.phase) == [.buildFailed])
    #expect(try Data(contentsOf: fixture.state.appendingPathComponent("preferences.json")) == preferences)
}

@Test @MainActor func flagsOverrideSavedChoicesForOneCommand() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let preferences = try Data(contentsOf: fixture.state.appendingPathComponent("preferences.json"))
    let result = await fixture.run(.build, ["--scheme", "Other", "--destination", "my mac", "--json"])
    #expect(result.status == 0)
    let report = try JSONValue.decode(Data(result.output.utf8))
    #expect(report["status"].string == "succeeded")
    #expect(report["scheme"].string == "Other")
    #expect(report["destination"]["id"].string == "MAC-1")
    #expect(report["appPath"].string == "/build/App.app")
    #expect(report["steps"].array.map { $0["name"].string } == ["Compile sources", "Link"])
    #expect(report["logPath"].string.hasSuffix(".log"))
    #expect(try Data(contentsOf: fixture.state.appendingPathComponent("preferences.json")) == preferences)
}

@Test @MainActor func configurationFlagOverridesTheSavedConfigurationForOneCommand() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.shareScheme(run: "Debug")
    try fixture.savePreferences(destination: "SIM-1")
    func configurations() async -> [String] {
        await fixture.xcode.calls.filter { $0.last == "build" || $0.contains("-showBuildSettings") }.map { call in
            call.firstIndex(of: "-configuration").map { call[$0 + 1] } ?? "none"
        }
    }
    // Without a choice, the scheme's default, which is named so the activity can show it.
    let standard = await fixture.run(.build)
    #expect(standard.status == 0)
    #expect(standard.output.hasPrefix("Building App on iPhone 16 (18.4) in Debug...\n"))
    #expect(await configurations() == ["Debug"])
    try fixture.savePreferences(destination: "SIM-1", configuration: "Debug")
    let preferences = try Data(contentsOf: fixture.state.appendingPathComponent("preferences.json"))
    let release = await fixture.run(.build, ["--configuration", "release", "--json"])
    #expect(release.status == 0)
    let report = try JSONValue.decode(Data(release.output.utf8))
    #expect(report["configuration"].string == "Release")
    // The app path comes from the Release build's settings.
    #expect(await configurations() == ["Debug", "Release", "Release"])
    #expect(try fixture.history().map(\.configuration) == ["Release", "Debug"])
    let rows = await fixture.history(.activities).output.split(separator: "\n")
    #expect(rows[0].contains("SCHEME  CONFIGURATION  DESTINATION"))
    #expect(rows[1].contains("  App     Release        iPhone 16 (18.4)"))
    #expect(await fixture.history(.last).output.hasPrefix("Build · App · iPhone 16 (18.4) · Release · started "))
    #expect(try Data(contentsOf: fixture.state.appendingPathComponent("preferences.json")) == preferences)
    let saved = await fixture.run(.build)
    #expect(saved.output.hasPrefix("Building App on iPhone 16 (18.4) in Debug...\n"))
    let unknown = await fixture.run(.build, ["--configuration", "Profile"])
    #expect(unknown.status == 2)
    #expect(unknown.errors.contains("has no build configuration named “Profile”"))
    #expect(unknown.errors.contains("Configurations:\n  Debug\n  Release"))
    // The saved choice is for builds, runs, and tests. analyze keeps the scheme's Analyze configuration.
    try fixture.savePreferences(destination: "SIM-1", configuration: "Release")
    let analysis = await fixture.run(.analyze)
    #expect(analysis.output.hasPrefix("Analyzing App on iPhone 16 (18.4) in Debug...\n"))
    let analyze = try #require(await fixture.xcode.calls.last { $0.last == "analyze" })
    #expect(Array(analyze.drop { $0 != "-configuration" }.prefix(2)) == ["-configuration", "Debug"])
}

@Test @MainActor func testReportsFailedTestsInJSON() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.failBuild("Test Case '-[AppTests.Suite testA]' failed (0.1 seconds).\n** TEST FAILED **\n")
    let result = await fixture.run(.test, ["--only", "AppTests/Suite/testA()", "--json"])
    #expect(result.status == 1)
    let report = try JSONValue.decode(Data(result.output.utf8))
    #expect(report["status"].string == "test_failed")
    #expect(report["tests"]["failed"].number == 1)
    #expect(report["tests"]["passed"].number == 1)
    let failed = try #require(report["failedTests"].array.first)
    #expect(failed["identifier"].string == "AppTests/Suite/testA()")
    let failure = try #require(failed["failures"].array.first)
    #expect(failure["file"].string == "/src/AppTests.swift")
    #expect(failure["line"].number == 7)
    #expect(report["resultBundlePath"].string.hasSuffix("TestResults.xcresult"))
    let test = try #require(await fixture.xcode.calls.first { $0.last == "test" })
    #expect(test.contains("-only-testing:AppTests/Suite/testA()"))
    #expect(try fixture.history().first?.testScope == "Selected tests")
}

/// What `xcodebuild test` prints when the test target doesn't compile.
let testTargetCompileError = """
    SwiftDriver AppTests normal arm64 com.apple.xcode.tools.swift.compiler (in target 'AppTests' from project 'App')
    /src/AppTests.swift:5:52: error: consecutive statements on a line must be separated by ';'
    Testing failed:
    \tConsecutive statements on a line must be separated by ';'
    \tTesting cancelled because the build failed.

    ** TEST FAILED **


    The following build commands failed:
    \tSwiftDriver AppTests normal arm64 com.apple.xcode.tools.swift.compiler (in target 'AppTests' from project 'App')
    \tTesting project App with scheme App
    (2 failures)

    """

@Test @MainActor func testTargetCompileErrorIsReportedAsABuildFailure() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.failBuild(testTargetCompileError)
    let result = await fixture.run(.test)
    #expect(result.status == 1)
    #expect(
        result.output.contains(
            "\n\n/src/AppTests.swift:5:52: error: consecutive statements on a line must be separated by ';'\n\nBuild failed in "
        ))
    #expect(!result.output.contains("passed"))
    #expect(!result.output.contains("Failed tests"))
    #expect(!result.output.contains("build commands failed"))
    #expect(try fixture.history().map(\.phase) == [.buildFailed])
    // No tests ran, so the result bundle's test list isn't read.
    #expect(await !fixture.xcode.calls.contains { $0.contains("xcresulttool") })

    let json = try JSONValue.decode(Data(await fixture.run(.test, ["--json"]).output.utf8))
    #expect(json["status"].string == "build_failed")
    #expect(json["exitCode"].number == 1)
    #expect(json["tests"] == .null)
    #expect(json["failedTests"].array.isEmpty)
    #expect(json["diagnostics"].array.map { $0["line"].number } == [5])

    let last = await fixture.history(.last)
    #expect(last.output.contains("Build failed in "))
    #expect(!last.output.contains("passed"))
    #expect(try JSONValue.decode(Data(await fixture.history(.last, ["--json"]).output.utf8))["tests"] == .null)
    let activities = await fixture.history(.activities)
    #expect(activities.output.components(separatedBy: "  test  build_failed  ").count == 3)
}

@Test @MainActor func missingDestinationListsTheAvailableOnes() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: nil)
    let result = await fixture.run(.run)
    #expect(result.status == 2)
    #expect(result.errors.contains("No destination is saved for App."))
    #expect(result.errors.contains("iPhone 16 (18.4)  Simulator  SIM-1"))
    #expect(result.errors.contains("My Mac"))
    let json = await fixture.run(.run, ["--json"])
    #expect(json.status == 2)
    let failure = try JSONValue.decode(Data(json.output.utf8))
    #expect(failure["status"].string == "usage_error")
    #expect(failure["destinations"].array.map { $0["id"].string } == ["SIM-1", "MAC-1"])
    #expect(try fixture.history().isEmpty)
}

@Test @MainActor func unknownSchemeAndProjectAreUsageErrors() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let scheme = await fixture.run(.build, ["--scheme", "Missing"])
    #expect(scheme.status == 2)
    #expect(scheme.errors.contains("has no scheme named “Missing”"))
    #expect(scheme.errors.contains("  Other"))
    try FileManager.default.removeItem(at: fixture.project.appendingPathComponent("App.xcodeproj"))
    let project = await fixture.run(.build)
    #expect(project.status == 2)
    #expect(project.errors.contains("No .xcworkspace or .xcodeproj"))
    let usage = await fixture.run(.build, ["--bogus"])
    #expect(usage.status == 2)
    #expect(usage.errors.contains("Usage: lazyxcode build"))
}

@Test @MainActor func runStreamsTheAppConsoleUntilTheAppExits() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let result = await fixture.run(.run)
    #expect(result.status == 0)
    #expect(result.output.contains("✓ Link"))
    #expect(result.output.contains("App console (Ctrl-C to stop):\nhello from the app\n"))
    #expect(result.output.contains("Run succeeded in "))
    #expect(result.output.contains("App: /build/App.app"))
    // The build summary printed when the app started isn't repeated.
    #expect(result.output.components(separatedBy: "✓ Link").count == 2)
    let calls = await fixture.xcode.calls
    #expect(calls.contains(["xcrun", "simctl", "install", "SIM-1", "/build/App.app"]))
    #expect(calls.contains(["xcrun", "simctl", "terminate", "SIM-1", "com.example.app"]))
    #expect(try fixture.history().first?.product?.bundleID == "com.example.app")
}

@Test @MainActor func interruptingARunQuitsTheAppAndSucceeds() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.keepAppRunning()
    let command = Task { await fixture.run(.run, ["--json"]) }
    // Parallel tests can slow the build steps before launch, so allow plenty of time.
    let deadline = Date().addingTimeInterval(60)
    while await !fixture.xcode.launched && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(await fixture.xcode.launched)
    command.cancel()
    let result = await command.value
    #expect(result.status == 0)
    let report = try JSONValue.decode(Data(result.output.components(separatedBy: "hello from the app\n").last!.utf8))
    #expect(report["status"].string == "cancelled")
    #expect(report["appLaunched"] == .bool(true))
    #expect(await fixture.xcode.calls.contains(["xcrun", "simctl", "terminate", "SIM-1", "com.example.app"]))
    #expect(try fixture.history().first?.phase == .cancelled)
}

@Test @MainActor func interruptingABuildExits130() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let command = Task { await fixture.run(.build) }
    command.cancel()
    #expect(await command.value.status == 130)
}

@Test func watchOptionsParse() throws {
    #expect(try ActivityCommand.parse(.build, ["--watch"]).watch)
    #expect(try ActivityCommand.parse(.test, ["--only", "AppTests", "--watch"]).watch)
    #expect(!(try ActivityCommand.parse(.test, []).watch))
    #expect(throws: ActivityCommand.UsageError("--watch applies to lazyxcode build and test")) {
        try ActivityCommand.parse(.run, ["--watch"])
    }
    #expect(throws: ActivityCommand.UsageError("--watch can't be combined with --json")) {
        try ActivityCommand.parse(.test, ["--watch", "--json"])
    }
    #expect(throws: ActivityCommand.UsageError("--watch applies to lazyxcode build and test")) {
        try ActivityCommand.parse(.analyze, ["--watch"])
    }
    #expect(!(try ActivityCommand.parse(.analyze, ["--json"]).watch))
    #expect(ActivityCommand.help(.build).contains("--watch"))
    #expect(ActivityCommand.help(.test).contains("--watch"))
    #expect(!ActivityCommand.help(.run).contains("--watch"))
    #expect(!ActivityCommand.help(.analyze).contains("--watch"))
}

/// Waits on the main actor, where the watch loop and the activity it starts run too. Counting polls rather than wall
/// time keeps a main actor that other tests keep busy from running out the wait before that work gets its turn.
@MainActor func pollUntil(_ condition: () throws -> Bool, polls: Int = 3000) async throws {
    var remaining = polls
    while try !condition() && remaining > 0 {
        remaining -= 1
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try condition())
}

@Test @MainActor func buildWatchBuildsAgainAfterEachChangeUntilInterrupted() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    // Discovered as lazyxcode does, so the path resolves /var to /private/var as FSEvents reports it.
    let project = URL(fileURLWithPath: try fixture.container.path).deletingLastPathComponent()
    let (events, changes) = AsyncStream.makeStream(of: [String].self)
    let standard = Mutex("")
    let xcode = fixture.xcode
    let command = Task {
        await ActivityCommand.run(
            .build, ["--watch"], directory: fixture.project, client: XcodeClient(runner: xcode),
            stateRoot: fixture.state, cacheRoot: fixture.cache,
            output: ActivityCommand.Output(
                standard: { line in standard.withLock { $0 += line + "\n" } },
                error: { line in standard.withLock { $0 += line + "\n" } },
                console: { _, _ in }),
            watchEvents: { _ in events }, watchDebounce: .milliseconds(20))
    }
    func waitUntil(_ condition: () throws -> Bool) async throws { try await pollUntil(condition) }
    // Builds once at the start.
    try await waitUntil {
        standard.withLock {
            $0.contains("Build succeeded") && $0.hasSuffix("Watching for changes. Press Ctrl-C to stop.\n")
        }
    }
    #expect(standard.withLock { $0.hasPrefix("Watching \(project.path) for changes. Press Ctrl-C to stop.\n") })
    #expect(try fixture.history().map(\.phase) == [.succeeded])

    // Ignored changes start nothing. A change in the project starts a build.
    await xcode.blockBuilds()
    changes.yield([project.appendingPathComponent(".build/debug/App.o").path])
    changes.yield([project.appendingPathComponent("Sources/App.swift").path])
    try await waitUntil { try fixture.history().first?.phase == .building }
    #expect(standard.withLock { $0.contains("\nSources/App.swift changed. Starting the build...\n") })
    #expect(try fixture.history().count == 2)

    // A change during a build cancels it and builds again.
    changes.yield([project.appendingPathComponent("Sources/Model.swift").path])
    try await waitUntil { try fixture.history().count == 3 && fixture.history().first?.phase == .building }
    #expect(standard.withLock { $0.contains("\nSources/Model.swift changed. Restarting the build...\n") })
    #expect(try fixture.history().map(\.phase) == [.building, .cancelled, .succeeded])

    // Ctrl-C stops the build and the watch.
    command.cancel()
    #expect(await command.value == 130)
    #expect(try fixture.history().map(\.phase) == [.cancelled, .cancelled, .succeeded])
}

@Test @MainActor func buildWatchKeepsTheConfigurationFlagForEveryBuild() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1", configuration: "Debug")
    let preferences = try Data(contentsOf: fixture.state.appendingPathComponent("preferences.json"))
    let project = URL(fileURLWithPath: try fixture.container.path).deletingLastPathComponent()
    let (events, changes) = AsyncStream.makeStream(of: [String].self)
    let standard = Mutex("")
    let xcode = fixture.xcode
    let command = Task {
        await ActivityCommand.run(
            .build, ["--watch", "--configuration", "release"], directory: fixture.project,
            client: XcodeClient(runner: xcode), stateRoot: fixture.state, cacheRoot: fixture.cache,
            output: ActivityCommand.Output(
                standard: { line in standard.withLock { $0 += line + "\n" } },
                error: { line in standard.withLock { $0 += line + "\n" } },
                console: { _, _ in }),
            watchEvents: { _ in events }, watchDebounce: .milliseconds(20))
    }
    try await pollUntil { standard.withLock { $0.contains("Build succeeded") } }
    #expect(standard.withLock { $0.contains("Building App on iPhone 16 (18.4) in Release...") })
    changes.yield([project.appendingPathComponent("Sources/App.swift").path])
    try await pollUntil { try fixture.history().count == 2 && fixture.history().first?.phase == .succeeded }
    // Every build the watch starts uses the flag's configuration, as matched against the project.
    #expect(try fixture.history().map(\.configuration) == ["Release", "Release"])
    let builds = await xcode.calls.filter { $0.last == "build" }
    #expect(
        builds.map { Array($0.drop { $0 != "-configuration" }.prefix(2)) } == [
            ["-configuration", "Release"], ["-configuration", "Release"],
        ])
    command.cancel()
    #expect(await command.value == 130)
    // The flag doesn't change the saved choice.
    #expect(try Data(contentsOf: fixture.state.appendingPathComponent("preferences.json")) == preferences)
}

@Test @MainActor func testWatchRepeatsTheSameTestsAndRepetitionOnEveryRun() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let project = URL(fileURLWithPath: try fixture.container.path).deletingLastPathComponent()
    let (events, changes) = AsyncStream.makeStream(of: [String].self)
    let standard = Mutex("")
    let xcode = fixture.xcode
    let command = Task {
        await ActivityCommand.run(
            .test, ["--watch", "--only", "AppTests/LoginTests", "--repeat", "3", "--relaunch"],
            directory: fixture.project, client: XcodeClient(runner: xcode), stateRoot: fixture.state,
            cacheRoot: fixture.cache,
            output: ActivityCommand.Output(
                standard: { line in standard.withLock { $0 += line + "\n" } },
                error: { line in standard.withLock { $0 += line + "\n" } },
                console: { _, _ in }),
            watchEvents: { _ in events }, watchDebounce: .milliseconds(20))
    }
    func waitUntil(_ condition: () throws -> Bool) async throws { try await pollUntil(condition) }
    func waiting() -> Int { standard.withLock { $0.components(separatedBy: "Watching for changes.").count - 1 } }
    try await waitUntil { waiting() == 1 }
    changes.yield([project.appendingPathComponent("Sources/App.swift").path])
    try await waitUntil { waiting() == 2 }
    command.cancel()
    #expect(await command.value == 130)
    let tests = await xcode.calls.filter { $0.first == "xcodebuild" && $0.last == "test" }
    #expect(tests.count == 2)
    for arguments in tests {
        #expect(arguments.contains("-only-testing:AppTests/LoginTests"))
        #expect(arguments.joined(separator: " ").contains("-test-iterations 3"))
        #expect(arguments.contains("-test-repetition-relaunch-enabled"))
    }
    let history = try fixture.history()
    #expect(history.count == 2)
    #expect(history.allSatisfy { $0.repetition == TestRepetition(.fixed(3), relaunch: true) })
    #expect(history.allSatisfy { $0.testTargets == ["AppTests/LoginTests"] })
}

@Test @MainActor func cachedSimulatorThatWasDeletedIsAUsageError() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-GONE")
    let store = ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    DiscoveryCache(store: store).saveDestinations(
        [Destination(id: "SIM-GONE", name: "iPhone 15", os: "17.5", platform: "iOS Simulator")], scheme: "App")
    let result = await fixture.run(.build)
    #expect(result.status == 2)
    #expect(result.errors.contains("The destination saved for App is no longer available."))
    #expect(result.errors.contains("SIM-1"))
    // A simulator that still exists skips Xcode's slow destination list.
    try fixture.savePreferences(destination: "SIM-1")
    DiscoveryCache(store: store).saveDestinations(
        [Destination(id: "SIM-1", name: "iPhone 16", os: "18.4", platform: "iOS Simulator")], scheme: "App")
    let before = await fixture.xcode.calls.count
    #expect(await fixture.run(.build).status == 0)
    #expect(!(await fixture.xcode.calls.dropFirst(before).contains { $0.contains("-showdestinations") }))
}

@Test @MainActor func destinationNamesAskXcodeRatherThanTheCache() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let store = ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    // An older list from before the iPhone 16 with iOS 18.4 was installed.
    DiscoveryCache(store: store).saveDestinations(
        [Destination(id: "SIM-OLD", name: "iPhone 16", os: "17.5", platform: "iOS Simulator")], scheme: "App")
    #expect(await fixture.run(.build, ["--destination", "iPhone 16"]).status == 0)
    let build = try #require(await fixture.xcode.calls.first { $0.last == "build" })
    #expect(build.contains("id=SIM-1"))
}

@Test @MainActor func launchFlagsApplyOnlyToThisRun() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let directory = fixture.project.appendingPathComponent("App.xcodeproj/xcshareddata/xcschemes")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let scheme = """
        <Scheme><LaunchAction>
          <CommandLineArguments><CommandLineArgument argument="-default" isEnabled="YES"/></CommandLineArguments>
          <EnvironmentVariables><EnvironmentVariable key="MODE" value="default" isEnabled="YES"/></EnvironmentVariables>
        </LaunchAction></Scheme>
        """
    try Data(scheme.utf8).write(to: directory.appendingPathComponent("App.xcscheme"))
    let first = await fixture.run(
        .run, ["--arg", "--flag", "--arg=two words", "--env", "MODE=one=two", "--env=EMPTY="])
    #expect(first.status == 0)
    let second = await fixture.run(.run)
    #expect(second.status == 0)
    let launches = await fixture.xcode.calls.filter { $0.starts(with: ["xcrun", "simctl", "launch"]) }
    #expect(
        launches.map { Array($0.dropFirst(6)) } == [
            ["com.example.app", "-default", "--flag", "two words"], ["com.example.app", "-default"],
        ])
    #expect(
        await fixture.xcode.environments == [
            ["SIMCTL_CHILD_MODE": "one=two", "SIMCTL_CHILD_EMPTY": ""], ["SIMCTL_CHILD_MODE": "default"],
        ])
    for value in ["NO_EQUALS", "=empty", "BAD KEY=value"] {
        #expect(throws: ActivityCommand.UsageError.self) { try ActivityCommand.parse(.run, ["--env", value]) }
    }
    #expect(throws: ActivityCommand.UsageError.self) { try ActivityCommand.parse(.test, ["--arg", "arg"]) }
}
