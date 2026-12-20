import Foundation

/// A privacy service that `simctl privacy` can grant, revoke, or reset.
public struct PrivacyService: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String

    /// The services simctl accepts. Camera works though `simctl help privacy` doesn't list it.
    public static let all = [
        PrivacyService(id: "all", name: "All services"),
        PrivacyService(id: "location", name: "Location while in use"),
        PrivacyService(id: "location-always", name: "Location always"),
        PrivacyService(id: "photos", name: "Photos"),
        PrivacyService(id: "photos-add", name: "Add photos only"),
        PrivacyService(id: "contacts", name: "Contacts"),
        PrivacyService(id: "contacts-limited", name: "Basic contact info"),
        PrivacyService(id: "calendar", name: "Calendar"),
        PrivacyService(id: "reminders", name: "Reminders"),
        PrivacyService(id: "camera", name: "Camera"),
        PrivacyService(id: "microphone", name: "Microphone"),
        PrivacyService(id: "media-library", name: "Media library"),
        PrivacyService(id: "motion", name: "Motion and fitness"),
        PrivacyService(id: "siri", name: "Siri"),
    ]

    /// Permissions people expect here that simctl can't change, with what to do instead.
    public static let unsupported = [
        (
            name: "Notifications",
            reason:
                "simctl can't grant, revoke, or reset the notification permission. Answer the app's prompt, or delete the app and run it again to be asked again."
        )
    ]
}

public enum PrivacyAction: String, CaseIterable, Sendable {
    case grant, revoke, reset
}

public enum Appearance: String, CaseIterable, Sendable {
    case light, dark
}

/// A latitude and longitude, written as `simctl location set` takes it.
public struct Coordinate: Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double

    /// Parses `37.3349,-122.0090`, with or without spaces.
    public init?(_ text: String) {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard parts.count == 2, let latitude = Double(parts[0]), let longitude = Double(parts[1]),
            (-90...90).contains(latitude), (-180...180).contains(longitude)
        else { return nil }
        self.latitude = latitude
        self.longitude = longitude
        self.text = parts.joined(separator: ",")
    }

    /// The coordinate as it was entered, without spaces, so a recent value reads the way the person wrote it.
    public let text: String
}

public enum SimulatorURL {
    /// The URL to open, or nil unless `text` is a URL with a scheme, such as `myapp://item/42` or `https://…`.
    public static func parse(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard
            !text.unicodeScalars.contains(where: {
                CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
            }),
            let url = URL(string: text), let scheme = url.scheme, !scheme.isEmpty, text.count > scheme.count + 1
        else { return nil }
        return text
    }
}

/// Values a person entered recently, newest first.
public enum RecentValues {
    public static let limit = 10

    public static func adding(_ value: String, to values: [String]) -> [String] {
        Array(([value] + values.filter { $0 != value }).prefix(limit))
    }
}

/// Push payload files in a project: its `.apns` and `.json` files, outside build products, dependencies, and asset
/// catalogs. Files are listed, not read, and a link to a file outside the project is left out.
public enum PushPayloads {
    static let skippedDirectories: Set<String> = [
        ".build", "build", "DerivedData", "Pods", "Carthage", "node_modules", "SourcePackages",
    ]
    static let skippedExtensions: Set<String> = [
        "xcodeproj", "xcworkspace", "xcassets", "xcresult", "app", "framework", "xcframework", "bundle",
    ]

    /// Paths relative to `directory`, sorted. Stops looking after `limit` files or `budget` entries so a large
    /// folder doesn't stall the menu.
    public static func find(in directory: URL, limit: Int = 200, budget: Int = 20_000) -> [String] {
        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        // The enumerator doesn't descend into linked folders.
        guard
            let enumerator = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }
        var found: [String] = []
        var visited = 0
        for case let url as URL in enumerator {
            visited += 1
            guard visited <= budget, found.count < limit else { break }
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                if skippedDirectories.contains(url.lastPathComponent)
                    || skippedExtensions.contains(url.pathExtension)
                {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard ["apns", "json"].contains(url.pathExtension.lowercased()) else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(root.path + "/") else { continue }
            if values?.isSymbolicLink == true {
                guard Store.contains(url, in: root) else { continue }
            }
            found.append(String(path.dropFirst(root.path.count + 1)))
        }
        return found.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

extension XcodeClient {
    /// Throws a message saying what to do when `simulator` isn't booted.
    public func requireBooted(_ simulator: Destination) async throws {
        guard simulator.isSimulator else { throw AppError("\(simulator.name) isn't a simulator") }
        guard let state = try await simulatorStates()[simulator.id] else {
            throw AppError("\(simulator.name) is no longer available. Refresh Devices and choose another simulator.")
        }
        guard state == "Booted" else {
            throw AppError("\(simulator.name) isn't booted. Open it from the Devices window, then try again.")
        }
    }

    /// Throws a message saying what to do when the app isn't installed on `simulator`.
    public func requireInstalled(_ bundleID: String, on simulator: Destination) async throws {
        do { try await runner.run("xcrun", ["simctl", "get_app_container", simulator.id, bundleID]) } catch {
            if error is CancellationError { throw error }
            throw AppError("\(bundleID) isn't installed on \(simulator.name). Build and run it there first.")
        }
    }

    /// The bundle identifier of the scheme's app, from its build settings. A configuration can change it.
    public func appBundleID(
        _ container: Container, scheme: String, configuration: String? = nil, destination: Destination
    ) async throws -> String {
        let arguments =
            container.arguments + ["-scheme", scheme] + (configuration.map { ["-configuration", $0] } ?? []) + [
                "-destination", "id=\(destination.id)", "-showBuildSettings", "-json",
            ]
        let lock = try container.lockPackages()
        defer { try? lock?.close() }
        return try Self.runnableProduct(await runner.run("xcodebuild", arguments)).bundleID
    }

    public func openURL(_ url: String, on simulator: Destination) async throws {
        try await runner.run("xcrun", ["simctl", "openurl", simulator.id, url])
    }

    public func sendPush(_ file: String, bundleID: String, to simulator: Destination) async throws {
        guard FileManager.default.fileExists(atPath: file) else { throw AppError("No payload file at \(file)") }
        try await runner.run("xcrun", ["simctl", "push", simulator.id, bundleID, file])
    }

    public func setPrivacy(
        _ action: PrivacyAction, _ service: PrivacyService, bundleID: String, on simulator: Destination
    ) async throws {
        try await runner.run("xcrun", ["simctl", "privacy", simulator.id, action.rawValue, service.id, bundleID])
    }

    public func setLocation(_ coordinate: Coordinate, on simulator: Destination) async throws {
        try await runner.run("xcrun", ["simctl", "location", simulator.id, "set", coordinate.text])
    }

    public func setAppearance(_ appearance: Appearance, on simulator: Destination) async throws {
        try await runner.run("xcrun", ["simctl", "ui", simulator.id, "appearance", appearance.rawValue])
    }
}
