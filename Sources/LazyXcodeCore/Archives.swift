import Foundation

/// How Xcode signs and packages an export that doesn't use one of the project's export options plists.
public enum ExportMethod: String, CaseIterable, Codable, Sendable {
    case appStoreConnect = "app-store-connect"
    /// Ad hoc, which Xcode now calls Release Testing.
    case adHoc = "release-testing"
    /// Development, which Xcode now calls Debugging.
    case development = "debugging"
    case developerID = "developer-id"
    public var title: String {
        switch self {
        case .appStoreConnect: "App Store Connect"
        case .adHoc: "Ad hoc"
        case .development: "Development"
        case .developerID: "Developer ID"
        }
    }
}

/// The export options an export activity gives Xcode.
public enum ExportOptions: Hashable, Sendable {
    /// A minimal plist with this method and automatic signing.
    case method(ExportMethod)
    /// An export options plist from the project.
    case plist(URL)

    public var title: String {
        switch self {
        case .method(let method): method.title
        case .plist(let url): url.lastPathComponent
        }
    }

    /// Writes the plist that the export gives Xcode. Its `destination` is always `export`, even when the project's
    /// plist says `upload`, so an export never uploads to App Store Connect.
    ///
    /// - Returns: What was changed from the project's plist, for the activity's log.
    @discardableResult
    public func write(to url: URL) throws -> [String] {
        var options: [String: Any]
        var notes: [String] = []
        switch self {
        case .method(let method):
            options = ["method": method.rawValue, "signingStyle": "automatic"]
        case .plist(let source):
            guard let data = try? Data(contentsOf: source),
                let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { throw AppError("Could not read the export options in \(source.path)") }
            options = values
            if let destination = values["destination"] as? String, destination != "export" {
                notes.append(
                    "\(source.lastPathComponent) sets destination to \(destination). lazyxcode only exports, so it "
                        + "uses export.")
            }
        }
        options["destination"] = "export"
        try PropertyListSerialization.data(fromPropertyList: options, format: .xml, options: 0)
            .write(to: url, options: .atomic)
        return notes
    }

    /// The export options plists in a project's directory: plists with a `method`, such as `ExportOptions.plist`.
    /// Looks `depth` folders down at most, and skips hidden folders, bundles, build products, and dependencies.
    public static func find(in directory: URL, depth: Int = 4, limit: Int = 50) -> [URL] {
        let skipped: Set<String> = ["build", "Build", "DerivedData", "Pods", "Carthage", "node_modules", "vendor"]
        guard
            let files = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }
        var found: [URL] = []
        var visited = 0
        for case let url as URL in files {
            visited += 1
            guard visited <= 20_000, found.count < limit, !Task.isCancelled else { break }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values?.isDirectory == true {
                if files.level >= depth || skipped.contains(url.lastPathComponent) { files.skipDescendants() }
                continue
            }
            guard url.pathExtension == "plist", (values?.fileSize ?? .max) <= 256 * 1024,
                let data = try? Data(contentsOf: url),
                let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                plist["method"] is String
            else { continue }
            found.append(url.standardizedFileURL)
        }
        return found.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
}

/// What an export activity exports with, and where it writes.
public struct ExportDetails: Codable, Hashable, Sendable {
    /// The export method's name, or the file name of the project's options plist.
    public var options: String
    /// The plist given to Xcode.
    public var optionsPath: String
    /// The folder Xcode exports to.
    public var directory: String
    /// The file Xcode wrote, such as `App.ipa`, once the export has succeeded.
    public var file: String?
    public init(options: String, optionsPath: String, directory: String, file: String? = nil) {
        self.options = options
        self.optionsPath = optionsPath
        self.directory = directory
        self.file = file
    }
}

/// An archive that lazyxcode made, with the version and build number from its Info.plist.
public struct ArchiveSummary: Hashable, Identifiable, Sendable {
    public var path: String
    public var scheme: String
    public var destination: Destination
    /// The app's name, or the archive's when it holds no app.
    public var name: String
    public var version: String
    public var build: String
    public var createdAt: Date
    public var id: String { path }
    /// `App · 1.2 (45) · Dec 20, 2026 at 2:03 PM`.
    public var title: String {
        "\(scheme) · \(version) (\(build)) · \(createdAt.formatted(date: .abbreviated, time: .shortened))"
    }

    /// Reads the archive's Info.plist, or returns nil when the archive is gone.
    init?(_ entry: ProjectStore.ArchiveEntry) {
        let info = URL(fileURLWithPath: entry.path).appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: info),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        let app = plist["ApplicationProperties"] as? [String: Any] ?? [:]
        path = entry.path
        scheme = plist["SchemeName"] as? String ?? entry.scheme
        destination = entry.destination
        name =
            (app["ApplicationPath"] as? String).map {
                URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
            }
            ?? plist["Name"] as? String ?? entry.scheme
        version = app["CFBundleShortVersionString"] as? String ?? "?"
        build = app["CFBundleVersion"] as? String ?? "?"
        createdAt = plist["CreationDate"] as? Date ?? entry.createdAt
    }
}

extension Store {
    /// Xcode's default Archives folder, where Organizer lists archives.
    public static var archiveRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Developer/Xcode/Archives")
    }
}

extension ProjectStore {
    struct ArchiveEntry: Codable {
        var path: String
        var scheme: String
        var destination: Destination
        var createdAt: Date
    }
    private struct ArchiveList: Codable {
        var version = 1
        var archives: [ArchiveEntry]
    }
    private var archiveListURL: URL { state.appendingPathComponent("archives.json") }

    /// Where the archive activity `id` of `scheme`, started at `date`, goes: a folder for the day in the Archives
    /// folder, like Xcode's own archives. Every project and lazyxcode process shares that folder, so the name ends
    /// with the activity's ID, and two archives of a scheme started in the same second get a bundle each.
    public func archiveURL(scheme: String, date: Date, id: String) -> URL {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd"
        let time = DateFormatter()
        time.locale = day.locale
        time.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = scheme.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return archiveRoot.appendingPathComponent(day.string(from: date))
            .appendingPathComponent("\(name) \(time.string(from: date)) \(id).xcarchive")
    }

    /// Adds a finished archive to the project's list. Archives that have since been deleted, such as in Organizer,
    /// drop out of it.
    public func recordArchive(path: String, scheme: String, destination: Destination, createdAt: Date) throws {
        try Store.withLock(state.appendingPathComponent("archives.lock")) {
            let saved = (try? Store.read(ArchiveList.self, from: archiveListURL).archives) ?? []
            let kept = saved.filter { $0.path != path && FileManager.default.fileExists(atPath: $0.path) }
            let entry = ArchiveEntry(path: path, scheme: scheme, destination: destination, createdAt: createdAt)
            try Store.write(ArchiveList(archives: [entry] + kept), to: archiveListURL)
        }
    }

    /// The project's archives that still exist, newest first.
    public func archives() -> [ArchiveSummary] {
        let entries = (try? Store.read(ArchiveList.self, from: archiveListURL).archives) ?? []
        return entries.compactMap(ArchiveSummary.init).sorted { $0.createdAt > $1.createdAt }
    }
}
