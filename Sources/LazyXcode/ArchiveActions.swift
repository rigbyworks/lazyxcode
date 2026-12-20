import Foundation
import LazyXcodeCore

extension WorkspaceModel {
    /// Why the selected Target can't be archived or exported, or nil when it can.
    var archiveUnavailableReason: String? {
        guard let destination, !scheme.isEmpty else { return "Choose a scheme and destination first" }
        guard !destination.isSimulator else {
            return "Simulator builds can't be archived or exported for distribution. Choose a device or Mac target."
        }
        return nil
    }

    /// Archiving the selected scheme, then the project's archives, each of which opens its export choices.
    func archiveMenu() {
        guard !cloudMode, let manager else { return }
        if let reason = archiveUnavailableReason {
            status = reason
            return
        }
        let platform = destination.map { $0.isMac ? "the Mac" : "\($0.platform) devices" } ?? ""
        // The scheme's Archive configuration, never the one chosen for builds, runs, and tests.
        let configuration = buildConfiguration(for: .archive).map { " · \($0)" } ?? ""
        showMenu(
            "Archives",
            [MenuItem("Archive \(scheme) for \(platform)\(configuration)", id: "archive") { self.startArchive() }]
                + archiveItems(manager.store.archives()))
    }

    /// The project's archives, to choose one to export.
    func exportArchiveMenu() {
        guard !cloudMode, let manager else { return }
        if let reason = archiveUnavailableReason {
            closeMenu()
            status = reason
            return
        }
        let archives = manager.store.archives()
        guard !archives.isEmpty else {
            closeMenu()
            status = "No archives yet. Press A to archive \(scheme)."
            return
        }
        showMenu("Export an archive", archiveItems(archives))
    }

    private func archiveItems(_ archives: [ArchiveSummary]) -> [MenuItem] {
        archives.map { archive in MenuItem(archive.title, id: archive.path) { self.exportMenu(archive) } }
    }

    func startArchive() {
        closeMenu()
        if let reason = archiveUnavailableReason {
            status = reason
            return
        }
        queue(.archive)
    }

    /// The export methods, then the project's export options plists.
    func exportMenu(_ archive: ArchiveSummary) {
        if let reason = archiveUnavailableReason {
            closeMenu()
            status = reason
            return
        }
        let directory = URL(fileURLWithPath: container.path).deletingLastPathComponent()
        load("Looking for export options in the project...") {
            let search = Task.detached(priority: .userInitiated) { ExportOptions.find(in: directory) }
            let plists = await withTaskCancellationHandler {
                await search.value
            } onCancel: {
                search.cancel()
            }
            try Task.checkCancellation()
            let methods = ExportMethod.allCases.map { method in
                MenuItem(method.title, id: method.rawValue) { self.startExport(archive, .method(method)) }
            }
            let files = plists.map { plist in
                MenuItem("Options file: " + Self.relativePath(plist, in: directory), id: plist.path) {
                    self.startExport(archive, .plist(plist))
                }
            }
            self.showMenu(
                "Export \(archive.name) \(archive.version) (\(archive.build))", methods + files,
                nested: self.menu != nil)
            self.status =
                plists.isEmpty
                ? "No export options plists in the project. Choose a method."
                : "Choose a method or one of the project's \(plists.count) export options plists."
        }
    }

    private static func relativePath(_ url: URL, in directory: URL) -> String {
        let base = directory.standardizedFileURL.path + "/"
        return url.path.hasPrefix(base) ? String(url.path.dropFirst(base.count)) : url.path
    }

    func startExport(_ archive: ArchiveSummary, _ options: ExportOptions) {
        closeMenu()
        if let reason = archiveUnavailableReason {
            status = reason
            return
        }
        queue(.export, export: (archive, options))
    }

    /// Enter on an archive or export in Activity: export the archive, or reach the exported file.
    func openArchiveActivity(_ record: BuildRecord) {
        guard !record.phase.active else {
            status = "This activity is still running"
            return
        }
        guard let path = record.outputPath else {
            status = "This \(record.operationLabel.lowercased()) didn't finish, so there's no file to open"
            return
        }
        if record.operation == .archive {
            guard let archive = manager?.store.archives().first(where: { $0.path == path }) else {
                status = "The archive is gone: \(path)"
                return
            }
            exportMenu(archive)
            return
        }
        showMenu(
            "Exported file",
            [
                MenuItem("Copy path") {
                    self.closeMenu()
                    self.copyActivityPath()
                },
                MenuItem("Show in Finder") {
                    self.closeMenu()
                    self.load("Opening Finder...") { try await self.client.runner.run("open", ["-R", path]) }
                },
            ])
    }

    /// Copies the selected activity's archive or exported file, or a crashed run's crash report.
    func copyActivityPath() {
        guard let record = selectedRecord, record.operation == .archive || record.operation == .export else {
            copyCrashReportPath()
            return
        }
        guard let path = record.outputPath else {
            status =
                record.phase.active
                ? "This activity is still running"
                : "This \(record.operationLabel.lowercased()) didn't finish, so there's no file to copy"
            return
        }
        status = copyPath(path) ? "Copied \(path)" : "Copy failed"
    }
}

extension BuildRecord {
    /// How to fix an export that Xcode couldn't sign, since lazyxcode never lets Xcode create certificates or change
    /// profiles.
    static let exportSigningHelp = [
        "If the export couldn't be signed: lazyxcode uses only the certificates and profiles on this Mac,",
        "and never creates or changes them. Add the distribution certificate and profiles for the method you",
        "chose, such as by downloading them in Xcode > Settings > Accounts > Download Manual Profiles,",
        "or export with an options plist that names them with signingStyle manual.",
    ]
    /// The archive that an archive made, or the file that an export wrote, once it has succeeded.
    var outputPath: String? {
        guard phase == .succeeded else { return nil }
        switch operation {
        case .archive: return archivePath
        case .export: return export?.file
        default: return nil
        }
    }

    /// What an archive or export made, after its build output.
    var archiveSection: String? {
        switch operation {
        case .archive:
            guard let path = outputPath else { return nil }
            return "ARCHIVE\n  \(path)\n\n[Enter] Export   [Y] Copy path"
        case .export:
            guard let export else { return nil }
            var lines = ["EXPORT", "  \(export.options) · export only, nothing uploaded"]
            if let archivePath { lines.append("  Archive: \(archivePath)") }
            if phase == .buildFailed { lines += [""] + Self.exportSigningHelp }
            if let path = outputPath {
                lines += ["  Exported: \(path)", "", "[Enter] Copy or show in Finder   [Y] Copy path"]
            }
            return lines.joined(separator: "\n")
        default:
            return nil
        }
    }
}
