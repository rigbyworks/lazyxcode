import Darwin
import Foundation
import Synchronization

/// The levels of the unified logging system, lowest first.
public enum UnifiedLogLevel: String, Codable, CaseIterable, Comparable, Sendable {
    case debug, info, `default`, error, fault
    public static func < (lhs: Self, rhs: Self) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

/// One `Logger` or `os_log` message from `log stream --style ndjson`.
public struct UnifiedLogEntry: Equatable, Sendable {
    /// As `log` prints it, such as `2026-12-19 02:01:16.630645-0600`.
    public var timestamp: String
    public var level: UnifiedLogLevel
    public var subsystem: String
    public var category: String
    public var message: String
    public init(timestamp: String, level: UnifiedLogLevel, subsystem: String, category: String, message: String) {
        self.timestamp = timestamp
        self.level = level
        self.subsystem = subsystem
        self.category = category
        self.message = message
    }

    private struct Event: Decodable {
        var eventType: String?
        var messageType: String?
        var timestamp: String?
        var subsystem: String?
        var category: String?
        var eventMessage: String?
    }

    /// Parses one line of `log stream --style ndjson`. Returns nil for the banner `log` prints first, for activity,
    /// signpost, and other events that aren't log messages, and for anything else that isn't a log event.
    public static func parse(_ line: Data) -> UnifiedLogEntry? {
        guard let start = line.firstIndex(where: { $0 != 32 && $0 != 9 }), line[start] == UInt8(ascii: "{"),
            let event = try? JSONDecoder().decode(Event.self, from: line[start...]), event.eventType == "logEvent",
            let level = event.messageType.flatMap({ UnifiedLogLevel(rawValue: $0.lowercased()) })
        else { return nil }
        return UnifiedLogEntry(
            timestamp: event.timestamp ?? "", level: level, subsystem: event.subsystem ?? "",
            category: event.category ?? "", message: event.eventMessage ?? "")
    }

    /// The local time of day to the millisecond, such as `02:01:16.630`.
    public var time: String {
        let parts = timestamp.split(separator: " ")
        return parts.count > 1 ? String(parts[1].prefix(12)) : timestamp
    }

    /// Time, level, `[subsystem:category]`, and message. Continuation lines of a multiline message are indented
    /// past the time and level.
    public var line: String {
        var text = time + " " + level.rawValue.padding(toLength: 7, withPad: " ", startingAt: 0) + " "
        if !subsystem.isEmpty || !category.isEmpty {
            text += "[" + subsystem + (category.isEmpty ? "" : ":" + category) + "] "
        }
        return text
            + message.trimmingCharacters(in: .newlines).replacingOccurrences(
                of: "\n", with: "\n" + Self.continuationIndent)
    }

    /// What each continuation line of a multiline message in `line` starts with.
    public static let continuationIndent = String(repeating: " ", count: 21)

    /// The level a `line` starts with, for styling it.
    public static func level(ofLine line: String) -> UnifiedLogLevel? {
        guard line.utf8.count > 20, line.utf8.dropFirst(12).first == 32 else { return nil }
        let token = line.utf8.dropFirst(13).prefix(7)
        return UnifiedLogLevel(rawValue: String(decoding: token, as: UTF8.self).trimmingCharacters(in: .whitespaces))
    }
}

/// Which unified log messages to show, and whether to stream every run. Saved per project.
public struct UnifiedLogFilter: Codable, Equatable, Sendable {
    /// Show this level and above.
    public var level: UnifiedLogLevel = .debug
    /// Show only this subsystem, or every subsystem when nil.
    public var subsystem: String?
    /// Show only this category, or every category when nil.
    public var category: String?
    /// Stream the unified log of every run of the project, not only while the unified log view is open.
    public var streamEveryRun = false
    public init(
        level: UnifiedLogLevel = .debug, subsystem: String? = nil, category: String? = nil,
        streamEveryRun: Bool = false
    ) {
        self.level = level
        self.subsystem = subsystem
        self.category = category
        self.streamEveryRun = streamEveryRun
    }
    enum CodingKeys: String, CodingKey { case level, subsystem, category, streamEveryRun }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        level = (try? values.decodeIfPresent(UnifiedLogLevel.self, forKey: .level)) ?? .debug
        subsystem = try values.decodeIfPresent(String.self, forKey: .subsystem)
        category = try values.decodeIfPresent(String.self, forKey: .category)
        streamEveryRun = try values.decodeIfPresent(Bool.self, forKey: .streamEveryRun) ?? false
    }

    public func matches(_ entry: UnifiedLogEntry) -> Bool {
        entry.level >= level && (subsystem == nil || entry.subsystem == subsystem)
            && (category == nil || entry.category == category)
    }

    /// Such as `error and above · com.example.app · all categories`.
    public var summary: String {
        [
            level == .debug ? "all levels" : "\(level.rawValue) and above", subsystem ?? "all subsystems",
            category ?? "all categories",
        ].joined(separator: " · ")
    }

    private static func url(_ store: ProjectStore) -> URL { store.state.appendingPathComponent("unified-log.json") }
    /// The project's saved filter, or the default when none is saved or the file is damaged.
    public static func load(from store: ProjectStore) -> UnifiedLogFilter {
        (try? Store.read(UnifiedLogFilter.self, from: url(store))) ?? UnifiedLogFilter()
    }
    public func save(to store: ProjectStore) throws { try Store.write(self, to: Self.url(store)) }
}

/// Splits `log stream --style ndjson` output into log entries. Feed it chunks of any size.
public struct UnifiedLogReader: Sendable {
    private var pending = Data()
    public init() {}
    public mutating func feed(_ data: Data) -> [UnifiedLogEntry] {
        pending.append(data)
        var entries: [UnifiedLogEntry] = []
        var start = pending.startIndex
        while let newline = pending[start...].firstIndex(of: 10) {
            if let entry = UnifiedLogEntry.parse(pending[start..<newline]) { entries.append(entry) }
            start = newline + 1
        }
        pending = Data(pending[start...])
        return entries
    }
}

/// A bounded, thread-safe list of entries that a stream appends to and a view reads.
public final class UnifiedLogBuffer: Sendable {
    public static let limit = 5000
    private let state = Mutex((entries: [UnifiedLogEntry](), version: 0, streaming: false))
    public init() {}
    /// Whether the stream has started, so messages logged from now on arrive.
    public var streaming: Bool { state.withLock { $0.streaming } }
    public func markStreaming() { state.withLock { $0.streaming = true } }
    public func append(_ entries: [UnifiedLogEntry]) {
        guard !entries.isEmpty else { return }
        state.withLock { state in
            state.entries += entries
            if state.entries.count > Self.limit + Self.limit / 4 {
                state.entries.removeFirst(state.entries.count - Self.limit)
            }
            state.version += 1
        }
    }
    public var version: Int { state.withLock { $0.version } }
    public var entries: [UnifiedLogEntry] { state.withLock { Array($0.entries.suffix(Self.limit)) } }
}

extension XcodeClient {
    /// Why a physical device has no unified log view.
    public static let deviceUnifiedLogMessage =
        "Unified logs aren't available for physical devices. lazyxcode shows the app's console output "
        + "(stdout and stderr) for them. Use Console.app to read a device's os_log and Logger messages."

    /// The name of the app's process, which the unified log filters on.
    public static func processName(_ product: Product) -> String {
        let app = URL(fileURLWithPath: product.appPath)
        for plist in ["Contents/Info.plist", "Info.plist"] {
            if let data = try? Data(contentsOf: app.appendingPathComponent(plist)),
                let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                let name = info["CFBundleExecutable"] as? String, !name.isEmpty
            {
                return name
            }
        }
        return app.deletingPathExtension().lastPathComponent
    }

    /// The `log stream` command for the app on `destination`, run through `simctl spawn` on a simulator. Nil for a
    /// physical device. A macOS app is matched by its executable's path, so another copy of it, such as a release
    /// build in /Applications, stays out. Elsewhere the app is matched by its process name.
    public static func unifiedLogCommand(_ product: Product, on destination: Destination) -> (
        executable: String, arguments: [String]
    )? {
        func quoted(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let predicate =
            destination.isMac
            ? macExecutable(product.appPath).map { "processImagePath == " + quoted(resolvedPath($0)) }
            : nil
        let stream = [
            "log", "stream", "--style", "ndjson", "--level", "debug", "--predicate",
            predicate ?? "process == " + quoted(processName(product)),
        ]
        if destination.isMac { return ("log", Array(stream.dropFirst())) }
        if destination.isSimulator { return ("xcrun", ["simctl", "spawn", destination.id] + stream) }
        return nil
    }

    /// Streams the unified log of the app on `destination` until the calling task is cancelled.
    ///
    /// - Parameter started: Called once `log` prints its first line, a banner it prints when it starts streaming.
    public func streamUnifiedLog(
        _ product: Product, on destination: Destination, started: (@Sendable () -> Void)? = nil,
        entries: @escaping @Sendable ([UnifiedLogEntry]) -> Void
    ) async throws {
        guard let command = Self.unifiedLogCommand(product, on: destination) else {
            throw AppError(Self.deviceUnifiedLogMessage)
        }
        let reader = Mutex((reader: UnifiedLogReader(), started: false))
        try await runner.run(command.executable, command.arguments) { data in
            let (parsed, first) = reader.withLock { state in
                defer { state.started = true }
                return (state.reader.feed(data), !state.started)
            }
            if first { started?() }
            if !parsed.isEmpty { entries(parsed) }
        }
    }

    /// Whether the app runs on this Mac, such as one that lazyxcode opened on its own. A macOS app is matched by its
    /// executable's path, and an iOS app on the Mac, which has no Contents folder, by its process name.
    public static func appProcessRunning(_ product: Product) -> Bool {
        let path = macExecutable(product.appPath).map(resolvedPath)
        let name = "/" + processName(product)
        return runningExecutables().contains { executable in
            path.map { executable == $0 } ?? executable.hasSuffix(name)
        }
    }

    /// The executable paths of the processes on this Mac that this user can see.
    static func runningExecutables() -> [String] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 32)
        let found = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard found > 0 else { return [] }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return pids.prefix(Int(found)).compactMap { pid in
            guard pid > 0, proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
            return String(cString: path)
        }
    }

    /// The kernel reports executables by their real path, without the symbolic links in DerivedData's path. Unlike
    /// `URL.resolvingSymlinksInPath`, `realpath` keeps the `/private` of a path in /tmp, as the kernel does.
    static func resolvedPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// When a run's app can be streamed and when it has exited, for the unified log view and `logs --unified`.
public enum UnifiedLogWatch {
    /// How long after a Mac run opens its app the app counts as running, since `open` can return before the app's
    /// process appears.
    public static let macLaunchGrace: TimeInterval = 3

    /// Whether the run was of a Mac app that lazyxcode opened on its own and that may still be open: the run
    /// succeeded, or it was stopped and left the app open.
    public static func openedOnItsOwn(_ run: BuildRecord) -> Bool {
        run.simulator.isMac && (run.phase == .succeeded || run.error == MacAppLeftOpen.message)
    }

    /// Whether the run has installed its app, so the app's process is about to start or has started.
    public static func installed(_ run: BuildRecord) -> Bool {
        run.product != nil && [.installing, .launching, .running].contains(run.phase)
    }

    /// Whether the run's app may still be running. A Mac app that lazyxcode opened on its own outlives its run, so
    /// it counts while its process runs and its run is the latest one on the Mac.
    ///
    /// - Parameter runs: The project's runs, newest first.
    public static func appAlive(_ run: BuildRecord, runs: [BuildRecord], now: Date = Date()) -> Bool {
        if run.phase.active { return true }
        guard openedOnItsOwn(run), let product = run.product,
            runs.first(where: { $0.simulator.isMac })?.id == run.id
        else { return false }
        return now.timeIntervalSince(run.finishedAt ?? .distantPast) < macLaunchGrace
            || XcodeClient.appProcessRunning(product)
    }
}
