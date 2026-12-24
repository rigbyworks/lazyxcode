import Foundation

/// Last-known metadata for immediate display while Xcode checks the current project and devices.
public struct DiscoveryCache: Sendable {
    // Entries seed the UI only. Every launch still asks Xcode for the current choices.
    private let maximumAge: TimeInterval = 60 * 86_400
    private let root: URL
    /// Shared by the repository's git worktrees, so a new one starts with the choices found in the others.
    private let shared: URL?
    private struct Entry<Value: Codable>: Codable {
        let savedAt: Date
        let value: Value
    }

    public init(store: ProjectStore) {
        root = store.cache.appendingPathComponent("discovery")
        shared = Self.repositoryKey(store.container).map {
            store.cache.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("discovery/\($0)")
        }
    }

    public func schemes() -> [String]? { read("schemes") }
    public func destinations(scheme: String) -> [Destination]? {
        read("destinations-" + Store.shortHash(scheme))
    }
    public func saveSchemes(_ schemes: [String]) {
        write(schemes, name: "schemes")
    }
    public func saveDestinations(_ destinations: [Destination], scheme: String) {
        write(destinations, name: "destinations-" + Store.shortHash(scheme))
    }

    /// Identifies a project by its git repository and its path within a checkout. Nil outside a repository.
    static func repositoryKey(_ container: Container) -> String? {
        let project = URL(fileURLWithPath: container.path).resolvingSymlinksInPath()
        var checkout = project.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: checkout.appendingPathComponent(".git").path) {
            guard checkout.path != "/" else { return nil }
            checkout.deleteLastPathComponent()
        }
        func line(_ file: URL) -> String? {
            (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var repository = checkout.appendingPathComponent(".git")
        // A worktree's .git is a file naming its own directory, which names the repository's.
        if let link = line(repository), link.hasPrefix("gitdir: ") {
            repository = URL(fileURLWithPath: String(link.dropFirst("gitdir: ".count)), relativeTo: checkout)
            if let common = line(repository.appendingPathComponent("commondir")) {
                repository = URL(
                    fileURLWithPath: common,
                    relativeTo: URL(fileURLWithPath: repository.path, isDirectory: true))
            }
        }
        let relative = project.path.dropFirst(checkout.path.count)
        return Store.shortHash(
            [repository.standardizedFileURL.resolvingSymlinksInPath().path, container.kind.rawValue, String(relative)]
                .joined(separator: "\0"))
    }

    private func read<Value: Codable>(_ name: String) -> Value? {
        for directory in [root, shared].compactMap({ $0 }) {
            if let entry = try? Store.read(Entry<Value>.self, from: directory.appendingPathComponent(name + ".json")),
                (0..<maximumAge).contains(Date().timeIntervalSince(entry.savedAt))
            {
                return entry.value
            }
        }
        return nil
    }
    private func write<Value: Codable>(_ value: Value, name: String) {
        // Caching is optional. A read-only cache must not prevent discovery.
        for directory in [root, shared].compactMap({ $0 }) {
            try? Store.write(Entry(savedAt: Date(), value: value), to: directory.appendingPathComponent(name + ".json"))
        }
    }
}
