import Foundation

/// The app's argv and environment. These travel with a run request, never its history record.
public struct LaunchOptions: Codable, Hashable, Sendable {
    public var arguments: [String] = []
    public var environment: [String: String] = [:]
    public init() {}
}

public struct LaunchSettings: Sendable {
    public struct Row: Codable, Equatable, Sendable {
        fileprivate var source: String?
        public var key: String?
        public var value: String
        public var enabled: Bool
        public init(key: String? = nil, value: String, enabled: Bool = true) {
            self.key = key
            self.value = value
            self.enabled = enabled
        }
        public var text: String { (key.map { $0 + "=" } ?? "") + value }
        public static func variable(_ text: String) -> Row? {
            guard let equals = text.firstIndex(of: "="), equals != text.startIndex,
                !text[..<equals].contains(where: \.isWhitespace)
            else { return nil }
            return Row(key: String(text[..<equals]), value: String(text[text.index(after: equals)...]))
        }
    }

    public var rows: [Row] = []

    public var options: LaunchOptions {
        var result = LaunchOptions()
        for row in rows where row.enabled {
            if let key = row.key {
                result.environment[key] = row.value
            } else {
                result.arguments += Self.arguments(row.value)
            }
        }
        return result
    }

    /// One Run row can contain a flag and its value. Group quoted words without running a shell.
    private static func arguments(_ line: String) -> [String] {
        var words: [String] = []
        var word: String?
        var quote: Character?
        var escaped = false
        for character in line {
            if escaped {
                escaped = false
            } else if character == "\\", quote != "'" {
                escaped = true
                continue
            } else if let current = quote {
                if character == current {
                    quote = nil
                    continue
                }
            } else if character == "\"" || character == "'" {
                quote = character
                if word == nil { word = "" }
                continue
            } else if character.isWhitespace {
                if let word { words.append(word) }
                word = nil
                continue
            }
            if word == nil { word = "" }
            word?.append(character)
        }
        if escaped { word = (word ?? "") + "\\" }
        if let word { words.append(word) }
        return words
    }

    /// Identify a scheme argument by its text and occurrence, and a variable by name.
    /// A new or reordered row in Xcode should not inherit an unrelated edit.
    init(rows: [Row] = []) {
        var counts: [String: Int] = [:]
        defaults = rows.map { row in
            var row = row
            let id = row.key.map { "env:" + $0 } ?? "arg:" + row.value
            let occurrence = counts[id, default: 0]
            counts[id] = occurrence + 1
            row.source = Store.shortHash("\(occurrence)\0" + id)
            return row
        }
        self.rows = defaults
    }
    private let defaults: [Row]
    public var hasOverrides: Bool { rows != defaults }
    public mutating func reset() {
        rows = defaults
        absent = Overrides()
    }

    /// Save only the fields the user changed. Toggling a variable must not pin its value.
    fileprivate struct Overrides: Codable, Equatable {
        struct Edit: Codable, Equatable {
            var key: String?
            var value: String?
            var enabled: Bool?
        }
        var edits: [String: Edit] = [:]
        var removed: Set<String> = []
        var added: [Row] = []
    }
    fileprivate var saved = Overrides()
    // A different revision may omit scheme rows. Keep their overrides until an explicit reset.
    private var absent = Overrides()
    fileprivate var overrides: Overrides {
        var result = absent
        for original in defaults {
            guard let source = original.source else { continue }
            guard let row = rows.first(where: { $0.source == source }) else {
                result.removed.insert(source)
                continue
            }
            if row != original {
                result.edits[source] = .init(
                    key: row.key == original.key ? nil : row.key,
                    value: row.value == original.value ? nil : row.value,
                    enabled: row.enabled == original.enabled ? nil : row.enabled)
            }
        }
        result.added = rows.filter { $0.source == nil }
        return result
    }

    fileprivate mutating func apply(_ overrides: Overrides) {
        saved = overrides
        let sources = Set(defaults.compactMap(\.source))
        absent.edits = overrides.edits.filter { !sources.contains($0.key) }
        absent.removed = overrides.removed.subtracting(sources)
        rows =
            defaults.compactMap { row in
                guard let source = row.source, !overrides.removed.contains(source) else { return nil }
                guard let edit = overrides.edits[source] else { return row }
                var row = row
                row.key = edit.key ?? row.key
                row.value = edit.value ?? row.value
                row.enabled = edit.enabled ?? row.enabled
                return row
            } + overrides.added
    }
}

extension ProjectStore {
    private func launchURL(_ scheme: String) -> URL {
        state.appendingPathComponent("launch/\(Store.shortHash(scheme)).json")
    }

    private func savedOverrides(_ url: URL) throws -> LaunchSettings.Overrides {
        guard FileManager.default.fileExists(atPath: url.path) else { return .init() }
        return try Store.read(LaunchSettings.Overrides.self, from: url)
    }

    public func hasLaunchOverrides(for scheme: String, client: XcodeClient) -> Bool {
        guard !scheme.isEmpty, FileManager.default.fileExists(atPath: launchURL(scheme).path) else { return false }
        return (try? launchSettings(for: scheme, client: client).hasOverrides) == true
    }

    public func launchSettings(for scheme: String, client: XcodeClient) throws -> LaunchSettings {
        var settings = client.launchSettings(container, scheme: scheme)
        settings.apply(try savedOverrides(launchURL(scheme)))
        return settings
    }

    public func saveLaunchSettings(_ settings: inout LaunchSettings, for scheme: String) throws {
        let url = launchURL(scheme)
        try Store.withLock(url.appendingPathExtension("lock")) {
            guard try savedOverrides(url) == settings.saved else {
                throw AppError("Settings changed in another window. Reopen to edit.")
            }
            let overrides = settings.overrides
            if overrides != LaunchSettings.Overrides() {
                try Store.write(overrides, to: url)
            } else if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            settings.saved = overrides
        }
    }
}
