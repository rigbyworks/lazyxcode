import Foundation
import Synchronization

/// What `lazyxcode bsp` gives an editor for a project: the compiler arguments of the scheme and destination selected
/// in lazyxcode, read from the logs of lazyxcode's builds of them.
public struct EditorBuildSettings: Equatable, Sendable {
    public var container: Container?
    public var scheme: String?
    /// The selected destination's name, for messages.
    public var destination: String?
    public var database = CompileDatabase()
    /// The project's first DerivedData slot, where its builds go unless two run at once. The editor reads its index.
    public var derivedData: String?
    /// Where SourceKit-LSP may keep its index database, in lazyxcode's cache for the project.
    public var indexDatabasePath: String?
    /// The builds the arguments come from, newest first.
    public var builds: [String] = []
    /// Why there are no arguments, such as no build of the scheme yet. The editor shows it.
    public var problem: String?

    public init() {}

    /// Loads the settings for the project in `directory`. Logs parsed before come from `cache`.
    public static func load(
        directory: URL, stateRoot: URL = Store.stateRoot, cacheRoot: URL = Store.cacheRoot,
        cache: CompileCommandCache = CompileCommandCache()
    ) -> EditorBuildSettings {
        var settings = EditorBuildSettings()
        let preferences = (try? Preferences.load(root: stateRoot)) ?? Preferences()
        let resolver = ActivityResolver(preferences: preferences, stateRoot: stateRoot, cacheRoot: cacheRoot)
        guard let container = try? resolver.container(in: directory) else {
            settings.problem = "lazyxcode found no .xcworkspace or .xcodeproj in \(directory.path)."
            return settings
        }
        settings.container = container
        let store = ProjectStore(container: container, stateRoot: stateRoot, cacheRoot: cacheRoot)
        settings.derivedData = store.derivedData(slot: 0).path
        settings.indexDatabasePath = store.cache.appendingPathComponent("lsp/index-database").path
        let records = (try? store.records()) ?? []
        cache.removeEntries(except: Set(records.map(\.id)), store: store)
        let discovery = DiscoveryCache(store: store)
        // The TUI's selection. Without one, the newest build's, such as one from `lazyxcode build --scheme`.
        let onlyScheme = discovery.schemes().flatMap { $0.count == 1 ? $0[0] : nil }
        guard let scheme = resolver.savedScheme(for: container) ?? onlyScheme ?? records.first?.scheme else {
            settings.problem = "No scheme is selected for \(container.name). Choose one in lazyxcode and build it."
            return settings
        }
        settings.scheme = scheme
        let destinationID =
            resolver.savedDestination(for: container, scheme: scheme)
            ?? records.first { $0.scheme == scheme }?.simulator.id
        // Simulators of one platform share arguments, so a build for another iPhone simulator serves this one.
        let destination =
            discovery.destinations(scheme: scheme)?.first { $0.id == destinationID }
            ?? records.first { $0.simulator.id == destinationID }?.simulator
        settings.destination = destination?.label ?? destinationID
        let builds = records.filter { record in
            guard record.scheme == scheme, record.phase.built(record.operation), let destinationID else { return false }
            let sameDestination =
                destination.map { $0.platform == record.simulator.platform } ?? (record.simulator.id == destinationID)
            return sameDestination && FileManager.default.fileExists(atPath: record.logPath)
                && FileManager.default.fileExists(atPath: record.derivedDataKey)
        }
        let target = settings.destination.map { "\(scheme) on \($0)" } ?? scheme
        // An incremental build logs only what it compiled, and the history drops old logs, so the arguments merged
        // last time stay under the newer builds.
        let selection = destination.map { scheme + "\0" + $0.platform } ?? destinationID.map { scheme + "\0" + $0 }
        let saved = selection.flatMap { cache.saved(for: $0, store: store) }
        // A target that has since been deleted, with its files.
        let savedCommands = (saved?.commands ?? []).filter {
            $0.files.contains { FileManager.default.fileExists(atPath: $0) }
        }
        guard let derivedData = builds.first?.derivedDataKey ?? saved?.derivedData else {
            settings.problem =
                "Build \(target) in lazyxcode, or run lazyxcode build, for completion and imports. "
                + "lazyxcode has no build of it yet."
            return settings
        }
        settings.builds = builds.map(\.id)
        let merged = CompileDatabase.merge(builds.map { cache.commands(for: $0, store: store) } + [savedCommands])
        if let selection, merged.commands != saved?.commands, !merged.targets.isEmpty {
            cache.save(.init(derivedData: derivedData, commands: merged.commands), for: selection, store: store)
        }
        settings.database = merged.rebased(onto: directory.path)
        if settings.database.targets.isEmpty {
            settings.problem =
                "lazyxcode found no compiler arguments in its builds of \(target). Clear this project's DerivedData "
                + "in lazyxcode (c), then build again."
        }
        return settings
    }

    /// The index store the builds write, which SourceKit-LSP reads for project-wide navigation.
    public var indexStorePath: String? {
        derivedData.map { URL(fileURLWithPath: $0).appendingPathComponent("Index.noindex/DataStore").path }
    }
}

/// The commands parsed from each finished build's log, in memory and in the project's cache, so each log is read
/// once.
extension Phase {
    /// Whether an activity in this phase has finished building, so its log has the build's compiler invocations. A
    /// run is past its build while it installs and runs the app. A test's build and test run are one step.
    func built(_ operation: Operation?) -> Bool {
        switch self {
        case .booting, .installing, .launching, .running: operation == .run
        default: !active
        }
    }
}

public final class CompileCommandCache: Sendable {
    private let memory = Mutex<[String: [CompileCommand]]>([:])

    public init() {}

    /// The version is in the name, so a lazyxcode that parses logs differently doesn't reuse older results.
    static func directory(_ store: ProjectStore) -> URL { store.cache.appendingPathComponent("lsp/commands-1") }

    func commands(for record: BuildRecord, store: ProjectStore) -> [CompileCommand] {
        // The log of an app that's still running grows, so its commands are read again until it ends.
        guard !record.phase.active else {
            return BuildLogCommands.parse(BuildLogCommands.readFile(record.logPath) ?? "")
        }
        if let commands = memory.withLock({ $0[record.id] }) { return commands }
        let file = Self.directory(store).appendingPathComponent(record.id + ".json")
        let commands: [CompileCommand]
        if record.id == (try? Store.safeComponent(record.id)),
            let saved = try? Store.read([CompileCommand].self, from: file)
        {
            commands = saved
        } else {
            commands = BuildLogCommands.parse(BuildLogCommands.readFile(record.logPath) ?? "")
            if record.id == (try? Store.safeComponent(record.id)) { try? Store.write(commands, to: file) }
        }
        memory.withLock { $0[record.id] = commands }
        return commands
    }

    /// The commands a selection's arguments came from last time, and the DerivedData they point into.
    struct Saved: Codable, Equatable {
        var derivedData: String
        var commands: [CompileCommand]
    }

    static func savedFile(_ selection: String, store: ProjectStore) -> URL {
        store.cache.appendingPathComponent("lsp/selections-1/\(Store.shortHash(selection)).json")
    }

    /// The commands saved for `selection`, unless its DerivedData has been cleared since.
    func saved(for selection: String, store: ProjectStore) -> Saved? {
        guard let saved = try? Store.read(Saved.self, from: Self.savedFile(selection, store: store)),
            FileManager.default.fileExists(atPath: saved.derivedData)
        else { return nil }
        return saved
    }

    func save(_ saved: Saved, for selection: String, store: ProjectStore) {
        try? Store.write(saved, to: Self.savedFile(selection, store: store))
    }

    /// Forgets the logs of activities that have left the history.
    func removeEntries(except ids: Set<String>, store: ProjectStore) {
        memory.withLock { $0 = $0.filter { ids.contains($0.key) } }
        let directory = Self.directory(store)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasSuffix(".json") && !ids.contains(String(name.dropLast(5))) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
