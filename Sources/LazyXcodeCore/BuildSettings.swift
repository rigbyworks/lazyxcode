import Foundation

/// The resolved build settings of one target, as `xcodebuild -showBuildSettings` reports them.
public struct TargetBuildSettings: Codable, Equatable, Sendable {
    public var target: String
    public var settings: [String: String]
    public init(target: String, settings: [String: String]) {
        self.target = target
        self.settings = settings
    }

    /// The configuration Xcode resolved the settings for, such as `Debug`.
    public var configuration: String? { settings["CONFIGURATION"].flatMap { $0.isEmpty ? nil : $0 } }

    /// The settings whose name or value contains `filter`, ignoring case. An empty filter keeps them all.
    public func filtered(_ filter: String) -> TargetBuildSettings {
        guard !filter.isEmpty else { return self }
        return TargetBuildSettings(
            target: target,
            settings: settings.filter { BuildSettingDifference.matches(filter, name: $0.key, values: [$0.value]) })
    }

    /// `NAME = value`, the form Xcode's configuration files use.
    public static func line(_ name: String, _ value: String) -> String { "\(name) = \(value)" }
}

/// A setting whose value differs between two sets of settings of the same target. A nil value is a setting that
/// only the other set has.
public struct BuildSettingDifference: Codable, Equatable, Sendable {
    public var target: String
    public var name: String
    public var left: String?
    public var right: String?
    public init(target: String, name: String, left: String?, right: String?) {
        self.target = target
        self.name = name
        self.left = left
        self.right = right
    }

    /// The settings that differ in the targets both sets have, in the order of `left`'s targets, then by name.
    public static func compare(_ left: [TargetBuildSettings], _ right: [TargetBuildSettings]) -> [Self] {
        left.flatMap { target -> [Self] in
            guard let other = right.first(where: { $0.target == target.target }) else { return [] }
            let names = Set(target.settings.keys).union(other.settings.keys).sorted()
            return names.compactMap { name in
                let values = (target.settings[name], other.settings[name])
                return values.0 == values.1
                    ? nil : Self(target: target.target, name: name, left: values.0, right: values.1)
            }
        }
    }

    /// Whether the setting's name or one of its values contains `filter`, ignoring case.
    public static func matches(_ filter: String, name: String, values: [String?]) -> Bool {
        filter.isEmpty || name.localizedCaseInsensitiveContains(filter)
            || values.contains { $0?.localizedCaseInsensitiveContains(filter) == true }
    }
}

extension XcodeClient {
    /// The arguments that ask Xcode for a scheme's resolved settings. Without a configuration, Xcode uses the one
    /// the scheme builds with, as lazyxcode's builds do.
    static func buildSettingsArguments(
        _ container: Container, scheme: String, configuration: String? = nil, destination: String?,
        derivedData: String?
    ) -> [String] {
        var arguments = container.arguments + ["-scheme", scheme]
        if let configuration { arguments += ["-configuration", configuration] }
        if let destination { arguments += ["-destination", "id=\(destination)"] }
        if let derivedData { arguments += ["-derivedDataPath", derivedData] }
        return arguments + ["-showBuildSettings", "-json"]
    }

    /// The resolved settings of each target the scheme builds, for a configuration and destination. With the
    /// DerivedData lazyxcode builds into, paths such as `BUILT_PRODUCTS_DIR` are the ones its builds use.
    public func buildSettings(
        _ container: Container, scheme: String, configuration: String? = nil, destination: String? = nil,
        derivedData: String? = nil
    ) async throws -> [TargetBuildSettings] {
        let lock = try container.lockPackages()
        defer { try? lock?.close() }
        return try Self.parseBuildSettings(
            await metadata(
                Self.buildSettingsArguments(
                    container, scheme: scheme, configuration: configuration, destination: destination,
                    derivedData: derivedData)))
    }

    /// Reads the output of `xcodebuild -showBuildSettings -json`.
    public static func parseBuildSettings(_ data: Data) throws -> [TargetBuildSettings] {
        let document = try JSONValue.decode(data)
        guard case .array(let entries) = document else { throw AppError("Xcode returned invalid build settings") }
        return entries.map { entry in
            TargetBuildSettings(
                target: entry["target"].string,
                settings: entry["buildSettings"].object.compactMapValues { value in
                    switch value {
                    case .string(let text): text
                    case .number(let number): number.formatted(.number.grouping(.never))
                    case .bool(let flag): flag ? "YES" : "NO"
                    default: nil
                    }
                })
        }
    }

    /// The build configurations of the project, or of the projects in the workspace, such as `Debug` and
    /// `Release`. Read from the project files, without asking Xcode.
    public func configurations(_ container: Container) -> [String] {
        var names: [String] = []
        var visited = Set<String>()
        func read(_ bundle: URL) {
            guard visited.insert(bundle.resolvingSymlinksInPath().path).inserted else { return }
            if bundle.pathExtension == "xcworkspace" {
                for reference in Self.workspaceReferences(bundle) { read(reference) }
                return
            }
            guard bundle.pathExtension == "xcodeproj",
                let data = try? Data(contentsOf: bundle.appendingPathComponent("project.pbxproj")),
                let project = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                let objects = project["objects"] as? [String: [String: Any]],
                let root = (project["rootObject"] as? String).flatMap({ objects[$0] }),
                let list = (root["buildConfigurationList"] as? String).flatMap({ objects[$0] }),
                let configurations = list["buildConfigurations"] as? [String]
            else { return }
            for name in configurations.compactMap({ objects[$0]?["name"] as? String })
            where !name.isEmpty && !names.contains(name) {
                names.append(name)
            }
        }
        read(URL(fileURLWithPath: container.path))
        return names
    }
}
