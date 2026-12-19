import Foundation
import Synchronization
import Testing

@testable import LazyXcodeCore

/// Real crash reports from a smoke app that force-unwraps nil (`Smoke.swift:9`) two seconds after launch, on a
/// simulator and on the Mac, and that throws an NSException on the Mac. Personal details are removed.
enum CrashFixture: String {
    case simulator = "Smoke-simulator.ips"
    case mac = "Smoke-mac.ips"
    case macException = "Smoke-mac-exception.ips"

    static let simulatorID = "0DA2536A-F029-49F2-A593-14FDD3000CA4"
    static let bundleID = "com.rigbyworks.crash939.smoke"

    var url: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(rawValue)")
    }
    var data: Data { get throws { try Data(contentsOf: url) } }
    func report() throws -> CrashReport { try #require(CrashReport(data: data, path: url.path)) }
    /// When the report says the app started.
    func launched() throws -> Date { try #require(report().launched) }

    /// The report as if the app had started at `launched`, in `directory`.
    func copy(to directory: URL, launched: Date, name: String? = nil) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSS Z"
        var text = String(decoding: try data, as: UTF8.self)
        text = text.replacingOccurrences(
            of: #""procLaunch": "[^"]+""#, with: #""procLaunch": "\#(formatter.string(from: launched))""#,
            options: .regularExpression)
        text = text.replacingOccurrences(
            of: #""captureTime": "[^"]+""#,
            with: #""captureTime": "\#(formatter.string(from: launched.addingTimeInterval(2)))""#,
            options: .regularExpression)
        let url = directory.appendingPathComponent(name ?? rawValue)
        try Data(text.utf8).write(to: url)
        return url
    }
}

private let simulator = Destination(id: CrashFixture.simulatorID, name: "iPhone 17", platform: "iOS Simulator")
private let mac = Destination(id: "mac", name: "My Mac", platform: "macOS")

@Test func readsASimulatorCrashReport() throws {
    let report = try CrashFixture.simulator.report()
    #expect(report.bundleID == CrashFixture.bundleID)
    #expect(report.processName == "Smoke")
    #expect(report.exceptionType == "EXC_BREAKPOINT (SIGTRAP)")
    #expect(report.terminationReason == "Namespace SIGNAL, Code 5, Trace/BPT trap: 5")
    #expect(report.crashedThread == 0)
    #expect(report.threadName == "com.apple.main-thread")
    #expect(try report.launched == CrashReport.date("2026-12-19 03:08:41.0201 -0600"))
    let frames = report.summaryFrames(appBundle: "Smoke.app")
    #expect(frames[0].image == "libswiftCore.dylib")
    #expect(!frames[0].inApp)
    #expect(frames[0].symbol?.hasSuffix("_assertionFailure(_:_:file:line:flags:) + 468") == true)
    // The report has only the file's name. Symbolication finds its path.
    #expect(
        frames[2]
            == CrashSummary.Frame(
                index: 2, image: "Smoke.debug.dylib", symbol: "closure #1 in crashSoon()", file: "Smoke.swift",
                line: 9, inApp: true))
    #expect(frames[3].file == nil)
    #expect(frames.filter(\.inApp).map(\.index) == [2, 3, 17, 18])
}

@Test func readsTheExceptionBacktraceOfAnUncaughtException() throws {
    let report = try CrashFixture.macException.report()
    #expect(report.exceptionType == "EXC_CRASH (SIGABRT)")
    #expect(report.threadName == "Last exception backtrace")
    #expect(
        report.messages == [
            "NSRangeException: *** -[__NSArray0 objectAtIndex:]: index 1 beyond bounds for empty array",
            "abort() called",
        ])
    let frames = report.summaryFrames(appBundle: "Smoke.app")
    #expect(
        frames.prefix(4).map(\.symbol) == [
            "__exceptionPreprocess + 164", "objc_exception_throw + 88", "CFArrayApply", "closure #1 in crashSoon()",
        ])
    #expect(frames[3].inApp && frames[3].line == 9)
}

@Test func otherReportsAreNotCrashes() {
    #expect(CrashReport(data: Data(#"{"bug_type":"288","name":"Smoke"}"#.utf8) + Data("\n{}".utf8), path: "x") == nil)
    #expect(CrashReport(data: Data("not a report".utf8), path: "x") == nil)
    // A report still being written.
    #expect(CrashReport(data: Data(#"{"bug_type":"309"}"#.utf8) + Data("\n{\"procName\":".utf8), path: "x") == nil)
}

@Test func aReportMatchesOnlyTheRunThatLaunchedTheApp() throws {
    let report = try CrashFixture.simulator.report()
    let launched = try CrashFixture.simulator.launched()
    let product = Product(
        appPath: "/DerivedData/Build/Products/Debug-iphonesimulator/Smoke.app", bundleID: CrashFixture.bundleID)
    #expect(report.matches(product, on: simulator, launchedAt: launched.addingTimeInterval(-3)))
    // A crash of an earlier run of the same app.
    #expect(!report.matches(product, on: simulator, launchedAt: launched.addingTimeInterval(10)))
    // A previous run's copy that started just before this launch and crashed before it.
    var earlier = report
    earlier.captured = launched.addingTimeInterval(1)
    #expect(!earlier.matches(product, on: simulator, launchedAt: launched.addingTimeInterval(1.5)))
    #expect(earlier.matches(product, on: simulator, launchedAt: launched.addingTimeInterval(0.5)))
    // A copy that a later run launched after replacing this run's.
    #expect(
        !report.matches(
            product, on: simulator, launchedAt: launched.addingTimeInterval(-3),
            endedAt: launched.addingTimeInterval(-1)))
    #expect(
        report.matches(
            product, on: simulator, launchedAt: launched.addingTimeInterval(-3), endedAt: launched.addingTimeInterval(1)
        ))
    // The same app on another simulator, or another app.
    #expect(!report.matches(product, on: Destination(id: "OTHER", name: "iPhone"), launchedAt: launched))
    #expect(
        !report.matches(
            Product(appPath: product.appPath, bundleID: "com.example.other"), on: simulator, launchedAt: launched))
    // Physical devices keep their reports.
    #expect(
        !report.matches(
            product, on: Destination(id: CrashFixture.simulatorID, name: "iPhone", physical: true), launchedAt: launched
        ))
}

@Test func macReportsMatchTheAppBundleThroughTheirRedactedPath() throws {
    // macOS replaces part of the path with `*` and a home folder's name with USER.
    #expect(CrashReport.path("/tmp/*/Smoke.app/Contents/MacOS/Smoke", matches: "/tmp/build/Debug/Smoke.app"))
    #expect(
        CrashReport.path(
            "/Users/USER/Library/Developer/Xcode/DerivedData/*/Smoke.app/Contents/MacOS/Smoke",
            matches: "/Users/someone/Library/Developer/Xcode/DerivedData/Smoke-abc/Build/Products/Debug/Smoke.app"))
    #expect(!CrashReport.path("/tmp/*/Smoke.app/Contents/MacOS/Smoke", matches: "/Users/someone/Smoke.app"))
    #expect(!CrashReport.path("/tmp/*/Smoke.app/Contents/MacOS/Smoke", matches: "/tmp/build/Other.app"))
    #expect(!CrashReport.path("/Applications/Smoke.app/Contents/MacOS/Smoke", matches: "/tmp/build/Smoke.app"))
    // A Mac app that Launch Services opened from /tmp runs from /private/tmp.
    let app = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/Smoke.app")
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
    let linked = "/tmp/lazyxcode-crash-\(UUID().uuidString)"
    try FileManager.default.createSymbolicLink(
        atPath: linked, withDestinationPath: app.deletingLastPathComponent().path)
    defer { try? FileManager.default.removeItem(atPath: linked) }
    let real = try #require(realpath(app.path, nil).map { String(cString: $0) })
    #expect(real.hasPrefix("/private/"))
    #expect(CrashReport.path(real + "/Contents/MacOS/Smoke", matches: linked + "/Smoke.app"))
    let report = try CrashFixture.mac.report()
    let launched = try CrashFixture.mac.launched()
    let product = Product(appPath: "/tmp/checkout/Build/Products/Debug/Smoke.app", bundleID: CrashFixture.bundleID)
    #expect(report.matches(product, on: mac, launchedAt: launched))
    #expect(!report.matches(product, on: simulator, launchedAt: launched))
    // A copy of the app built in another checkout.
    #expect(
        !report.matches(
            Product(appPath: "/Users/someone/Smoke.app", bundleID: CrashFixture.bundleID), on: mac, launchedAt: launched
        ))
}

@Test func findsTheNewestReportOfTheRunAmongOthers() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let launched = Date()
    // Another app's crash, a report of this app on the Mac, and one still being written.
    _ = try CrashFixture.mac.copy(to: directory, launched: launched)
    try Data((#"{"bug_type":"309","name":"Smoke"}"# + "\n{\"procName\":").utf8).write(
        to: directory.appendingPathComponent("Smoke-partial.ips"))
    try Data("{}".utf8).write(to: directory.appendingPathComponent("notes.txt"))
    let product = Product(appPath: "/DerivedData/Smoke.app", bundleID: CrashFixture.bundleID)
    var examined = Set<String>()
    #expect(
        XcodeClient.findCrashReport(
            in: directory, of: product, on: simulator, launchedAt: launched, examined: &examined) == nil)
    #expect(examined.count == 1)
    let expected = try CrashFixture.simulator.copy(to: directory, launched: launched.addingTimeInterval(1))
    let found = XcodeClient.findCrashReport(
        in: directory, of: product, on: simulator, launchedAt: launched, examined: &examined)
    #expect(found?.path == expected.path)
}

/// Answers `atos` and `dwarfdump` as they do for the smoke app's debug build.
actor SymbolRunner: CommandRunning {
    var calls: [[String]] = []
    let uuid: String
    let source: String
    init(uuid: String, source: String) {
        self.uuid = uuid
        self.source = source
    }
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        calls.append([executable] + arguments)
        if arguments.first == "dwarfdump" { return Data("UUID: \(uuid) (arm64) \(arguments.last!)\n".utf8) }
        guard arguments.first == "atos", let start = arguments.firstIndex(of: "--offset") else { return Data() }
        let lines = arguments[(start + 1)...].enumerated().map { index, _ in
            index == 0
                ? "closure #1 in crashSoon() (in Smoke.debug.dylib) (\(source):9)"
                : index == 1
                    ? "thunk for @escaping @callee_guaranteed () -> () (in Smoke.debug.dylib) (/<compiler-generated>:0)"
                    : "0x1000 (in Smoke.debug.dylib)"
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }
}

@Test func symbolicatesTheAppsFramesWithFullSourcePaths() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let app = directory.appendingPathComponent("Build/Products/Debug-iphonesimulator/Smoke.app")
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    try Data().write(to: app.appendingPathComponent("Smoke.debug.dylib"))
    let reports = directory.appendingPathComponent("DiagnosticReports")
    try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
    let launched = Date()
    let report = try CrashFixture.simulator.copy(to: reports, launched: launched.addingTimeInterval(0.5))
    let parsed = try CrashFixture.simulator.report()
    let image = try #require(parsed.images.first { $0.name == "Smoke.debug.dylib" })
    let source = directory.appendingPathComponent("Smoke.swift").path
    let runner = SymbolRunner(uuid: image.uuid.uppercased(), source: source)
    let client = XcodeClient(
        runner: runner,
        crashReports: CrashReportSettings(directory: reports, unknownWait: .seconds(2), pollInterval: .milliseconds(20))
    )
    let product = Product(appPath: app.path, bundleID: CrashFixture.bundleID)
    let crash = try #require(
        try await client.crash(
            of: product, on: simulator, launchedAt: launched, endedAt: .distantFuture, ending: .unknown))
    #expect(crash.reportPath == report.path)
    #expect(crash.exceptionType == "EXC_BREAKPOINT (SIGTRAP)")
    #expect(crash.exitStatus == nil)
    #expect(crash.frames[2].file == source)
    #expect(crash.frames[2].line == 9)
    #expect(crash.frames[3].file == nil)
    #expect(crash.frames[3].symbol == "thunk for @escaping @callee_guaranteed () -> ()")
    // Unresolved frames keep the report's symbol.
    #expect(crash.frames[17].symbol == parsed.summaryFrames(appBundle: "Smoke.app")[17].symbol)
    #expect(crash.headline == "EXC_BREAKPOINT (SIGTRAP) at Smoke.swift:9")
    // Return addresses are looked up one byte back, inside their call.
    let atos = try #require(await runner.calls.first { $0.dropFirst().first == "atos" })
    #expect(atos.contains("-arch") && atos.contains("arm64"))
    #expect(atos.last(where: { $0.hasPrefix("0x") }) != nil)
    #expect(atos.contains("0x" + String(parsed.frames[2].imageOffset - 1, radix: 16)))
    #expect(atos.contains(app.appendingPathComponent("Smoke.debug.dylib").path))

    let text = crash.detailLines
    #expect(text.contains("Termination: Namespace SIGNAL, Code 5, Trace/BPT trap: 5"))
    #expect(text.contains("Thread 0 crashed (com.apple.main-thread):"))
    #expect(
        text.contains {
            $0.hasPrefix("▸  2  Smoke.debug.dylib") && $0.hasSuffix("closure #1 in crashSoon() at \(source):9")
        })
    #expect(text.contains { $0.hasPrefix("   0  libswiftCore.dylib") })
    #expect(text.last == "Crash report: \(report.path)")
}

@Test func aBinaryRebuiltSinceTheCrashIsNotUsed() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let app = directory.appendingPathComponent("Smoke.app")
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    try Data().write(to: app.appendingPathComponent("Smoke.debug.dylib"))
    let runner = SymbolRunner(uuid: "00000000-0000-0000-0000-000000000000", source: "/x.swift")
    let report = try CrashFixture.simulator.report()
    let crash = await XcodeClient(runner: runner).summary(
        of: report, product: Product(appPath: app.path, bundleID: CrashFixture.bundleID), ending: .unknown)
    #expect(await !runner.calls.contains { $0.dropFirst().first == "atos" })
    // The report's own file name and line remain.
    #expect(crash.frames[2].file == "Smoke.swift" && crash.frames[2].line == 9)
}

@Test func aSignalWithoutAReportStillCountsAsACrash() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = CrashReportSettings(
        directory: directory, signaledWait: .milliseconds(200), unknownWait: .milliseconds(200),
        pollInterval: .milliseconds(20))
    let client = XcodeClient(runner: SymbolRunner(uuid: "", source: ""), crashReports: settings)
    let product = Product(appPath: "/tmp/Smoke.app", bundleID: CrashFixture.bundleID)
    let crash = try #require(
        try await client.crash(
            of: product, on: mac, launchedAt: Date(), endedAt: .distantFuture, ending: .signaled(SIGSEGV)))
    #expect(crash.exitStatus == "signal 11 (SIGSEGV)")
    #expect(crash.reportPath == nil)
    #expect(crash.headline == "signal 11 (SIGSEGV)")
    #expect(crash.detailLines == ["No crash report found."])
    #expect(crash.logText == "[lazyxcode] App crashed: signal 11 (SIGSEGV)\nNo crash report found.\n")
    // An app that exited on its own, or with a status, didn't crash.
    #expect(
        try await client.crash(
            of: product, on: simulator, launchedAt: Date(), endedAt: .distantFuture, ending: .unknown) == nil)
    let clock = ContinuousClock()
    let start = clock.now
    #expect(
        try await client.crash(of: product, on: mac, launchedAt: Date(), endedAt: .distantFuture, ending: .exited(0))
            == nil)
    #expect(clock.now - start < .milliseconds(100))
    // Signals that quit an app, such as Force Quit's SIGKILL or SIGTERM from another run, aren't crashes.
    for signal in [SIGTERM, SIGKILL, SIGINT, SIGHUP] {
        #expect(
            try await client.crash(
                of: product, on: mac, launchedAt: Date(), endedAt: .distantFuture, ending: .signaled(signal)) == nil)
    }
    #expect(
        !XcodeClient.mightHaveCrashed(on: Destination(id: "phone", name: "iPhone", physical: true), ending: .unknown))
}

@Test func atosOutputIsParsed() {
    #expect(
        XcodeClient.parseAtos("closure #1 in crashSoon() (in Smoke.debug.dylib) (/src/App/Smoke.swift:9)")
            == .init(symbol: "closure #1 in crashSoon()", file: "/src/App/Smoke.swift", line: 9))
    #expect(
        XcodeClient.parseAtos("ContentView.body.getter (in App) (/src/My App (Beta)/ContentView.swift:120)")
            == .init(symbol: "ContentView.body.getter", file: "/src/My App (Beta)/ContentView.swift", line: 120))
    #expect(
        XcodeClient.parseAtos(
            "thunk for @escaping @callee_guaranteed () -> () (in Smoke.debug.dylib) (/<compiler-generated>:0)")
            == .init(symbol: "thunk for @escaping @callee_guaranteed () -> ()"))
    #expect(XcodeClient.parseAtos("main (in App) + 20") == .init(symbol: "main"))
    #expect(XcodeClient.parseAtos("0x0000183b (in Smoke.debug.dylib)") == nil)
    #expect(XcodeClient.parseAtos("") == nil)
}

@Test func theCrashSectionOfALogBecomesTheOutputPanesCrashSummary() throws {
    let crash = CrashSummary(
        exceptionType: "EXC_BAD_ACCESS (SIGSEGV)", exceptionSubtype: "KERN_INVALID_ADDRESS at 0x0000000000000000",
        terminationReason: "Namespace SIGNAL, Code 11, Segmentation fault: 11", crashedThread: 0,
        threadName: "com.apple.main-thread",
        frames: [
            .init(
                index: 0, image: "App.debug.dylib", symbol: "Model.load()", file: "/src/App/Model.swift", line: 42,
                inApp: true),
            .init(index: 1, image: "SwiftUI", symbol: "ViewGraph.update + 12"),
        ], reportPath: "/Users/me/Library/Logs/DiagnosticReports/App-2026-12-19-030843.ips")
    let log =
        "[lazyxcode 2026-12-19T09:00:00Z] running\nhello\n\n\(AppConsole.appExitedLine)\n" + crash.logText
        + "\n[lazyxcode 2026-12-19T09:00:05Z] crashed: \(crash.headline)\n"
    var summary = BuildOutput()
    summary.append(Data(log.utf8))
    summary.finish()
    let text = summary.text(phase: .crashed)
    #expect(
        text.hasSuffix(
            """
            APP CONSOLE
            hello

            CRASH
              EXC_BAD_ACCESS (SIGSEGV)
              Exception: KERN_INVALID_ADDRESS at 0x0000000000000000
              Termination: Namespace SIGNAL, Code 11, Segmentation fault: 11
              Thread 0 crashed (com.apple.main-thread):
              ▸ 0  App.debug.dylib  Model.load() at Model.swift:42
                1  SwiftUI          ViewGraph.update + 12
              Crash report: /Users/me/Library/Logs/DiagnosticReports/App-2026-12-19-030843.ips
            """))
    #expect(
        summary.crashLocations == [
            "  ▸ 0  App.debug.dylib  Model.load() at Model.swift:42": CodeLocation(
                file: "/src/App/Model.swift", line: 42)
        ])
    // While the run looks for a report, the pane says so.
    var waiting = BuildOutput()
    waiting.append(Data("[lazyxcode 2026-12-19T09:00:00Z] running\nhello\n\(AppConsole.appExitedLine)\n".utf8))
    #expect(waiting.text(phase: .running).hasSuffix("hello\n\nApp exited. Looking for a crash report..."))

    // The app's console is only what the app printed.
    var console = AppConsole()
    let lines = console.feed(Data(log.utf8)).map { String(decoding: $0, as: UTF8.self) }
    #expect(lines == ["hello\n"])
    #expect(console.ended && console.endPhase == .crashed)
    #expect(console.endError == "EXC_BAD_ACCESS (SIGSEGV) at Model.swift:42")
}

@Test func aCrashedRunReportsItsCrash() throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    var record = fixture.record()
    record.operation = .run
    record.phase = .crashed
    record.finishedAt = record.startedAt.addingTimeInterval(3)
    let crash = CrashSummary(
        exceptionType: "EXC_BREAKPOINT (SIGTRAP)", terminationReason: "Namespace SIGNAL, Code 5, Trace/BPT trap: 5",
        crashedThread: 0,
        frames: [.init(index: 0, image: "App", symbol: "f()", file: "/src/f.swift", line: 3, inApp: true)],
        reportPath: "/reports/App.ips")
    record.crash = crash
    record.error = crash.headline
    let report = ActivityReport(record: record, summary: BuildOutput(), appLaunched: true)
    #expect(report.exitCode == 1)
    #expect(report.status == .crashed)
    let json = try JSONValue.decode(Data(report.json.utf8))
    #expect(json["status"].string == "crashed")
    #expect(json["crash"]["reportPath"].string == "/reports/App.ips")
    #expect(json["crash"]["exceptionType"].string == "EXC_BREAKPOINT (SIGTRAP)")
    #expect(json["crash"]["frames"].array.first?["file"].string == "/src/f.swift")
    #expect(json["crash"]["frames"].array.first?["inApp"].bool == true)
    let text = report.conciseText()
    #expect(text.contains("App crashed after 3.0s: EXC_BREAKPOINT (SIGTRAP)\nTermination: "))
    #expect(text.contains("▸ 0  App  f() at /src/f.swift:3\nCrash report: /reports/App.ips"))
    // Saved in the history, so `last` in another process reports it.
    let saved = try fixture.store.save([record], owned: [record.id])
    #expect(saved.first?.crash == crash)
    #expect(try fixture.store.load().first?.crash == crash)
}

@Test func aSignalStopsACommandWithACommandSignaledError() async throws {
    do {
        try await CommandRunner().run("/bin/sh", ["-c", "kill -SEGV $$"])
        Issue.record("The command didn't fail")
    } catch let error as CommandSignaled {
        #expect(error.signal == SIGSEGV)
        #expect(error.localizedDescription.hasPrefix("/bin/sh was stopped by signal 11 (SIGSEGV):"))
    }
    // An exit status is still an exit status.
    await #expect(throws: AppError.self) { try await CommandRunner().run("/bin/sh", ["-c", "exit 3"]) }
}

/// Builds and runs the smoke app on a simulator. When `crashes`, the app leaves a crash report as it exits.
private actor CrashingApp: CommandRunning {
    let reports: URL
    let appPath: String
    let crashes: Bool
    init(reports: URL, appPath: String, crashes: Bool) {
        self.reports = reports
        self.appPath = appPath
        self.crashes = crashes
    }
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        if arguments.contains("-showBuildSettings") {
            let product = URL(fileURLWithPath: appPath)
            return Data(
                #"[{"buildSettings":{"WRAPPER_EXTENSION":"app","PRODUCT_BUNDLE_IDENTIFIER":"\#(CrashFixture.bundleID)","FULL_PRODUCT_NAME":"\#(product.lastPathComponent)","TARGET_BUILD_DIR":"\#(product.deletingLastPathComponent().path)"}}]"#
                    .utf8)
        }
        if arguments.starts(with: ["simctl", "launch"]) {
            output?(Data("about to crash\n".utf8))
            if crashes { _ = try CrashFixture.simulator.copy(to: reports, launched: Date()) }
        }
        return Data()
    }
}

@Test @MainActor func aRunWhoseAppCrashesEndsAsCrashedWithItsCrash() async throws {
    for crashes in [true, false] {
        let fixture = try TemporaryProject()
        defer { fixture.remove() }
        let reports = fixture.root.appendingPathComponent("DiagnosticReports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let runner = CrashingApp(
            reports: reports, appPath: fixture.root.appendingPathComponent("Products/Smoke.app").path,
            crashes: crashes)
        let settings = CrashReportSettings(
            directory: reports, unknownWait: .milliseconds(300), pollInterval: .milliseconds(20))
        let manager = try BuildManager(
            store: fixture.store, client: XcodeClient(runner: runner, crashReports: settings))
        let id = try await manager.start(
            container: fixture.container, scheme: "App", destination: simulator, operation: .run)
        await manager.wait(id)
        let record = try #require(manager.records.first)
        let summary = try ActivityHistory(store: fixture.store, client: manager.client).summary(of: record)
        if crashes {
            #expect(record.phase == .crashed)
            #expect(record.error == "EXC_BREAKPOINT (SIGTRAP) at Smoke.swift:9")
            #expect(record.crash?.reportPath == reports.appendingPathComponent(CrashFixture.simulator.rawValue).path)
            #expect(try fixture.store.load().first?.crash == record.crash)
            #expect(summary.text(phase: record.phase).contains("CRASH\n  EXC_BREAKPOINT (SIGTRAP)\n  Termination:"))
        } else {
            // A normal quit isn't a crash.
            #expect(record.phase == .succeeded)
            #expect(record.crash == nil)
            #expect(!summary.text(phase: record.phase).contains("CRASH"))
            #expect(try String(contentsOfFile: record.logPath, encoding: .utf8).contains("No crash report found."))
        }
        let console = try ActivityHistory(store: fixture.store, client: manager.client).console(of: record, lines: 10)
        #expect(console.lines.map { String(decoding: $0, as: UTF8.self) } == ["about to crash\n"])
    }
}
