import Foundation

extension Container {
    /// DerivedData slots are independent, but all Xcode queries share one Package.resolved.
    /// Lock the bundle itself so replacing the pins doesn't release the lock.
    func lockPackages(exclusive: Bool = false) throws -> FileHandle? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        if descriptor < 0, errno == ENOENT, !exclusive { return nil }
        guard descriptor >= 0 else { throw AppError("Could not open \(name) for package access.") }
        guard flock(descriptor, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            close(descriptor)
            throw AppError("Packages for \(name) are in use. Wait for the other activity to finish.")
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    // The file and even its parent directories can be absent until the first resolution.
    // Reject symlinks within the bundle before reading or replacing project files.
    func resolvedFile() throws -> URL {
        var file = URL(fileURLWithPath: path)
        let workspace = kind == .project ? ["project.xcworkspace"] : []
        for component in workspace + ["xcshareddata", "swiftpm", "Package.resolved"] {
            file.appendPathComponent(component)
            if (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw AppError("Cannot manage packages through a symbolic link at \(file.path).")
            }
        }
        return file
    }
}

public struct PackagePin: Equatable, Sendable {
    public let name: String
    public let location: String
    let version: String
    let revision: String
    let branch: String
    public var reference: String { version.isEmpty ? revision : version }

    public static func read(in container: Container) throws -> [PackagePin] {
        try decode(contents(container.resolvedFile()))
    }

    static func contents(_ file: URL) throws -> Data? {
        do { return try Data(contentsOf: file) } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    static func decode(_ data: Data?) throws -> [PackagePin] {
        guard let data else { return [] }
        let invalid = AppError("Cannot read pins from Package.resolved. Check its format.")
        guard let document = try? JSONValue.decode(data) else { throw invalid }
        let legacy = document["version"].number == 1
        guard case .array(let pins) = (legacy ? document["object"] : document)["pins"] else { throw invalid }
        var names: Set<String> = []
        return try pins.map { pin in
            let state = pin["state"]
            let name = pin[legacy ? "package" : "identity"].string
            let location = pin[legacy ? "repositoryURL" : "location"].string
            let result = PackagePin(
                name: name, location: XcodeClient.redactPackageURLs(location),
                version: state["version"].string, revision: state["revision"].string, branch: state["branch"].string)
            guard !name.isEmpty, names.insert(name).inserted, !result.reference.isEmpty else { throw invalid }
            return result
        }.sorted { $0.name < $1.name }
    }

    static func changes(from old: [PackagePin], to new: [PackagePin]) -> [String] {
        let before = Dictionary(uniqueKeysWithValues: old.map { ($0.name, $0) })
        let after = Dictionary(uniqueKeysWithValues: new.map { ($0.name, $0) })
        return Set(before.keys).union(after.keys).sorted().compactMap { name in
            let a = before[name]
            let b = after[name]
            guard a != b else { return nil }
            func label(_ pin: PackagePin?) -> String {
                guard let pin else { return "—" }
                if a?.location != b?.location, a != nil, b != nil { return pin.reference + " " + pin.location }
                if a?.reference == b?.reference {
                    return [pin.branch, pin.revision].filter { !$0.isEmpty }.joined(separator: " ")
                }
                return pin.reference
            }
            return "\(name)  \(label(a)) → \(label(b))"
        }
    }
}

extension XcodeClient {
    static func redactPackageURLs(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?i)((?:https?|ssh)://)[^/\s@]+@"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(
                of: #"(?i)((?:https?|ssh)://[^\s?#]+)[?#][^\s'"‘’<>]*"#, with: "$1", options: .regularExpression)
    }

    static func packageAuthenticationError(_ output: String, pins: [PackagePin] = []) -> AppError? {
        let lines = redactPackageURLs(output).components(separatedBy: .newlines)
        let failures = [
            "authentication failed", "authentication required", "could not read username",
            "could not read password", "permission denied (publickey", "invalid username or password",
            "credentials were rejected", "repository not found", "returned error: 401", "returned error: 403",
        ]
        guard
            let index = lines.firstIndex(where: { line in
                failures.contains { line.localizedCaseInsensitiveContains($0) }
            })
        else { return nil }
        let pattern = #"(?:https?://|ssh://|git@)[^\s'"‘’<>]+[/:][^\s'"‘’<>/]+"#
        let nearby = Array(lines[...index].reversed()) + lines.dropFirst(index + 1)
        let diagnostics = nearby.filter { line in
            ["fatal:", "failed", "error:", "could not clone", "couldn’t fetch"].contains {
                line.localizedCaseInsensitiveContains($0)
            }
        }
        for line in [lines[index]] + diagnostics + nearby {
            if let range = line.range(of: pattern, options: .regularExpression) {
                let repository = line[range].trimmingCharacters(in: CharacterSet(charactersIn: ":,.)/"))
                return AppError("Authentication failed for \(repository). Check your Git credentials.")
            }
        }
        let pin = pins.count == 1 ? pins.first : pins.first { output.localizedCaseInsensitiveContains($0.name) }
        return AppError(
            "Authentication failed for \(pin?.location ?? "a package repository"). Check your Git credentials.")
    }

    func resolvePackages(_ record: BuildRecord, log: ActivityLog) async throws -> String {
        let lock = try record.container.lockPackages(exclusive: true)
        defer { try? lock?.close() }
        let file = try record.container.resolvedFile()
        let checkout = URL(fileURLWithPath: record.derivedDataKey).appendingPathComponent("SourcePackages")
        let strict = record.operation == .resolveStrictly
        let update = record.operation == .updatePackages
        let original = try PackagePin.contents(file)
        let before = try PackagePin.decode(original)
        var arguments =
            record.container.arguments + [
                "-resolvePackageDependencies",
                "-clonedSourcePackagesDirPath", checkout.path,
            ]
        if !record.scheme.isEmpty { arguments += ["-scheme", record.scheme] }
        if strict {
            guard original != nil else { throw AppError("Resolve strictly requires Package.resolved.") }
            arguments.append("-onlyUsePackageVersionsFromResolvedFile")
        }
        let manager = FileManager.default
        if record.operation == .resetPackageCache, manager.fileExists(atPath: checkout.path) {
            try manager.removeItem(at: checkout)
        }

        // With no pins Xcode chooses the newest versions satisfying the project's requirements.
        let backup = file.deletingLastPathComponent().appendingPathComponent(".Package.resolved-\(UUID().uuidString)")
        if update, original != nil { try manager.moveItem(at: file, to: backup) }
        do {
            try Task.checkCancellation()
            let output = try await runner.run("xcodebuild", arguments)
            let text = Self.redactPackageURLs(String(decoding: output, as: UTF8.self))
            log.append(Data(text.utf8))
            try Task.checkCancellation()
            let data = try PackagePin.contents(file)
            if strict, data != original { throw AppError("Strict resolution would change Package.resolved.") }
            if update, original != nil, data == nil {
                throw AppError("Xcode did not produce a new Package.resolved.")
            }
            let after = try PackagePin.decode(data)
            let changes = PackagePin.changes(from: before, to: after)
            let summary =
                ["Resolved \(after.count) package\(after.count == 1 ? "" : "s")."]
                + (changes.isEmpty ? ["No pins changed."] : changes)
            if update, original != nil { try manager.removeItem(at: backup) }
            return summary.joined(separator: "\n")
        } catch {
            if update, original != nil {
                // Rename over a partial result, keeping the backup if restoration itself fails.
                guard rename(backup.path, file.path) == 0 else {
                    throw AppError("Could not restore Package.resolved. Original saved at \(backup.path).")
                }
            } else if update, manager.fileExists(atPath: file.path) {
                // A failed first resolution can leave a partial file. Never recursively remove a directory.
                guard unlink(file.path) == 0 else { throw AppError("Could not remove partial Package.resolved.") }
            } else if strict, let original, (try? PackagePin.contents(file)) != original {
                try original.write(to: file, options: .atomic)
            }
            guard let failure = error as? AppError else { throw error }
            let text = Self.redactPackageURLs(failure.message)
            if let auth = Self.packageAuthenticationError(text, pins: before) { throw auth }
            log.append(Data(text.utf8))
            let lines = text.components(separatedBy: .newlines).filter { !$0.isEmpty && $0 != "fatalError" }
            throw AppError(lines.suffix(6).joined(separator: "\n"))
        }
    }
}
