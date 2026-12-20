import CryptoKit
import Darwin
import Foundation

public enum Store {
    public static func shortHash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
    public static func root(
        _ variable: String, fallback: String, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let path =
            environment[variable].flatMap { $0.isEmpty ? nil : $0 }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(fallback).path
        return URL(fileURLWithPath: path).appendingPathComponent("lazyxcode")
    }
    public static var stateRoot: URL { root("XDG_STATE_HOME", fallback: ".local/state") }
    public static var cacheRoot: URL { root("XDG_CACHE_HOME", fallback: ".cache") }
    public static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    public static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: value) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: value) else { throw AppError("Invalid history date") }
            return date
        }
        return try decoder.decode(type, from: Data(contentsOf: url))
    }
    public static func safeComponent(_ value: String) throws -> String {
        let base = value.replacingOccurrences(of: "\\", with: "/").components(separatedBy: "/").last ?? ""
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        let result = String(String(base.map { allowed.contains($0) ? $0 : "_" }).drop(while: { $0 == "." }).prefix(128))
        guard !result.isEmpty else { throw AppError("Invalid path component") }
        return result
    }
    /// Runs `body` while holding an exclusive lock on `url`, a file kept only for locking because atomic writes
    /// replace the files they protect. The kernel drops the lock if the process exits.
    public static func withLock<T>(_ url: URL, _ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AppError("Could not lock \(url.path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else {
                throw AppError("Could not lock \(url.path): \(String(cString: strerror(errno)))")
            }
        }
        return try body()
    }
    /// Whether the process that saved an activity is still running. A process that started after the activity
    /// reuses the number of one that has exited.
    static func isRunning(_ pid: Int32, startedBy date: Date) -> Bool {
        guard pid > 0 else { return false }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return false }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
            <= date.addingTimeInterval(1)
    }
    public static func contains(_ url: URL, in root: URL) -> Bool {
        url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(
            root.resolvingSymlinksInPath().standardizedFileURL.path + "/")
    }
}

public struct Preferences: Codable, Sendable {
    public var version = 2
    public var containers: [String: String] = [:]
    public var schemes: [String: String] = [:]
    public var simulators: [String: String] = [:]
    /// The build configuration chosen for each project and scheme, keyed like `simulators`. Without one, the scheme's
    /// default is used.
    public var configurations: [String: String] = [:]
    public var cloudProducts: [String: String] = [:]
    public var cloudWorkflows: [String: String] = [:]
    public var coverageDisabled: [String: Bool] = [:]
    /// URLs and coordinates recently sent to a simulator, newest first, by container path.
    public var recentURLs: [String: [String]] = [:]
    public var recentLocations: [String: [String]] = [:]
    /// The `WatchMode` of each project that isn't off.
    public var watch: [String: String] = [:]
    public init() {}
    enum CodingKeys: String, CodingKey {
        case version, containers, schemes, simulators, configurations, cloudProducts, cloudWorkflows, coverageDisabled
        case recentURLs, recentLocations, watch
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        containers = try values.decodeIfPresent([String: String].self, forKey: .containers) ?? [:]
        schemes = try values.decodeIfPresent([String: String].self, forKey: .schemes) ?? [:]
        simulators = try values.decodeIfPresent([String: String].self, forKey: .simulators) ?? [:]
        configurations = try values.decodeIfPresent([String: String].self, forKey: .configurations) ?? [:]
        cloudProducts = try values.decodeIfPresent([String: String].self, forKey: .cloudProducts) ?? [:]
        cloudWorkflows = try values.decodeIfPresent([String: String].self, forKey: .cloudWorkflows) ?? [:]
        coverageDisabled = try values.decodeIfPresent([String: Bool].self, forKey: .coverageDisabled) ?? [:]
        recentURLs = try values.decodeIfPresent([String: [String]].self, forKey: .recentURLs) ?? [:]
        recentLocations = try values.decodeIfPresent([String: [String]].self, forKey: .recentLocations) ?? [:]
        watch = try values.decodeIfPresent([String: String].self, forKey: .watch) ?? [:]
    }
    public static func load(root: URL = Store.stateRoot) throws -> Preferences {
        let url = root.appendingPathComponent("preferences.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return Preferences() }
        return try Store.read(Preferences.self, from: url)
    }
    public func save(root: URL = Store.stateRoot) throws {
        try Store.write(self, to: root.appendingPathComponent("preferences.json"))
    }
}

/// The UDIDs of devices pinned to the top of the Devices window. Pins apply to every project.
///
/// Pins have their own file because each lazyxcode window saves its whole `Preferences` when any value changes,
/// so a window opened before a pin was added would drop it.
public struct DevicePins: Sendable {
    public let url: URL
    struct File: Codable {
        var version = 1
        var devices: [String]
        init(devices: [String]) { self.devices = devices }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            devices = try values.decodeIfPresent([String].self, forKey: .devices) ?? []
        }
    }
    public init(root: URL = Store.stateRoot) {
        url = root.appendingPathComponent("pinned-devices.json")
    }
    public func load() throws -> Set<String> {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return Set(try Store.read(File.self, from: url).devices)
    }
    /// Rereads the file before writing so pins from other lazyxcode windows survive, and returns the saved pins.
    /// A lock held across the read and the write keeps two windows from each dropping the other's change.
    @discardableResult
    public func setPinned(_ pinned: Bool, id: String) throws -> Set<String> {
        try withLock {
            // A damaged file would otherwise block every pin until it was deleted by hand, so start over.
            var ids = (try? load()) ?? []
            if pinned { ids.insert(id) } else { ids.remove(id) }
            try Store.write(File(devices: ids.sorted()), to: url)
            return ids
        }
    }
    /// Locks a separate file, since the atomic write replaces the pins file and its inode.
    /// The kernel drops the lock if the process exits.
    private func withLock<T>(_ body: () throws -> T) throws -> T {
        try Store.withLock(url.deletingPathExtension().appendingPathExtension("lock"), body)
    }
    /// Moves pinned devices above the rest, keeping the order within each group. Pins for devices that are
    /// missing from the list, such as an unplugged iPhone, are ignored.
    public static func ordered(_ devices: [Destination], pinned: Set<String>) -> [Destination] {
        guard !pinned.isEmpty else { return devices }
        return devices.filter { pinned.contains($0.id) } + devices.filter { !pinned.contains($0.id) }
    }
}

public struct ProjectStore: Sendable {
    public let container: Container
    public let state: URL
    public let cache: URL
    public let buildCache: BuildCache
    /// Where archives go, in a folder for each day.
    public let archiveRoot: URL
    struct History: Codable {
        var version = 1
        var builds: [BuildRecord]
    }
    public init(
        container: Container, stateRoot: URL = Store.stateRoot, cacheRoot: URL = Store.cacheRoot,
        archiveRoot: URL = Store.archiveRoot
    ) {
        let key = Store.shortHash(container.kind.rawValue + "\0" + container.path)
        self.container = container
        state = stateRoot.appendingPathComponent("projects/\(key)")
        cache = cacheRoot.appendingPathComponent("projects/\(key)")
        buildCache = BuildCache(root: cacheRoot, stateRoot: stateRoot)
        self.archiveRoot = archiveRoot
    }
    public func derivedData(slot: Int) -> URL {
        cache.appendingPathComponent("derived-data/slot-\(slot)")
    }
    /// Leases the lowest-numbered free slot. Schemes, destinations, and configurations share a slot, as they do in
    /// Xcode, because Xcode keeps each configuration's and platform's products apart. Another slot is only needed while
    /// two builds run at once.
    public func leaseDerivedData() throws -> SlotLease {
        recordContainer()
        for slot in 0..<32 {
            if let lease = try SlotLease.acquire(derivedData(slot: slot), recordsUse: true) { return lease }
        }
        throw AppError("Every DerivedData slot for this project is in use")
    }
    /// Leases the slot at `path`, which holds an app an earlier activity built, so pruning keeps it while the app is
    /// installed. Returns nil when the slot is gone or is not this project's, or when another activity holds it,
    /// which also keeps pruning away.
    public func leaseDerivedData(at path: String) -> SlotLease? {
        let url = URL(fileURLWithPath: path)
        guard Store.contains(url, in: cache.appendingPathComponent("derived-data")),
            FileManager.default.fileExists(atPath: url.path)
        else { return nil }
        return try? SlotLease.acquire(url, recordsUse: true)
    }
    /// Marks the project open until the result is released, so other lazyxcode processes keep its first slot.
    public func markOpen() -> OpenProject? {
        recordContainer()
        return OpenProject(cache: cache)
    }
    /// Records the project path so pruning can tell when the project is deleted.
    private func recordContainer() {
        try? Store.write(container, to: cache.appendingPathComponent("project.json"))
    }
    public func resultDirectory(id: String) throws -> URL {
        guard !id.isEmpty, id == (try Store.safeComponent(id)) else { throw AppError("Invalid activity ID") }
        let url = state.appendingPathComponent("results/\(id)")
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }
    public func logURL(id: String) -> URL { state.appendingPathComponent("logs/\(id).log") }
    private var historyURL: URL { state.appendingPathComponent("builds.json") }
    private var historyLock: URL { state.appendingPathComponent("builds.lock") }
    /// Loads the history, marking activities whose lazyxcode process has exited as cancelled. Activities that
    /// another running lazyxcode process owns, such as a command-line build, are left as they are.
    public func load() throws -> [BuildRecord] {
        guard FileManager.default.fileExists(atPath: historyURL.path) else { return [] }
        return try Store.withLock(historyLock) {
            try write(Store.read(History.self, from: historyURL).builds.map(Self.endingIfOrphaned))
        }
    }
    /// The history as `load()` returns it, newest first, but without saving it. For readers such as
    /// `lazyxcode last`, which shouldn't write while another process runs an activity.
    public func records() throws -> [BuildRecord] {
        guard FileManager.default.fileExists(atPath: historyURL.path) else { return [] }
        return try Store.read(History.self, from: historyURL).builds.map { record in
            var ended = Self.endingIfOrphaned(record)
            // Nothing saves the end time, so use the log's last write rather than now, which changes on every read.
            if record.phase.active, !ended.phase.active,
                let modified = try? FileManager.default.attributesOfItem(atPath: record.logPath)[.modificationDate]
                    as? Date
            {
                ended.finishedAt = max(modified, record.startedAt)
            }
            return ended
        }.sorted { $0.startedAt > $1.startedAt }
    }
    /// Replaces the whole history.
    public func save(_ records: [BuildRecord]) throws {
        try Store.withLock(historyLock) { _ = try write(records) }
    }
    /// Saves the activities in `owned` from `records` and keeps every other activity as it is on disk, so
    /// lazyxcode processes sharing a project don't drop each other's activities. Returns the saved history.
    @discardableResult
    public func save(_ records: [BuildRecord], owned: Set<String>) throws -> [BuildRecord] {
        try Store.withLock(historyLock) {
            var saved: [BuildRecord]? = []
            if FileManager.default.fileExists(atPath: historyURL.path) {
                saved = try? Store.read(History.self, from: historyURL).builds
            }
            // An unreadable file would otherwise lose every other activity. Keep the ones this process knows.
            let others = (saved ?? records).filter { !owned.contains($0.id) }.map(Self.endingIfOrphaned)
            return try write(records.filter { owned.contains($0.id) } + others)
        }
    }
    /// The error of an activity whose lazyxcode process exited while it ran.
    public static let orphanedError = "lazyxcode exited before the activity completed"
    /// Marks an active activity cancelled when the lazyxcode process running it has exited.
    private static func endingIfOrphaned(_ record: BuildRecord) -> BuildRecord {
        guard record.phase.active else { return record }
        if let pid = record.processID, Store.isRunning(pid, startedBy: record.startedAt) { return record }
        var record = record
        record.phase = .cancelled
        record.finishedAt = Date()
        record.error = orphanedError
        return record
    }
    private func write(_ records: [BuildRecord]) throws -> [BuildRecord] {
        let sorted = records.sorted { $0.startedAt > $1.startedAt }
        let kept = sorted.enumerated().filter { $0.offset < 100 || $0.element.phase.active }.map(\.element)
        try Store.write(History(builds: kept), to: historyURL)
        for record in sorted where !kept.contains(where: { $0.id == record.id }) {
            let log = URL(fileURLWithPath: record.logPath)
            if Store.contains(log, in: state.appendingPathComponent("logs")) {
                try? FileManager.default.removeItem(at: log)
            }
            if record.id == (try? Store.safeComponent(record.id)) {
                try? FileManager.default.removeItem(at: state.appendingPathComponent("results/\(record.id)"))
            }
        }
        return kept
    }
    public func logPage(_ record: BuildRecord, end: UInt64? = nil, size: Int = 64 * 1024) throws -> (
        text: String, start: UInt64, end: UInt64
    ) {
        let url = URL(fileURLWithPath: record.logPath)
        guard Store.contains(url, in: state.appendingPathComponent("logs")) else {
            throw AppError("Log is outside project state")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        let stop = min(end ?? length, length)
        let start = stop > UInt64(max(0, size)) ? stop - UInt64(max(0, size)) : 0
        try file.seek(toOffset: start)
        let data = try file.read(upToCount: Int(stop - start)) ?? Data()
        return (String(decoding: data, as: UTF8.self), start, stop)
    }
    /// Removes this project's DerivedData, except slots an activity in any lazyxcode process is using.
    @discardableResult
    public func clearDerivedData() -> BuildCache.Report {
        buildCache.clear(project: cache)
    }
    public func artifactURL(run: String, artifact: String, name: String) throws -> URL {
        guard !artifact.isEmpty else { throw AppError("Missing artifact ID") }
        return cache.appendingPathComponent(
            "cloud/\(try Store.safeComponent(run))/artifacts/\(Store.shortHash(artifact))/\(try Store.safeComponent(name))"
        )
    }
}
