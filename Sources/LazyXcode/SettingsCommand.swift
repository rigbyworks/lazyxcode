import Foundation
import LazyXcodeCore

/// `lazyxcode settings`: the resolved build settings of the saved scheme, destination, and configuration, the same
/// values the TUI's Build settings view shows, filtered down to the ones asked for.
enum SettingsCommand {
    static let help = [
        "Usage: lazyxcode settings [--target <name>] [--filter <text>] [--json]",
        "                          [--scheme <name>] [--destination <udid|name>] [--configuration <name>]",
        "",
        "Print the resolved build settings of each target the saved scheme builds for the saved destination",
        "and configuration, as NAME = value lines grouped by target.",
        "",
        "  --target <name>          Only this target's settings",
        "  --filter <text>          Only settings whose name or value contains the text, ignoring case",
        "  --scheme <name>          Use this scheme instead of the saved one",
        "  --destination <udid|name>",
        "                           Use this destination instead of the saved one",
        "  --configuration <name>   Use this build configuration instead of the saved one",
        "  --json                   Print one JSON document",
        "",
        "Exit status: 0 success, 1 when Xcode can't resolve them, 2 usage error.",
    ].joined(separator: "\n")

    struct Options: Equatable {
        var scheme: String?
        var destination: String?
        var configuration: String?
        var target: String?
        var filter = ""
        var json = false
        var help = false
    }

    typealias UsageError = ActivityCommand.UsageError

    static func parse(_ arguments: [String]) throws(UsageError) -> Options {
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
            func value() throws(UsageError) -> String {
                let value: String
                if let inline {
                    value = inline
                } else {
                    guard index < arguments.endIndex, !arguments[index].hasPrefix("--") else {
                        throw UsageError("\(flag) needs a value")
                    }
                    value = arguments[index]
                    index += 1
                }
                guard !value.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw UsageError("\(flag) needs a value")
                }
                return value
            }
            switch flag {
            case "--scheme": options.scheme = try value()
            case "--destination": options.destination = try value()
            case "--configuration": options.configuration = try value()
            case "--target": options.target = try value()
            case "--filter": options.filter = try value()
            case "--json" where inline == nil: options.json = true
            case "--help" where inline == nil, "-h": options.help = true
            default: throw UsageError("unknown option \(arguments[index - 1])")
            }
        }
        return options
    }

    struct Document: Encodable {
        var project: String
        var scheme: String
        /// The configuration Xcode resolved the settings for.
        var configuration: String?
        var destination: Destination
        var filter: String?
        var targets: [TargetBuildSettings]
    }

    /// Runs the command and returns the exit status.
    static func run(
        _ arguments: [String], directory: URL, client: XcodeClient = XcodeClient(),
        stateRoot: URL = Store.stateRoot, cacheRoot: URL = Store.cacheRoot,
        output: ActivityCommand.Output = ActivityCommand.Output()
    ) async -> Int32 {
        let options: Options
        do { options = try parse(arguments) } catch {
            output.error("lazyxcode settings: \(error.message)\n\n\(help)")
            return 2
        }
        if options.help {
            output.standard(help)
            return 0
        }
        func fail(_ error: any Error, status: Int32) -> Int32 {
            if options.json {
                output.standard(ActivityCommand.failureJSON(error, status: status))
            } else {
                output.error("lazyxcode settings: \(error.localizedDescription)")
            }
            return status
        }
        do {
            let resolver = ActivityResolver(
                client: client, preferences: try Preferences.load(root: stateRoot), stateRoot: stateRoot,
                cacheRoot: cacheRoot)
            let container = try resolver.container(in: directory)
            try await client.checkEnvironment()
            // The scheme, destination, and configuration a build would use, chosen and checked the same way.
            let plan = try await resolver.plan(
                ActivityRequest(
                    operation: .build, scheme: options.scheme, destination: options.destination,
                    configuration: options.configuration),
                container: container)
            let store = ProjectStore(container: container, stateRoot: stateRoot, cacheRoot: cacheRoot)
            var targets = try await client.buildSettings(
                container, scheme: plan.scheme, configuration: plan.configuration, destination: plan.destination.id,
                derivedData: store.derivedData(slot: 0).path)
            let configuration = targets.lazy.compactMap(\.configuration).first ?? plan.configuration
            if let target = options.target {
                let all = targets
                targets = all.filter { $0.target == target }
                guard !targets.isEmpty else {
                    throw ActivityUsageError(
                        "\(plan.scheme) builds no target named “\(target)”. Targets: "
                            + all.map(\.target).joined(separator: ", "))
                }
            }
            targets = targets.map { $0.filtered(options.filter) }
            if options.json {
                output.standard(
                    encode(
                        Document(
                            project: container.path, scheme: plan.scheme, configuration: configuration,
                            destination: plan.destination, filter: options.filter.isEmpty ? nil : options.filter,
                            targets: targets)))
            } else {
                output.standard(text(targets, filter: options.filter))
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

    private static func encode(_ document: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(document)) ?? Data("{}".utf8), as: UTF8.self)
    }

    /// Each target's name, then its settings as indented `NAME = value` lines.
    static func text(_ targets: [TargetBuildSettings], filter: String) -> String {
        guard targets.contains(where: { !$0.settings.isEmpty }) else {
            return filter.isEmpty ? "Xcode reported no build settings." : "No build settings match “\(filter)”."
        }
        return targets.filter { !$0.settings.isEmpty }.map { target in
            ([target.target]
                + target.settings.keys.sorted().map { "  " + TargetBuildSettings.line($0, target.settings[$0]!) })
                .joined(separator: "\n")
        }.joined(separator: "\n\n")
    }
}
