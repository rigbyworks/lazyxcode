import Foundation
import Synchronization
import Testing

@testable import LazyXcodeCore

actor BlockingRunner: CommandRunning {
    var calls: [[String]] = []
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        calls.append([executable] + arguments)
        output?(Data("CompileSwift App.swift\n".utf8))
        try await Task.sleep(for: .seconds(60))
        return Data()
    }
}

@Test @MainActor func duplicateBuildsAreRejectedAndDifferentDestinationsRunConcurrently() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let runner = BlockingRunner()
    let manager = try BuildManager(store: fixture.store, client: XcodeClient(runner: runner))
    let phone = Destination(id: "phone", name: "Phone")
    let first = try await manager.start(
        container: fixture.container, scheme: "App", destination: phone, operation: .test)
    do {
        _ = try await manager.start(container: fixture.container, scheme: "App", destination: phone, operation: .build)
        Issue.record("Duplicate build was accepted")
    } catch is AppError {}
    let second = try await manager.start(
        container: fixture.container, scheme: "App", destination: Destination(id: "other", name: "Other"),
        operation: .build)
    #expect(first != second)
    #expect(manager.records.filter { $0.phase.active }.count == 2)
    // Concurrent builds need separate DerivedData. Each holds its own slot.
    #expect(
        Set(manager.records.map(\.derivedDataKey))
            == [fixture.store.derivedData(slot: 0).path, fixture.store.derivedData(slot: 1).path])
    await manager.shutdown()
    #expect(manager.records.allSatisfy { $0.phase == .cancelled })
    #expect(!manager.active)
}

@Test func commandArgumentsDoNotInvokeAShellAndPreserveTestScope() {
    let container = Container(kind: .workspace, name: "App", path: "/Some App.xcworkspace")
    var record = BuildRecord(
        container: container, scheme: "App $(touch nope)", destination: Destination(id: "phone", name: "Phone"),
        operation: .test, derivedData: "/cache path", logPath: "/log")
    record.coverage = false
    record.testTargets = ["AppTests/Suite/test()"]
    record.resultBundlePath = "/result path/Tests.xcresult"
    let arguments = XcodeClient().arguments(for: record)
    #expect(arguments.contains("App $(touch nope)"))
    #expect(arguments.contains("-only-testing:AppTests/Suite/test()"))
    #expect(arguments.contains("NO"))
    #expect(arguments.last == "test")
    record.operation = .discoverTests
    record.enumerationPath = "/tests.json"
    #expect(XcodeClient().arguments(for: record).contains("-enumerate-tests"))
    #expect(!XcodeClient().arguments(for: record).contains("-resultBundlePath"))
}

@Test func runnerCapturesOutputAndReportsFailure() async throws {
    let runner = CommandRunner()
    #expect(try await runner.run("/bin/echo", ["hello world"]) == Data("hello world\n".utf8))
    do {
        try await runner.run("/bin/sh", ["-c", "echo useful-error >&2; exit 7"])
        Issue.record("Expected command failure")
    } catch { #expect(error.localizedDescription.contains("useful-error")) }
}

@Test(arguments: [
    "echo ready; sleep 60",
    // Like SwiftPM's git, the child leads its own process group, and here it holds the pipe too.
    "/usr/bin/perl -e '$| = 1; setpgrp(0, 0); print qq(ready\\n); sleep 60' & wait",
    "trap 'exit 0' TERM; /bin/sh -c 'trap \"\" TERM; echo ready; exec sleep 10' & wait",
])
func runnerCancellationTerminatesProcessAndDrainsPipe(script: String) async throws {
    let started = Mutex(false)
    let task = Task {
        try await CommandRunner().run(
            "/bin/sh", ["-c", script], output: { _ in started.withLock { $0 = true } })
    }
    let deadline = Date().addingTimeInterval(5)
    while !started.withLock({ $0 }) && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(started.withLock { $0 })
    let stop = Date()
    task.cancel()
    do {
        _ = try await task.value
        Issue.record("Expected cancellation")
    } catch { #expect(error is CancellationError) }
    #expect(Date().timeIntervalSince(stop) < 5)
}

@Test(arguments: [LazyXcodeCore.Operation.test, .discoverTests]) @MainActor
func simulatorTestsBootAndOpenDeviceBeforeXcodebuild(operation: LazyXcodeCore.Operation) async throws {
    actor Runner: CommandRunning {
        var calls: [[String]] = []
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            calls.append([executable] + arguments)
            if executable == "xcode-select" { return Data("/fixture/Xcode.app/Contents/Developer\n".utf8) }
            return Data()
        }
    }
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let runner = Runner()
    let manager = try BuildManager(store: fixture.store, client: XcodeClient(runner: runner))
    _ = try await manager.start(
        container: fixture.container, scheme: "App",
        destination: Destination(id: "phone", name: "Phone", platform: "iOS Simulator"), operation: operation)
    let deadline = Date().addingTimeInterval(5)
    while manager.active && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!manager.active)
    let calls = await runner.calls
    let boot = try #require(calls.firstIndex { $0.contains("boot") })
    let open = try #require(calls.firstIndex { $0.first == "open" })
    let ready = try #require(calls.firstIndex { $0.contains("bootstatus") })
    let build = try #require(calls.firstIndex { $0.first == "xcodebuild" })
    #expect(boot < open && open < ready && ready < build)
    #expect(manager.records.first?.phase == .succeeded)
    await manager.shutdown()
}

@Test func commandRunnerConfiguresUnbufferedChildOutput() async throws {
    let output = String(decoding: try await CommandRunner().run("/usr/bin/env", []), as: UTF8.self)
    for key in ["NSUnbufferedIO", "SIMCTL_CHILD_NSUnbufferedIO", "DEVICECTL_CHILD_NSUnbufferedIO"] {
        #expect(output.contains(key + "=YES"))
    }
}

@Test func successfulCommandOutputExcludesStderrWarnings() async throws {
    let data = try await CommandRunner().run("/bin/sh", ["-c", "echo warning >&2; echo '{\"devices\":{}}'"])
    #expect(try JSONValue.decode(data)["devices"] == .object([:]))
}

/// A Mac app with a real executable that waits to be quit, built into `directory`, and an `open` that starts it the
/// way Launch Services does.
private actor OpenedMacApp: CommandRunning {
    let directory: URL
    var app: Process?
    var opened: [String]?
    var output: URL?
    init(directory: URL) { self.directory = directory }
    nonisolated var appPath: String { directory.appendingPathComponent("App.app").path }
    nonisolated var executable: String { appPath + "/Contents/MacOS/App" }

    func build() async throws {
        let contents = directory.appendingPathComponent("App.app/Contents")
        try FileManager.default.createDirectory(
            at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleExecutable": "App", "CFBundleIdentifier": "com.example.App"], format: .xml,
            options: 0
        ).write(to: contents.appendingPathComponent("Info.plist"))
        let source = directory.appendingPathComponent("app.c")
        try "#include <unistd.h>\nint main(void) { sleep(120); return 0; }\n".write(
            to: source, atomically: true, encoding: .utf8)
        try await CommandRunner().run("xcrun", ["clang", "-o", executable, source.path])
    }

    /// Starts a copy of the app outside any run.
    func start() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        try process.run()
        return process
    }

    func prints(_ text: String) throws {
        let file = try FileHandle(forWritingTo: try #require(output))
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: Data(text.utf8))
    }

    func quit() async {
        app?.terminate()
        // `waitUntilExit()` runs the current thread's run loop, which on a concurrency thread can miss the exit
        // and wait forever.
        while app?.isRunning == true { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        if arguments.contains("-showBuildSettings") {
            let settings = [
                "WRAPPER_EXTENSION": "app", "PRODUCT_BUNDLE_IDENTIFIER": "com.example.App",
                "FULL_PRODUCT_NAME": "App.app", "TARGET_BUILD_DIR": directory.path,
            ]
            return try JSONSerialization.data(withJSONObject: [["buildSettings": settings]])
        }
        guard executable == "open" else { return Data() }
        opened = arguments
        self.output = URL(fileURLWithPath: arguments[try #require(arguments.firstIndex(of: "--stdout")) + 1])
        try prints("hello\n")
        app = try start()
        return Data()
    }
}

@Test @MainActor func macAppsOpenedOnTheirOwnRecordTheirOutputUntilTheyQuit() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let app = OpenedMacApp(directory: fixture.root)
    try await app.build()
    // A copy that an earlier run left open would only be brought forward by `open`.
    let previous = try await app.start()
    let manager = try BuildManager(store: fixture.store, client: XcodeClient(runner: app))
    let mac = Destination(id: "mac", name: "My Mac", platform: "macOS")
    let id = try await manager.start(container: fixture.container, scheme: "App", destination: mac, operation: .run)
    let deadline = Date().addingTimeInterval(20)
    while await app.app == nil && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!previous.isRunning)
    // The app opens through Launch Services, with both streams in one file and unbuffered `print` output.
    let opened = try #require(await app.opened)
    #expect(opened == ["--env", "NSUnbufferedIO=YES", "--stdout", opened[3], "--stderr", opened[3], app.appPath])
    // Once the app has opened, its DerivedData slot is free for other builds while it runs.
    var lease: SlotLease?
    while lease == nil && Date() < deadline {
        lease = try SlotLease.acquire(fixture.store.derivedData(slot: 0), recordsUse: false)
        if lease == nil { try await Task.sleep(for: .milliseconds(10)) }
    }
    #expect(lease != nil)
    lease?.release()
    // The run lasts as long as the app.
    try await app.prints("second\n")
    try await Task.sleep(for: .milliseconds(300))
    #expect(manager.records.first?.phase == .running)
    try await app.prints("last\n")
    await app.quit()
    await manager.wait(id)
    let record = try #require(manager.records.first)
    #expect(record.phase == .succeeded)
    let history = ActivityHistory(store: fixture.store, client: XcodeClient(runner: app))
    let console = try history.console(of: record, lines: 10)
    #expect(console.lines.map { String(decoding: $0, as: UTF8.self) } == ["hello\n", "second\n", "last\n"])
    #expect(!FileManager.default.fileExists(atPath: opened[3]))
}

@Test @MainActor func stoppingAMacAppRunLeavesTheAppOpenAndKeepsItsOutput() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let app = OpenedMacApp(directory: fixture.root)
    try await app.build()
    let manager = try BuildManager(store: fixture.store, client: XcodeClient(runner: app))
    let mac = Destination(id: "mac", name: "My Mac", platform: "macOS")
    let id = try await manager.start(container: fixture.container, scheme: "App", destination: mac, operation: .run)
    let deadline = Date().addingTimeInterval(20)
    while await app.app == nil && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try await app.prints("second\n")
    try await Task.sleep(for: .milliseconds(300))
    manager.cancel(id)
    await manager.wait(id)
    #expect(await app.app?.isRunning == true)
    // The app keeps writing to its output file. What was recorded is freed, and the file stays where it can be seen.
    let file = XcodeClient.macOutputFile(app.appPath)
    defer { try? FileManager.default.removeItem(at: file) }
    #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int == 0)
    try await app.prints("after\n")
    #expect(try String(contentsOf: file, encoding: .utf8) == "after\n")
    await app.quit()
    let record = try #require(manager.records.first)
    #expect(record.phase == .cancelled)
    // The app is still open, so the run doesn't say it stopped.
    #expect(record.error == MacAppLeftOpen.message)
    let history = ActivityHistory(store: fixture.store, client: XcodeClient(runner: app))
    let console = try history.console(of: record, lines: 10)
    #expect(console.lines.map { String(decoding: $0, as: UTF8.self) } == ["hello\n", "second\n"])
    let report = await history.report(record)
    #expect(report.exitCode == 0)
    #expect(report.conciseText().contains("Stopped recording the app after "))
    #expect(!report.conciseText().contains("App stopped"))
}

@Test func launchOptionsReachDeviceAndBothMacLaunchPaths() async throws {
    actor Runner: CommandRunning {
        var calls: [[String]] = []
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            calls.append([executable] + arguments)
            return Data()
        }
    }
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let log = try ActivityLog(url: fixture.store.logURL(id: "launch"))
    let product = Product(appPath: fixture.root.appendingPathComponent("Demo.app").path, bundleID: "example.demo")
    let runner = Runner()
    let client = XcodeClient(runner: runner)
    var options = LaunchOptions()
    options.arguments = ["-mode", "two words"]
    options.environment = ["MODE": "a=\"b\""]
    let device = Destination(id: "phone", name: "Phone", physical: true)
    try await client.launch(product, on: device, log: log, options: options)
    let deviceCall = try #require(await runner.calls.first)
    let flag = try #require(deviceCall.firstIndex(of: "--environment-variables"))
    #expect(
        try JSONDecoder().decode([String: String].self, from: Data(deviceCall[flag + 1].utf8)) == options.environment)
    #expect(Array(deviceCall.suffix(3)) == ["example.demo", "-mode", "two words"])

    let mac = Destination(id: "mac", name: "My Mac", platform: "macOS")
    try await client.launch(product, on: mac, log: log, options: options)
    let open = try #require(await runner.calls.last)
    #expect(open.starts(with: ["open", "--env", "MODE=a=\"b\"", "--env", "NSUnbufferedIO=YES"]))
    #expect(Array(open.suffix(4)) == [product.appPath, "--args", "-mode", "two words"])

    // A stand-in executable prints only its own arguments and the requested variable.
    let contents = URL(fileURLWithPath: product.appPath).appendingPathComponent("Contents")
    let executable = contents.appendingPathComponent("MacOS/Demo")
    try FileManager.default.createDirectory(
        at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Demo"], format: .xml, options: 0)
        .write(to: contents.appendingPathComponent("Info.plist"))
    try Data("#!/bin/sh\nprintf '%s|%s|%s' \"$1\" \"$2\" \"$MODE\"\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    try await XcodeClient().launch(product, on: mac, log: log, options: options, console: { _ in })
    #expect(log.snapshot().text == "-mode|two words|a=\"b\"")
}
