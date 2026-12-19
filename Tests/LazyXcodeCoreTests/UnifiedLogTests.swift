import Foundation
import Testing

@testable import LazyXcodeCore

/// Lines as `log stream --style ndjson` prints them, trimmed to the fields lazyxcode reads plus a few it ignores.
private let streamOutput = """
    Filtering the log data using "process == "App""
    {"timezoneName":"","messageType":"Debug","eventType":"logEvent","formatString":"Request %{public}@","subsystem":"com.example.app","category":"network","threadID":1,"timestamp":"2026-12-19 02:01:16.630645-0600","eventMessage":"Request started","processID":42}
    {"messageType":"Info","eventType":"logEvent","subsystem":"com.example.analytics","category":"events","timestamp":"2026-12-19 02:01:16.700000-0600","eventMessage":"Event sent"}
    {"messageType":"Default","eventType":"logEvent","subsystem":"","category":"","timestamp":"2026-12-19 02:01:16.800000-0600","eventMessage":"Plain os_log"}
    {"messageType":"","eventType":"activityCreateEvent","timestamp":"2026-12-19 02:01:16.900000-0600","eventMessage":"Activity"}
    {"messageType":"Default","eventType":"signpostEvent","timestamp":"2026-12-19 02:01:16.950000-0600","eventMessage":"Signpost"}
    getpwuid_r did not find a match for uid 501
    {"messageType":"Error","eventType":"logEvent","subsystem":"com.example.app","category":"network","timestamp":"2026-12-19 02:01:17.001000-0600","eventMessage":"Request failed"}
    {"messageType":"Fault","eventType":"logEvent","subsystem":"com.example.app","category":"storage","timestamp":"2026-12-19 02:01:17.500000-0600","eventMessage":"Database corrupt\\nline two"}
    {"messageType":"Debug","eventType":"logEvent","subsystem":"com.example.app","category":"net
    """

@Test func ndjsonParsingKeepsOnlyLogEventsInAnyChunking() {
    let data = Data(streamOutput.utf8)
    for size in [1, 7, 64, 4096] {
        var reader = UnifiedLogReader()
        var entries: [UnifiedLogEntry] = []
        var index = data.startIndex
        while index < data.endIndex {
            let end = min(index + size, data.endIndex)
            entries += reader.feed(data[index..<end])
            index = end
        }
        // The unfinished last line waits for its newline.
        #expect(entries.map(\.level) == [.debug, .info, .default, .error, .fault])
        #expect(
            entries.map(\.subsystem) == [
                "com.example.app", "com.example.analytics", "", "com.example.app", "com.example.app",
            ])
        #expect(entries.map(\.category) == ["network", "events", "", "network", "storage"])
        #expect(entries[0].message == "Request started")
        #expect(entries[0].timestamp == "2026-12-19 02:01:16.630645-0600")
        #expect(entries[4].message == "Database corrupt\nline two")
    }
    #expect(UnifiedLogEntry.parse(Data("not json".utf8)) == nil)
    #expect(UnifiedLogEntry.parse(Data(#"{"eventType":"logEvent","messageType":"Verbose"}"#.utf8)) == nil)
    #expect(UnifiedLogEntry.parse(Data("{broken".utf8)) == nil)
    let minimal = UnifiedLogEntry.parse(Data(#"  {"eventType":"logEvent","messageType":"Info"}"#.utf8))
    #expect(minimal == UnifiedLogEntry(timestamp: "", level: .info, subsystem: "", category: "", message: ""))
}

@Test func entryLinesShowTimeLevelSubsystemCategoryAndMessage() {
    var reader = UnifiedLogReader()
    let entries = reader.feed(Data(streamOutput.utf8))
    #expect(entries[0].line == "02:01:16.630 debug   [com.example.app:network] Request started")
    #expect(entries[2].line == "02:01:16.800 default Plain os_log")
    #expect(
        entries[4].line
            == "02:01:17.500 fault   [com.example.app:storage] Database corrupt\n" + String(repeating: " ", count: 21)
            + "line two")
    for entry in entries { #expect(UnifiedLogEntry.level(ofLine: entry.line) == entry.level) }
    #expect(UnifiedLogEntry.level(ofLine: "UNIFIED LOG · App") == nil)
    #expect(UnifiedLogEntry.level(ofLine: "                     line two") == nil)
    var subsystemOnly = entries[0]
    subsystemOnly.category = ""
    #expect(subsystemOnly.line == "02:01:16.630 debug   [com.example.app] Request started")
}

@Test func filtersMatchMinimumLevelSubsystemAndCategory() {
    var reader = UnifiedLogReader()
    let entries = reader.feed(Data(streamOutput.utf8))
    func messages(_ filter: UnifiedLogFilter) -> [String] { entries.filter(filter.matches).map(\.message) }
    #expect(UnifiedLogLevel.allCases.sorted() == [.debug, .info, .default, .error, .fault])
    #expect(messages(UnifiedLogFilter()).count == 5)
    #expect(
        messages(UnifiedLogFilter(level: .default)) == ["Plain os_log", "Request failed", "Database corrupt\nline two"])
    #expect(messages(UnifiedLogFilter(level: .fault)) == ["Database corrupt\nline two"])
    #expect(
        messages(UnifiedLogFilter(subsystem: "com.example.app"))
            == ["Request started", "Request failed", "Database corrupt\nline two"])
    #expect(messages(UnifiedLogFilter(subsystem: "com.example")) == [])
    #expect(messages(UnifiedLogFilter(level: .info, category: "network")) == ["Request failed"])
    #expect(UnifiedLogFilter().summary == "all levels · all subsystems · all categories")
    #expect(
        UnifiedLogFilter(level: .error, subsystem: "com.example.app", category: "network").summary
            == "error and above · com.example.app · network")
}

@Test func filtersAreSavedPerProject() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let one = ProjectStore(
        container: Container(kind: .project, name: "A.xcodeproj", path: "/A/A.xcodeproj"), stateRoot: root,
        cacheRoot: root)
    let two = ProjectStore(
        container: Container(kind: .project, name: "B.xcodeproj", path: "/B/B.xcodeproj"), stateRoot: root,
        cacheRoot: root)
    #expect(UnifiedLogFilter.load(from: one) == UnifiedLogFilter())
    let filter = UnifiedLogFilter(level: .error, subsystem: "com.example.app", category: nil, streamEveryRun: true)
    try filter.save(to: one)
    #expect(UnifiedLogFilter.load(from: one) == filter)
    #expect(UnifiedLogFilter.load(from: two) == UnifiedLogFilter())
    // Missing or unknown values fall back to the defaults, and a damaged file to the default filter.
    let url = one.state.appendingPathComponent("unified-log.json")
    try Data(#"{"level":"verbose","category":"net"}"#.utf8).write(to: url)
    #expect(UnifiedLogFilter.load(from: one) == UnifiedLogFilter(category: "net"))
    try Data("{".utf8).write(to: url)
    #expect(UnifiedLogFilter.load(from: one) == UnifiedLogFilter())
}

@Test func streamCommandsFilterToTheAppProcess() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let simulator = Destination(id: "SIM-1", name: "iPhone 16", os: "18.4", platform: "iOS Simulator")
    let mac = Destination(id: "MAC-1", name: "My Mac", platform: "macOS")
    let phone = Destination(id: "PHONE-1", name: "iPhone", platform: "iOS", physical: true)
    let app = Product(appPath: "/missing/App.app", bundleID: "com.example.app")
    let stream = ["stream", "--style", "ndjson", "--level", "debug", "--predicate", #"process == "App""#]
    let simulatorCommand = try #require(XcodeClient.unifiedLogCommand(app, on: simulator))
    #expect(simulatorCommand.executable == "xcrun")
    #expect(simulatorCommand.arguments == ["simctl", "spawn", "SIM-1", "log"] + stream)
    // An iOS app on the Mac has no Contents folder, so it is matched by name.
    let macCommand = try #require(XcodeClient.unifiedLogCommand(app, on: mac))
    #expect(macCommand.executable == "log")
    #expect(macCommand.arguments == stream)
    #expect(XcodeClient.unifiedLogCommand(app, on: phone) == nil)
    let quoted = Product(appPath: #"/missing/My "App"\.app"#, bundleID: "a")
    #expect(XcodeClient.unifiedLogCommand(quoted, on: mac)?.arguments.last == #"process == "My \"App\"\\""#)
    // A macOS app is matched by its executable's real path, so another copy of the app stays out.
    let link = root.appendingPathComponent("link")
    let bundle = root.appendingPathComponent("real/Desk.app")
    try FileManager.default.createDirectory(
        at: bundle.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("real"))
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Desk"], format: .xml, options: 0)
        .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
    FileManager.default.createFile(
        atPath: bundle.appendingPathComponent("Contents/MacOS/Desk").path, contents: Data(),
        attributes: [.posixPermissions: 0o755])
    let desk = Product(appPath: link.appendingPathComponent("Desk.app").path, bundleID: "b")
    // The temporary directory is under /var, a link to /private/var, which the kernel reports.
    let temporary = root.path.hasPrefix("/var/") ? "/private" + root.path : root.path
    let real = temporary + "/real/Desk.app/Contents/MacOS/Desk"
    #expect(XcodeClient.unifiedLogCommand(desk, on: mac)?.arguments.last == "processImagePath == \"\(real)\"")
    #expect(!XcodeClient.appProcessRunning(desk))
}

@Test func streamingAPhysicalDeviceExplainsWhyNot() async {
    let client = XcodeClient(runner: CommandRunner())
    let phone = Destination(id: "PHONE-1", name: "iPhone", platform: "iOS", physical: true)
    await #expect(throws: AppError.self) {
        try await client.streamUnifiedLog(Product(appPath: "/missing/App.app", bundleID: "a"), on: phone) { _ in }
    }
    #expect(XcodeClient.deviceUnifiedLogMessage.contains("aren't available for physical devices"))
}

@Test func processNameComesFromTheAppsExecutable() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let ios = root.appendingPathComponent("Phone.app")
    let mac = root.appendingPathComponent("Desk.app")
    try FileManager.default.createDirectory(at: ios, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
        at: mac.appendingPathComponent("Contents"), withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "PhoneExec"], format: .xml, options: 0)
        .write(to: ios.appendingPathComponent("Info.plist"))
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "DeskExec"], format: .xml, options: 0)
        .write(to: mac.appendingPathComponent("Contents/Info.plist"))
    #expect(XcodeClient.processName(Product(appPath: ios.path, bundleID: "a")) == "PhoneExec")
    #expect(XcodeClient.processName(Product(appPath: mac.path, bundleID: "b")) == "DeskExec")
    #expect(XcodeClient.processName(Product(appPath: "/missing/Other App.app", bundleID: "c")) == "Other App")
}

@Test func runningExecutablesIncludeThisProcess() throws {
    let path = try #require(Bundle.main.executablePath)
    #expect(XcodeClient.runningExecutables().contains(XcodeClient.resolvedPath(path)))
    #expect(!XcodeClient.appProcessRunning(Product(appPath: "/missing/NoSuch\(UUID().uuidString).app", bundleID: "a")))
}

@Test func bufferKeepsTheNewestEntries() {
    let buffer = UnifiedLogBuffer()
    let entry = UnifiedLogEntry(timestamp: "", level: .info, subsystem: "", category: "", message: "")
    buffer.append([])
    #expect(buffer.version == 0)
    for index in 0..<(UnifiedLogBuffer.limit + 10) {
        var next = entry
        next.message = String(index)
        buffer.append([next])
    }
    #expect(buffer.entries.count == UnifiedLogBuffer.limit)
    #expect(buffer.entries.last?.message == String(UnifiedLogBuffer.limit + 9))
    #expect(buffer.entries.first?.message == "10")
}

@Test func watchKnowsWhenARunsAppCanStreamAndHasExited() {
    let simulator = Destination(id: "SIM-1", name: "iPhone 16", platform: "iOS Simulator")
    let mac = Destination(id: "MAC-1", name: "My Mac", platform: "macOS")
    let container = Container(kind: .project, name: "A.xcodeproj", path: "/A/A.xcodeproj")
    func run(_ destination: Destination, _ phase: Phase, product: Bool = true) -> BuildRecord {
        var record = BuildRecord(
            container: container, scheme: "A", destination: destination, operation: .run, derivedData: "/d",
            logPath: "/l")
        record.phase = phase
        record.product = product ? Product(appPath: "/missing/NoSuchApp\(UUID().uuidString).app", bundleID: "a") : nil
        return record
    }
    #expect(!UnifiedLogWatch.installed(run(simulator, .building)))
    #expect(!UnifiedLogWatch.installed(run(simulator, .running, product: false)))
    #expect(UnifiedLogWatch.installed(run(simulator, .installing)))
    #expect(UnifiedLogWatch.installed(run(simulator, .running)))
    #expect(!UnifiedLogWatch.installed(run(simulator, .succeeded)))
    let running = run(simulator, .running)
    #expect(UnifiedLogWatch.appAlive(running, runs: [running]))
    let finished = run(simulator, .succeeded)
    #expect(!UnifiedLogWatch.appAlive(finished, runs: [finished]))
    // A Mac app opened on its own counts while its process runs, and for a moment after `open` returns.
    var opened = run(mac, .succeeded)
    opened.finishedAt = Date()
    #expect(UnifiedLogWatch.appAlive(opened, runs: [opened]))
    #expect(!UnifiedLogWatch.appAlive(opened, runs: [opened], now: Date().addingTimeInterval(4)))
    // Only the latest Mac run counts.
    #expect(!UnifiedLogWatch.appAlive(opened, runs: [run(mac, .succeeded), opened]))
    opened.phase = .runFailed
    #expect(!UnifiedLogWatch.appAlive(opened, runs: [opened]))
}
