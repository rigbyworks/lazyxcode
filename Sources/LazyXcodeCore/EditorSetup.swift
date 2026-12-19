import Foundation

/// Writes the `buildServer.json` that makes SourceKit-LSP start `lazyxcode bsp` for a project. lazyxcode writes it
/// only when asked, with `lazyxcode lsp setup` or the `:` menu.
public enum EditorSetup {
    public static let fileName = "buildServer.json"

    public struct Configuration: Codable, Equatable, Sendable {
        public var name: String
        public var version: String
        public var bspVersion: String
        public var languages: [String]
        public var argv: [String]
    }

    public struct Result: Sendable {
        public var url: URL
        /// Whether a `buildServer.json` was there already.
        public var replaced: Bool
    }

    /// A `buildServer.json` that another build server wrote, such as xcode-build-server's.
    public struct OtherServerError: LocalizedError, Sendable {
        public var url: URL
        public var name: String
        public var errorDescription: String? {
            "\(url.path) starts \(name.isEmpty ? "another build server" : name). Replace it with lazyxcode lsp setup --force."
        }
    }

    public static func configuration(executable: String, version: String) -> Configuration {
        Configuration(
            name: "lazyxcode", version: version, bspVersion: "2.2.0",
            languages: ["swift", "objective-c", "objective-cpp", "c", "cpp"], argv: [executable, "bsp"])
    }

    /// Writes `buildServer.json` in `directory`. One that starts another build server is kept unless `force`.
    public static func write(
        in directory: URL, executable: String, version: String, force: Bool = false
    ) throws -> Result {
        let url = directory.appendingPathComponent(fileName)
        let existing = try? Data(contentsOf: url)
        if let existing, !force {
            let name = (try? JSONValue.decode(existing))?["name"].string ?? ""
            if name != "lazyxcode" { throw OtherServerError(url: url, name: name) }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try (encoder.encode(configuration(executable: executable, version: version)) + Data("\n".utf8))
            .write(to: url, options: .atomic)
        return Result(url: url, replaced: existing != nil)
    }

    /// What setup reports: where it wrote, what to do next, and what the editor gets now.
    public static func summary(_ result: Result, settings: EditorBuildSettings) -> String {
        var lines = [
            (result.replaced ? "Updated " : "Wrote ") + result.url.path + ".",
            "Restart your editor's Swift language server, or reopen the project, to start lazyxcode bsp.",
            "Add buildServer.json to .gitignore. It holds this Mac's path to lazyxcode.",
            "",
        ]
        if let problem = settings.problem {
            lines.append(problem)
        } else {
            lines.append(
                "The editor gets the compiler arguments of \(settings.scheme ?? "the scheme") on "
                    + "\(settings.destination ?? "its destination") for \(targets(settings.database.targets.count)).")
        }
        lines.append("It follows the scheme and destination selected in lazyxcode, and updates after each build.")
        return lines.joined(separator: "\n")
    }

    /// "1 target" or "3 targets".
    public static func targets(_ count: Int) -> String { "\(count) target" + (count == 1 ? "" : "s") }
}
