import Foundation

/// Reads a project's Activity history for `lazyxcode last`, `activities`, and `logs`. It never writes the history,
/// so it is safe to use while lazyxcode or another command runs an activity.
public struct ActivityHistory: Sendable {
    public let store: ProjectStore
    public let client: XcodeClient
    public init(store: ProjectStore, client: XcodeClient = XcodeClient()) {
        self.store = store
        self.client = client
    }

    /// Builds, runs, tests, analyses, archives, and exports, newest first. Package actions and the test discovery
    /// behind the TUI's test picker are left out.
    public func activities() throws -> [BuildRecord] {
        try store.records().filter { ($0.operation ?? .build).isListedActivity }
    }

    /// The newest activity of `kind`, or the one whose ID is or starts with `id`.
    public func find(kind: Operation? = nil, id: String? = nil) throws -> BuildRecord {
        let records = try activities().filter { kind == nil || ($0.operation ?? .build) == kind }
        let project = store.container.name
        guard let id = id?.trimmingCharacters(in: .whitespaces) else {
            guard let record = records.first else {
                throw ActivityNotFound(
                    kind.map { "No \($0.rawValue) activity yet for \(project)." }
                        ?? "No activities yet for \(project). Run lazyxcode build, run, or test first.")
            }
            return record
        }
        if let record = records.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) { return record }
        let matches = records.filter { $0.id.lowercased().hasPrefix(id.lowercased()) }
        if matches.count > 1 {
            throw ActivityUsageError("ID \(id) matches \(matches.count) activities. Give more of it.")
        }
        guard let record = matches.first else {
            throw ActivityNotFound(
                "No \(kind.map { $0.rawValue + " " } ?? "")activity with ID \(id) for \(project). "
                    + "List them with lazyxcode activities.")
        }
        return record
    }

    /// The activity's outcome in the shape `lazyxcode build | run | test` reports, read from its log and its
    /// retained result bundle.
    ///
    /// - Parameter findProduct: For a succeeded build that didn't record its app, such as one the TUI ran, ask Xcode
    ///   for the app's path. This takes a few seconds.
    public func report(_ record: BuildRecord, findProduct: Bool = false) async -> ActivityReport {
        var record = record
        let summary = (try? summary(of: record)) ?? BuildOutput()
        var tests: [TestCase]?
        if record.operation == .test, record.phase == .testFailed || record.phase == .succeeded,
            let path = record.resultBundlePath, FileManager.default.fileExists(atPath: path)
        {
            tests = try? await client.testResults(path)
        }
        // A later activity in the same DerivedData may have replaced the app since.
        if findProduct, record.operation ?? .build == .build, record.phase == .succeeded, record.product == nil,
            let records = try? store.records(),
            !records.contains(where: {
                $0.operation?.packageTitle == nil && $0.derivedDataKey == record.derivedDataKey
                    && $0.startedAt > record.startedAt
            }),
            let product = try? await client.product(record),
            FileManager.default.fileExists(atPath: product.appPath)
        {
            record.product = product
        }
        let analysis = await analysis(of: record, summary: summary)
        // A run whose lazyxcode process died didn't end because someone stopped the app.
        let stopped = summary.appStarted && record.error != ProjectStore.orphanedError
        return ActivityReport(record: record, summary: summary, tests: tests, analysis: analysis, appLaunched: stopped)
    }

    /// Replays the activity's log into the summary the TUI shows.
    public func summary(of record: BuildRecord) throws -> BuildOutput {
        let file = try FileHandle(forReadingFrom: try logURL(record))
        defer { try? file.close() }
        var summary = BuildOutput()
        while let chunk = try file.read(upToCount: 64 * 1024), !chunk.isEmpty { summary.append(chunk) }
        summary.finish(at: record.finishedAt ?? Date())
        return summary
    }

    /// The last `count` lines of a run's app console, and whether the app started.
    public func console(of record: BuildRecord, lines count: Int) throws -> (lines: [Data], started: Bool) {
        let file = try FileHandle(forReadingFrom: try logURL(record))
        defer { try? file.close() }
        var reader = AppConsole()
        var lines: [Data] = []
        func keep(_ new: [Data]) {
            lines += new
            if lines.count > 2 * count + 1024 { lines.removeFirst(lines.count - count) }
        }
        while let chunk = try file.read(upToCount: 64 * 1024), !chunk.isEmpty { keep(reader.feed(chunk)) }
        keep(reader.finish())
        return (Array(lines.suffix(max(0, count))), reader.started)
    }

    /// Whether a run's log already has its last phase line. A run writes it just before it saves the history, so
    /// the history can still show a run that has finished as in progress.
    public func hasEnded(_ record: BuildRecord) throws -> Bool {
        let file = try FileHandle(forReadingFrom: try logURL(record))
        defer { try? file.close() }
        // The last phase line is followed only by its error, a few KB of command output at most, and step markers.
        let end = try file.seekToEnd()
        try file.seek(toOffset: end - min(end, 256 * 1024))
        let text = String(decoding: try file.readToEnd() ?? Data(), as: UTF8.self)
        let last = text.split(whereSeparator: \.isNewline).last {
            $0.range(of: #"^\[lazyxcode [^\]]+\] [a-z_]+(:|$)"#, options: .regularExpression) != nil
        }
        guard let last, let name = last.split(separator: "] ", maxSplits: 1).last?.prefix(while: { $0 != ":" }),
            let phase = Phase(rawValue: String(name))
        else { return false }
        return !phase.active
    }

    /// Streams a run's app console from its log, starting with the last `tail` lines, until the run ends. The run
    /// may belong to any lazyxcode process, such as the TUI or `lazyxcode run`. Returns the run as it ended.
    ///
    /// - Parameters:
    ///   - waiting: Called with each phase the run passes through before its app starts.
    ///   - interval: How often to look for new output.
    ///   - stop: Checked once a second. Returning true stops following a run that is still in progress, which it
    ///     returns as it is.
    public func follow(
        _ record: BuildRecord, tail: Int, interval: Duration = .milliseconds(200),
        waiting: (Phase) -> Void = { _ in }, stop: () -> Bool = { false }, output: (Data) -> Void
    ) async throws -> (record: BuildRecord, started: Bool) {
        let file = try FileHandle(forReadingFrom: try logURL(record))
        defer { try? file.close() }
        var reader = AppConsole()
        var backlog: [Data] = []
        while let chunk = try file.read(upToCount: 64 * 1024), !chunk.isEmpty {
            backlog += reader.feed(chunk)
            if backlog.count > 2 * tail + 1024 { backlog.removeFirst(backlog.count - tail) }
        }
        for line in backlog.suffix(max(0, tail)) { output(line) }
        var current = record
        var announced: Phase?
        let clock = ContinuousClock()
        var checked = clock.now
        while !reader.ended {
            if !reader.started, current.phase.active, announced != current.phase {
                announced = current.phase
                waiting(current.phase)
            }
            try await Task.sleep(for: interval)
            if let chunk = try file.readToEnd() { for line in reader.feed(chunk) { output(line) } }
            guard !reader.ended, clock.now - checked >= .seconds(1) else { continue }
            checked = clock.now
            // The history notices a run whose process exited without writing its last phase to the log.
            guard let latest = try store.records().first(where: { $0.id == record.id }) else { break }
            current = latest
            if !latest.phase.active {
                if let chunk = try file.readToEnd() { for line in reader.feed(chunk) { output(line) } }
                break
            }
            if stop() { break }
        }
        for line in reader.finish() { output(line) }
        if reader.ended, let latest = try? store.records().first(where: { $0.id == record.id }) { current = latest }
        // The run writes its last phase to the log just before it saves the history.
        if current.phase.active, let phase = reader.endPhase {
            current.phase = phase
            current.error = reader.endError
            current.finishedAt = Date()
        }
        return (current, reader.started)
    }

    private func logURL(_ record: BuildRecord) throws -> URL {
        let url = URL(fileURLWithPath: record.logPath)
        guard Store.contains(url, in: store.state.appendingPathComponent("logs")) else {
            throw AppError("Log is outside project state")
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ActivityNotFound("The log of activity \(record.id) is no longer retained.")
        }
        return url
    }
}

/// No activity matches. The command line exits with status 1.
public struct ActivityNotFound: LocalizedError, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// One row of `lazyxcode activities`. A light version of `ActivityReport` that doesn't read logs or result bundles.
public struct ActivityListing: Codable, Sendable {
    public var id: String
    public var operation: Operation
    public var repetition: String?
    /// As in `ActivityReport`: the final phase, or `running` while the activity is in progress.
    public var status: Phase
    /// The current phase while the activity is in progress.
    public var phase: Phase?
    public var scheme: String
    public var configuration: String?
    public var destination: ActivityReport.Target
    public var startedAt: Date
    public var durationSeconds: Double
    public var error: String?
    public var logPath: String
    public var resultBundlePath: String?
    public var appPath: String?

    public init(_ record: BuildRecord) {
        id = record.id
        operation = record.operation ?? .build
        repetition = record.repetitionLabel
        status = record.phase.active ? .running : record.phase
        phase = record.phase.active ? record.phase : nil
        scheme = record.scheme
        configuration = record.configuration
        destination = ActivityReport.Target(record.simulator)
        startedAt = record.startedAt
        durationSeconds = ((record.finishedAt ?? Date()).timeIntervalSince(record.startedAt) * 10).rounded() / 10
        error = ActivityReport.shorten(record.error, explained: true)
        logPath = record.logPath
        resultBundlePath = record.resultBundlePath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        appPath = record.product?.appPath
    }
}

/// Picks a run's app console out of its activity log, which holds the build output first and lazyxcode's phase
/// lines around the console. Feed it the log in chunks of any size.
public struct AppConsole: Sendable {
    public private(set) var started = false
    /// Whether the run's last phase line has been read, so the console is complete.
    public private(set) var ended = false
    /// The run's last phase and error, from its last phase line.
    public private(set) var endPhase: Phase?
    public private(set) var endError: String?
    private var pending = Data()
    /// Blank lines wait for the next line, since the run's last phase line starts with a newline of its own.
    private var blanks = 0
    /// The app has exited, and what follows is lazyxcode's look for a crash report.
    private var appExited = false
    public init() {}

    /// Returns the complete console lines in `data`, each with its newline.
    public mutating func feed(_ data: Data) -> [Data] {
        guard !ended else { return [] }
        pending.append(data)
        var lines: [Data] = []
        var start = pending.startIndex
        while !ended, let newline = pending[start...].firstIndex(of: 10) {
            lines += consume(Data(pending[start..<newline]))
            start = newline + 1
        }
        pending = ended ? Data() : Data(pending[start...])
        return lines
    }

    /// Returns an unfinished last line.
    public mutating func finish() -> [Data] {
        defer { pending = Data() }
        guard !pending.isEmpty, started, !ended else { return [] }
        let line = pending
        let text = Self.text(line)
        if Self.isEnd(text) { return [] }
        return [line + Data("\n".utf8)]
    }

    private mutating func consume(_ raw: Data) -> [Data] {
        var line = raw
        if line.last == 13 { line.removeLast() }
        guard started else {
            // Most of the log before the console is build output, so check the bytes before decoding.
            guard line.starts(with: Data("[lazyxcode".utf8)) else { return [] }
            let text = Self.text(line)
            started =
                text.range(of: #"^\[lazyxcode [^\]]+\] running$"#, options: .regularExpression) != nil
                || text == "[lazyxcode] App console"
            return []
        }
        let text = Self.text(line)
        if Self.isEnd(text) {
            ended = true
            let outcome = text[text.index(after: text.firstIndex(of: "]")!)...].trimmingCharacters(in: .whitespaces)
            let parts = outcome.split(separator: ":", maxSplits: 1)
            endPhase = parts.first.flatMap { Phase(rawValue: String($0)) }
            endError = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : nil
            return []
        }
        if appExited || text == AppConsole.appExitedLine {
            appExited = true
            return []
        }
        if line.isEmpty {
            blanks += 1
            return []
        }
        defer { blanks = 0 }
        return Array(repeating: Data("\n".utf8), count: blanks) + [line + Data("\n".utf8)]
    }

    /// What a run records when its app exits on its own, before it looks for a crash report.
    static let appExitedLine = "[lazyxcode] App exited. Looking for a crash report..."

    private static func text(_ line: Data) -> String {
        String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isEnd(_ text: String) -> Bool {
        text.hasPrefix("[lazyxcode ")
            && text.range(
                of: #"^\[lazyxcode [^\]]+\] (succeeded|cancelled|build_failed|test_failed|run_failed|crashed)(:|$)"#,
                options: .regularExpression) != nil
    }
}

extension ActivityReport.Target {
    init(_ destination: Destination) {
        self.init(id: destination.id, name: destination.name, os: destination.os, platform: destination.platform)
    }
}
