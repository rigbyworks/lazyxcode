import Foundation
import LazyXcodeCore
import Synchronization

/// `lazyxcode last | activities | logs`: read the project's Activity history and follow a running app's output,
/// for scripts and coding agents. Reading is done by LazyXcodeCore's `ActivityHistory`.
enum HistoryCommand {
    enum Name: String, CaseIterable {
        case last, activities, logs
    }

    static func help(_ name: Name) -> String {
        let lines: [String] =
            switch name {
            case .last:
                [
                    "Usage: lazyxcode last [--kind build|run|test|analyze|archive|export] [--id <id>] [--json]",
                    "",
                    "Show the most recent build, run, test, or analysis of the project in this directory: its",
                    "scheme, destination, status, duration, diagnostics, failed tests with their failure",
                    "messages, and analyzer issues.",
                    "",
                    "  --kind <kind>                  Show the most recent activity of this kind: build, run, test,",
                    "                                 analyze, archive, or export",
                    "  --id <id>                      Show this activity. A unique start of the ID is enough.",
                    "  --json                         Print one JSON document, in the format of lazyxcode build",
                    "                                 --json",
                    "",
                    "A run whose app crashed shows the exception, the crashed thread's stack with the app's own",
                    "frames marked ▸, and the crash report's path. JSON has them under crash.",
                    "While an activity is still in progress, its JSON status is running, phase is its current",
                    "phase, such as building, and exitCode is null.",
                    "Exit status: 0 when the activity is found, whatever its result, 1 when none matches,",
                    "2 usage error.",
                ]
            case .activities:
                [
                    "Usage: lazyxcode activities [--limit <n>] [--json]",
                    "",
                    "List the project's recent builds, runs, and tests, newest first, with their IDs.",
                    "",
                    "  --limit <n>   List at most n activities. The default is 20.",
                    "  --json        Print one JSON document",
                    "",
                    "Exit status: 0 success, 1 when there are no activities, 2 usage error.",
                ]
            case .logs:
                [
                    "Usage: lazyxcode logs [--lines <n>] [--follow]",
                    "       lazyxcode logs --follow --unified [--level <level>] [--subsystem <name>]",
                    "                      [--category <name>]",
                    "",
                    "Print the end of the app console output from the project's most recent run, whether",
                    "lazyxcode or lazyxcode run started it.",
                    "",
                    "  --lines <n>         Print the last n lines. The default is 100.",
                    "  --follow, -f        Print the last lines of the running app, then stream its output",
                    "                      until the app exits. Waits while the run is still building. With",
                    "                      no run in progress, waits up to 15 seconds for one to start, as",
                    "                      after lazyxcode run &. A run that starts in those 15 seconds takes",
                    "                      over.",
                    "  --unified           With --follow, stream the running app's os_log and Logger messages",
                    "                      instead, from when the app starts or the command does, until the",
                    "                      app exits. It waits for a run as --follow does. Simulators and the",
                    "                      Mac only.",
                    "  --level <level>     Show this level and above: debug, info, default, error, or fault",
                    "  --subsystem <name>  Show only this subsystem, or all",
                    "  --category <name>   Show only this category, or all",
                    "",
                    "--unified uses the filters saved for the project in lazyxcode's unified log view (f).",
                    "--level, --subsystem, and --category override them for this command only.",
                    "",
                    "Exit status: 0 success, 1 when no run has started the app, no app is running, the",
                    "followed run failed, or the app runs on a physical device with --unified, 2 usage error.",
                ]
            }
        return lines.joined(separator: "\n")
    }

    struct Options: Equatable {
        var kind: LazyXcodeCore.Operation?
        var id: String?
        var limit = 20
        var lines = 100
        var follow = false
        var unified = false
        var level: UnifiedLogLevel?
        /// An empty string, from `all`, clears the saved filter.
        var subsystem: String?
        var category: String?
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
                let trimmed = value.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { throw UsageError("\(flag) needs a value") }
                return trimmed
            }
            func count() throws(UsageError) -> Int {
                let text = try value()
                guard let number = Int(text), number > 0 else {
                    throw UsageError("\(flag) needs a positive number, not \(text)")
                }
                return number
            }
            switch (name, flag) {
            case (.last, "--kind"):
                let text = try value()
                guard let kind = LazyXcodeCore.Operation(rawValue: text.lowercased()), kind.isListedActivity else {
                    throw UsageError("--kind must be build, run, test, analyze, archive, or export, not \(text)")
                }
                options.kind = kind
            case (.last, "--id"): options.id = try value()
            case (.activities, "--limit"): options.limit = try count()
            case (.logs, "--lines"), (.logs, "-n"): options.lines = try count()
            case (.logs, "--follow") where inline == nil, (.logs, "-f"): options.follow = true
            case (.logs, "--unified") where inline == nil: options.unified = true
            case (.logs, "--level"):
                let text = try value()
                guard let level = UnifiedLogLevel(rawValue: text.lowercased()) else {
                    throw UsageError("--level must be debug, info, default, error, or fault, not \(text)")
                }
                options.level = level
            case (.logs, "--subsystem"):
                let text = try value()
                options.subsystem = text.lowercased() == "all" ? "" : text
            case (.logs, "--category"):
                let text = try value()
                options.category = text.lowercased() == "all" ? "" : text
            case (.last, "--json") where inline == nil, (.activities, "--json") where inline == nil:
                options.json = true
            case (_, "--help") where inline == nil, (_, "-h"): options.help = true
            default: throw UsageError("unknown option \(arguments[index - 1])")
            }
        }
        if options.unified && !options.follow { throw UsageError("--unified needs --follow") }
        if !options.unified,
            let flag = options.level.map({ _ in "--level" })
                ?? options.subsystem.map({ _ in "--subsystem" }) ?? options.category.map({ _ in "--category" })
        {
            throw UsageError("\(flag) needs --unified")
        }
        return options
    }

    /// Runs the command and returns the exit status.
    static func run(
        _ name: Name, _ arguments: [String], directory: URL, client: XcodeClient = XcodeClient(),
        stateRoot: URL = Store.stateRoot, cacheRoot: URL = Store.cacheRoot,
        output: ActivityCommand.Output = ActivityCommand.Output(), pollInterval: Duration = .milliseconds(200),
        startTimeout: Duration = .seconds(15), replacementTimeout: Duration = .seconds(3)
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
            output: output, pollInterval: pollInterval, startTimeout: startTimeout,
            replacementTimeout: replacementTimeout)
    }

    /// Runs parsed options, as the command line and the MCP server do, and returns the exit status.
    ///
    /// - Parameters:
    ///   - startTimeout: How long `logs --follow` waits for a run that has just been started, such as by
    ///     `lazyxcode run &`, to appear in the history.
    ///   - replacementTimeout: How long it waits, once the run it follows ends, for one that replaces it.
    static func run(
        _ name: Name, _ options: Options, directory: URL, client: XcodeClient = XcodeClient(),
        stateRoot: URL = Store.stateRoot, cacheRoot: URL = Store.cacheRoot,
        output: ActivityCommand.Output = ActivityCommand.Output(), pollInterval: Duration = .milliseconds(200),
        startTimeout: Duration = .seconds(15), replacementTimeout: Duration = .seconds(3)
    ) async -> Int32 {
        func fail(_ error: any Error, status: Int32) -> Int32 {
            if options.json {
                output.standard(failureJSON(error, status: status))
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
            let history = ActivityHistory(
                store: ProjectStore(container: container, stateRoot: stateRoot, cacheRoot: cacheRoot), client: client)
            switch name {
            case .last:
                let record = try history.find(kind: options.kind, id: options.id)
                let report = await history.report(record, findProduct: options.json)
                output.standard(options.json ? report.json : lastText(report, record: record))
                return 0
            case .activities:
                let records = try history.activities()
                guard !records.isEmpty else {
                    throw ActivityNotFound(
                        "No activities yet for \(container.name). Run lazyxcode build, run, or test first.")
                }
                let listings = records.prefix(options.limit).map(ActivityListing.init)
                output.standard(options.json ? activitiesJSON(project: container.path, listings) : table(listings))
                return 0
            case .logs:
                return options.follow
                    ? try await follow(
                        history, options: options, output: output, pollInterval: pollInterval,
                        startTimeout: startTimeout, replacementTimeout: replacementTimeout)
                    : try logs(history, options: options, output: output)
            }
        } catch let error as ActivityUsageError {
            return fail(error, status: 2)
        } catch is CancellationError {
            // Ctrl-C is how a followed log stops, so it isn't reported as an error.
            if name == .logs { return 130 }
            return fail(AppError("Cancelled"), status: 130)
        } catch {
            return fail(error, status: 1)
        }
    }

    /// `logs --follow`, with or without `--unified`: the run that is in progress, or one that starts within
    /// `startTimeout`.
    ///
    /// A run started just before this command, such as by `lazyxcode run &`, may not be in the history yet, and
    /// starting it may end the run that had the same app. So until `startTimeout` after the command started, a run
    /// that starts takes over from the one being followed, and when the followed run ends, this waits
    /// `replacementTimeout` for one to replace it. It never picks a run that had already finished when the command
    /// started, except, with `--unified`, a Mac app that lazyxcode opened on its own and that is still open.
    private static func follow(
        _ history: ActivityHistory, options: Options, output: ActivityCommand.Output, pollInterval: Duration,
        startTimeout: Duration, replacementTimeout: Duration
    ) async throws -> Int32 {
        let project = history.store.container.name
        let clock = ContinuousClock()
        let deadline = clock.now + startTimeout
        // Any run that isn't in the history yet started after this command did.
        let earlier = Set(try history.activities().filter { $0.operation == .run }.map(\.id))
        var followed: Set<String> = []
        var last: (record: BuildRecord, started: Bool)?
        var waitUntil = deadline
        var waiting = false
        // Runs the history still shows in progress just after they finished.
        var ended: Set<String> = []
        var current: BuildRecord?
        func newRuns() throws -> [BuildRecord] {
            try history.activities().filter {
                $0.operation == .run && !earlier.contains($0.id) && !followed.contains($0.id)
                    && $0.startedAt >= current?.startedAt ?? .distantPast
            }
        }
        /// The newest run started after this command. Runs older than it are passed over, so following only moves
        /// forward.
        func newRun() throws -> BuildRecord? {
            let runs = try newRuns()
            followed.formUnion(runs.dropFirst().map(\.id))
            return runs.first
        }
        func next() throws -> BuildRecord? {
            if let new = try newRun() { return new }
            // Once one run has been followed, only a run started after this command replaces it.
            guard last == nil else { return nil }
            let runs = try history.activities().filter { $0.operation == .run }
            for run in runs where run.phase.active {
                if ended.contains(run.id) { continue }
                if (try? history.hasEnded(run)) != true { return run }
                ended.insert(run.id)
            }
            guard options.unified, let mac = runs.first(where: \.simulator.isMac), openedMacApp(mac, runs) else {
                return nil
            }
            return mac
        }
        lazy var filter = {
            var filter = UnifiedLogFilter.load(from: history.store)
            if let level = options.level { filter.level = level }
            if let subsystem = options.subsystem { filter.subsystem = subsystem.isEmpty ? nil : subsystem }
            if let category = options.category { filter.category = category.isEmpty ? nil : category }
            return filter
        }()
        while true {
            guard let run = try next() else {
                if clock.now >= waitUntil {
                    if let last { return finish(last, unified: options.unified, output: output) }
                    throw ActivityNotFound(
                        "No app is running for \(project). Start one with lazyxcode run or in lazyxcode.")
                }
                if !waiting, last == nil {
                    waiting = true
                    output.error("Waiting for a run to start...")
                }
                try await Task.sleep(for: pollInterval)
                continue
            }
            if last != nil { output.error("A new run started (\(run.id.prefix(8))). Following it.") }
            followed.insert(run.id)
            current = run
            let stop = { clock.now < deadline && (try? newRuns().isEmpty) == false }
            let result =
                options.unified
                ? try await followUnified(
                    run, history: history, filter: filter, output: output, interval: pollInterval, stop: stop)
                : try await history.follow(
                    run, tail: options.lines, interval: pollInterval,
                    waiting: { phase in output.error("Waiting for the app to start (\(phase.rawValue))...") },
                    stop: stop, output: { output.console($0, false) })
            last = result
            // Stopped for a newer run, or ended, maybe to make way for one that is in the history moments later.
            guard !result.record.phase.active else {
                // A run that left the history while in progress isn't waited for.
                if (try? newRuns().isEmpty) != false { waitUntil = clock.now }
                continue
            }
            guard result.record.error != ProjectStore.orphanedError, clock.now < deadline else {
                return finish(result, unified: options.unified, output: output)
            }
            waitUntil = min(deadline, clock.now + replacementTimeout)
        }
    }

    /// - Parameter unified: The unified log was followed, until the app exited rather than until its run ended.
    private static func finish(
        _ result: (record: BuildRecord, started: Bool), unified: Bool, output: ActivityCommand.Output
    ) -> Int32 {
        let record = result.record
        switch (record.phase, result.started) {
        case (.cancelled, _) where record.error == ProjectStore.orphanedError:
            output.error(
                "The lazyxcode process running the app exited before the run finished. The app may still be running, "
                    + (unified
                        ? "but lazyxcode can no longer tell when it exits."
                        : "but its output is no longer recorded."))
            return 1
        case (.cancelled, true) where record.error == MacAppLeftOpen.message && !unified:
            output.error("Stopped recording the app's output. The app is still open.")
            return 0
        case (.succeeded, true), (.cancelled, true):
            output.error("App exited.")
            return 0
        case (.crashed, true):
            output.error(
                "The app crashed: \(firstLine(record.error) ?? "unknown reason"). "
                    + "See lazyxcode last --id \(record.id.prefix(8)).")
            return 1
        case (_, true):
            output.error("The app's run failed: \(firstLine(record.error) ?? record.phase.rawValue)")
            return 1
        default:
            output.error(
                "The run ended before the app started: \(record.phase.rawValue)"
                    + (firstLine(record.error).map { " (\($0))" } ?? "")
                    + ". See lazyxcode last --id \(record.id).")
            return 1
        }
    }

    private static func logs(_ history: ActivityHistory, options: Options, output: ActivityCommand.Output) throws
        -> Int32
    {
        let runs = try history.activities().filter { $0.operation == .run }
        let project = history.store.container.name
        guard !runs.isEmpty else {
            throw ActivityNotFound("No app has run for \(project) yet. Start one with lazyxcode run or in lazyxcode.")
        }
        for (index, run) in runs.enumerated() {
            guard let console = try? history.console(of: run, lines: options.lines), console.started else { continue }
            if index > 0 {
                output.error(
                    "The latest run (\(runs[0].id)) didn't start the app. "
                        + "Showing the output of an earlier run (\(run.id)).")
            }
            for line in console.lines { output.console(line, false) }
            return 0
        }
        throw ActivityNotFound(
            "No app console output yet for \(project). The latest run (\(runs[0].id)) is "
                + "\(runs[0].phase.rawValue).")
    }

    /// Whether `run` is of a Mac app that lazyxcode opened on its own and that is still open, which can outlive its
    /// run when the run was stopped.
    private static func openedMacApp(_ run: BuildRecord, _ runs: [BuildRecord]) -> Bool {
        UnifiedLogWatch.openedOnItsOwn(run) && UnifiedLogWatch.appAlive(run, runs: runs)
    }

    /// `logs --follow --unified` for one run: once the run has installed its app, streams the app's unified log
    /// until the app exits or `stop` returns true. Returns the run as it was then, and whether the app started.
    ///
    /// - Parameter stop: Checked once a second, as in `ActivityHistory.follow`.
    private static func followUnified(
        _ run: BuildRecord, history: ActivityHistory, filter: UnifiedLogFilter, output: ActivityCommand.Output,
        interval: Duration, stop: () -> Bool
    ) async throws -> (record: BuildRecord, started: Bool) {
        guard run.simulator.physical != true else { throw AppError(XcodeClient.deviceUnifiedLogMessage) }
        func runs() throws -> [BuildRecord] { try history.activities().filter { $0.operation == .run } }
        var run = run
        var current = try runs()
        let clock = ContinuousClock()
        var checked = clock.now
        var announced: Phase?
        while run.phase.active && !UnifiedLogWatch.installed(run) {
            if announced != run.phase {
                announced = run.phase
                output.error("Waiting for the app to start (\(run.phase.rawValue))...")
            }
            try await Task.sleep(for: interval)
            current = try runs()
            guard let latest = current.first(where: { $0.id == run.id }) else { break }
            run = latest
            if clock.now - checked >= .seconds(1) {
                checked = clock.now
                if stop() { return (run, false) }
            }
        }
        // A Mac app that lazyxcode opens passes through installing and running faster than this looks.
        guard let product = run.product, UnifiedLogWatch.installed(run) || openedMacApp(run, current) else {
            return (run, false)
        }
        output.error(
            "Unified log of \(XcodeClient.processName(product)) on \(run.simulator.label) · \(filter.summary) "
                + "(Ctrl-C to stop)")
        let failure = Mutex<String?>(nil)
        let stream = Task { [client = history.client, destination = run.simulator] in
            do {
                try await client.streamUnifiedLog(product, on: destination) { entries in
                    for entry in entries where filter.matches(entry) {
                        output.console(Data((entry.line + "\n").utf8), false)
                    }
                }
                failure.withLock { $0 = "log stream exited" }
            } catch is CancellationError {
            } catch { failure.withLock { $0 = error.localizedDescription } }
        }
        defer { stream.cancel() }
        checked = clock.now
        while true {
            do { try await Task.sleep(for: interval) } catch {
                stream.cancel()
                await stream.value
                throw error
            }
            if let message = failure.withLock({ $0 }) { throw AppError("The unified log stopped: \(message)") }
            guard clock.now - checked >= .seconds(1) else { continue }
            checked = clock.now
            current = try runs()
            run = current.first(where: { $0.id == run.id }) ?? run
            if UnifiedLogWatch.appAlive(run, runs: current) {
                guard stop() else { continue }
            } else {
                // Messages logged just before the app exited can arrive after it.
                try? await Task.sleep(for: .seconds(1))
            }
            stream.cancel()
            await stream.value
            return (run, true)
        }
    }

    /// `lazyxcode last`: which activity this is, then the result as `lazyxcode build | run | test` prints it,
    /// without the build phase rows.
    static func lastText(_ report: ActivityReport, record: BuildRecord) -> String {
        var report = report
        report.steps = []
        let header = [
            report.operation.rawValue.capitalized, record.scheme, record.simulator.label, record.configuration,
            "started " + timestamp(report.startedAt), "ID " + report.id,
        ].compactMap { $0 }.joined(separator: " · ")
        return header + "\n\n" + report.conciseText()
    }

    static func table(_ listings: [ActivityListing]) -> String {
        let rows =
            [["ID", "KIND", "STATUS", "SCHEME", "CONFIGURATION", "DESTINATION", "STARTED", "DURATION"]]
            + listings.map {
                [
                    String($0.id.prefix(8)), $0.repetition ?? $0.operation.rawValue, ($0.phase ?? $0.status).rawValue,
                    $0.scheme, $0.configuration ?? "-",
                    $0.destination.os.isEmpty ? $0.destination.name : "\($0.destination.name) (\($0.destination.os))",
                    timestamp($0.startedAt), BuildOutput.duration($0.durationSeconds),
                ]
            }
        let widths = rows[0].indices.map { column in rows.map { $0[column].count }.max() ?? 0 }
        let lines = rows.map { row in
            row.enumerated().map { column, cell in
                column == row.count - 1 ? cell : cell.padding(toLength: widths[column], withPad: " ", startingAt: 0)
            }.joined(separator: "  ")
        }
        return (lines + ["", "Show one with lazyxcode last --id <id>."]).joined(separator: "\n")
    }

    static func activitiesJSON(project: String, _ listings: [ActivityListing]) -> String {
        struct Document: Encodable {
            var project: String
            var activities: [ActivityListing]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let document = Document(project: project, activities: listings)
        return String(decoding: (try? encoder.encode(document)) ?? Data("{}".utf8), as: UTF8.self)
    }

    /// Local time, such as `2026-12-18 10:42:03`.
    static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    private static func firstLine(_ text: String?) -> String? {
        text?.split(whereSeparator: \.isNewline).first.map(String.init)
    }

    /// The `--json` document for a failure, like `lazyxcode build --json` prints. `not_found` means no activity
    /// matched.
    static func failureJSON(_ error: any Error, status: Int32) -> String {
        struct Failure: Encodable {
            var status: String
            var exitCode: Int32
            var error: String
        }
        let failure = Failure(
            status: error is ActivityNotFound ? "not_found" : status == 2 ? "usage_error" : "error", exitCode: status,
            error: error.localizedDescription)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(failure)) ?? Data("{}".utf8), as: UTF8.self)
    }
}
