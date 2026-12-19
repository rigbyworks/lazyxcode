import Foundation
import LazyXcodeCore

/// `lazyxcode schemes | destinations`: the choices `--scheme` and `--destination` accept, asked of Xcode the way the
/// TUI asks when it opens the project. LazyXcodeCore's `ActivityResolver` does the work.
enum DiscoveryCommand {
    enum Name: String, CaseIterable {
        case schemes, destinations
    }

    static func help(_ name: Name) -> String {
        let lines: [String] =
            switch name {
            case .schemes:
                [
                    "Usage: lazyxcode schemes [--json]",
                    "",
                    "List the shared schemes of the project in this directory. The saved one is marked.",
                    "",
                    "  --json   Print one JSON document",
                    "",
                    "Exit status: 0 success, 1 when Xcode can't list them, 2 usage error.",
                ]
            case .destinations:
                [
                    "Usage: lazyxcode destinations [--scheme <name>] [--json]",
                    "",
                    "List the simulators, devices, and Macs that Xcode can build the scheme for now, with the",
                    "UDIDs and names that --destination accepts. The saved one is marked.",
                    "",
                    "  --scheme <name>   List them for this scheme instead of the saved one",
                    "  --json            Print one JSON document",
                    "",
                    "Exit status: 0 success, 1 when Xcode can't list them, 2 usage error.",
                ]
            }
        return lines.joined(separator: "\n")
    }

    struct Options: Equatable {
        var scheme: String?
        var json = false
        var help = false
    }

    typealias UsageError = ActivityCommand.UsageError

    static func parse(_ name: Name, _ arguments: [String]) throws(UsageError) -> Options {
        var options = Options()
        var index = arguments.startIndex
        while index < arguments.endIndex {
            var flag = arguments[index]
            var inline: String?
            index += 1
            if flag.hasPrefix("--"), let equals = flag.firstIndex(of: "=") {
                inline = String(flag[flag.index(after: equals)...])
                flag = String(flag[..<equals])
            }
            switch (name, flag) {
            case (.destinations, "--scheme"):
                let value: String
                if let inline {
                    value = inline
                } else if index < arguments.endIndex, !arguments[index].hasPrefix("--") {
                    value = arguments[index]
                    index += 1
                } else {
                    throw UsageError("--scheme needs a value")
                }
                guard !value.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw UsageError("--scheme needs a value")
                }
                options.scheme = value
            case (_, "--json") where inline == nil: options.json = true
            case (_, "--help") where inline == nil, (_, "-h"): options.help = true
            default: throw UsageError("unknown option \(arguments[index - 1])")
            }
        }
        return options
    }

    /// Runs the command and returns the exit status.
    static func run(
        _ name: Name, _ arguments: [String], directory: URL, client: XcodeClient = XcodeClient(),
        stateRoot: URL = Store.stateRoot, cacheRoot: URL = Store.cacheRoot,
        output: ActivityCommand.Output = ActivityCommand.Output()
    ) async -> Int32 {
        let options: Options
        do { options = try parse(name, arguments) } catch {
            output.error("lazyxcode \(name.rawValue): \(error.message)\n\n\(help(name))")
            return 2
        }
        if options.help {
            output.standard(help(name))
            return 0
        }
        return await run(
            name, options, directory: directory, client: client, stateRoot: stateRoot, cacheRoot: cacheRoot,
            output: output)
    }

    /// Runs parsed options, as the command line and the MCP server do, and returns the exit status.
    static func run(
        _ name: Name, _ options: Options, directory: URL, client: XcodeClient = XcodeClient(),
        stateRoot: URL = Store.stateRoot, cacheRoot: URL = Store.cacheRoot,
        output: ActivityCommand.Output = ActivityCommand.Output()
    ) async -> Int32 {
        func fail(_ error: any Error, status: Int32) -> Int32 {
            if options.json {
                output.standard(ActivityCommand.failureJSON(error, status: status))
            } else {
                output.error("lazyxcode \(name.rawValue): \(error.localizedDescription)")
            }
            return status
        }
        do {
            let resolver = ActivityResolver(
                client: client, preferences: try Preferences.load(root: stateRoot), stateRoot: stateRoot,
                cacheRoot: cacheRoot)
            let container = try resolver.container(in: directory)
            try await client.checkEnvironment()
            switch name {
            case .schemes:
                let schemes = try await resolver.schemes(in: container)
                let saved = resolver.savedScheme(for: container)
                let document = SchemeList(project: container.path, saved: saved, schemes: schemes)
                output.standard(options.json ? encode(document) : text(schemes: schemes, saved: saved, container))
            case .destinations:
                let scheme = try await resolver.scheme(options.scheme, in: container)
                let destinations = try await resolver.destinations(for: scheme, in: container)
                let saved = resolver.savedDestination(for: container, scheme: scheme)
                let document = DestinationList(
                    project: container.path, scheme: scheme, saved: saved, destinations: destinations)
                output.standard(options.json ? encode(document) : text(destinations: destinations, saved: saved))
            }
            return 0
        } catch let error as ActivityUsageError {
            return fail(error, status: 2)
        } catch is CancellationError {
            return fail(AppError("Cancelled"), status: 130)
        } catch {
            return fail(error, status: 1)
        }
    }

    struct SchemeList: Encodable {
        var project: String
        /// The scheme `lazyxcode build` uses without `--scheme`.
        var saved: String?
        var schemes: [String]
    }

    struct DestinationList: Encodable {
        var project: String
        var scheme: String
        /// The UDID `lazyxcode build` uses for the scheme without `--destination`.
        var saved: String?
        var destinations: [Destination]
    }

    private static func encode(_ document: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(document)) ?? Data("{}".utf8), as: UTF8.self)
    }

    private static func text(schemes: [String], saved: String?, _ container: Container) -> String {
        guard !schemes.isEmpty else { return "\(container.name) has no shared schemes. Share a scheme in Xcode." }
        return schemes.map { $0 == saved ? "* " + $0 : "  " + $0 }.joined(separator: "\n")
    }

    private static func text(destinations: [Destination], saved: String?) -> String {
        guard !destinations.isEmpty else {
            return "Xcode lists no destinations. Install a simulator runtime or connect a device."
        }
        return zip(destinations, Destination.rows(destinations)).map { destination, row in
            (destination.id.caseInsensitiveCompare(saved ?? "") == .orderedSame ? "* " : "  ") + row
        }.joined(separator: "\n")
    }
}
