import Foundation
import LazyXcodeCore
import SwiftTUI

/// Streams the unified log of one run's app. The model starts it while the app runs and the view is open, or for
/// every run when the project streams every run, and stops it when the app exits.
@MainActor
final class UnifiedLogSession {
    let recordID: String
    let product: Product
    let process: String
    let createdAt = Date()
    let buffer = UnifiedLogBuffer()
    private var task: Task<Void, Never>?
    private var token = UUID()
    /// Why the stream ended on its own. It isn't restarted until the view is opened again.
    var failure: String?
    /// When to stop the stream of an app that has exited, so the messages it logged last still arrive.
    var stopAt: Date?
    var live: Bool { task != nil }

    init(recordID: String, product: Product) {
        self.recordID = recordID
        self.product = product
        process = XcodeClient.processName(product)
    }

    func start(client: XcodeClient, destination: Destination) {
        guard task == nil, failure == nil else { return }
        stopAt = nil
        let token = UUID()
        self.token = token
        let buffer = buffer
        let product = product
        task = Task { [weak self] in
            var failure: String?
            do {
                try await client.streamUnifiedLog(product, on: destination, started: buffer.markStreaming) {
                    buffer.append($0)
                }
                failure = "log stream exited"
            } catch is CancellationError {
            } catch { failure = error.localizedDescription }
            guard let self, self.token == token else { return }
            self.task = nil
            if !Task.isCancelled { self.failure = failure }
        }
    }

    func stop() {
        task?.cancel()
        stopAt = nil
    }

    /// Returns once `log` has started streaming, the stream has ended, or `timeout` has passed.
    func waitUntilStreaming(timeout: Duration) async {
        let deadline = ContinuousClock.now + timeout
        while live && !buffer.streaming && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Stops the stream and waits until its `log` process has exited.
    func finish() async {
        let running = task
        running?.cancel()
        await running?.value
    }
}

extension WorkspaceModel {
    var showingUnifiedLog: Bool { unifiedLogShown && detailText == nil && !cloudMode }
    /// Whether the selected run's unified log is streaming, such as for a Mac app that outlives its run.
    var unifiedLogStreaming: Bool { selectedRecord.flatMap { unifiedSessions[$0.id] }?.live == true }

    func toggleUnifiedLog() {
        guard !cloudMode else {
            status = "The unified log shows local runs. Press m for Local."
            return
        }
        unifiedLogShown = !showingUnifiedLog
        outputHighlight = nil
        pausedOutput = nil
        detailText = nil
        detailActions = []
        outputOffset = 0
        follow = true
        pageEnd = nil
        newerPages = []
        outputVersion = -1
        pane = 2
        if unifiedLogShown {
            // Opening the view again retries a stream that failed.
            for session in unifiedSessions.values { session.failure = nil }
            status = "Unified log · " + unifiedFilter.summary
        } else {
            status = "Showing output"
        }
        unifiedTextKey = ""
        tick()
    }

    /// Starts and stops `log stream` processes. Without "stream every run", only the selected run streams, and only
    /// while the unified log view is open, so a closed view costs nothing. A stream stops a second after its app
    /// exits.
    func updateUnifiedLogs(now: Date) {
        guard !shuttingDown else { return }
        let runs = records.filter { $0.operation == .run }
        let candidates: [BuildRecord]
        if unifiedFilter.streamEveryRun {
            candidates = runs
        } else if showingUnifiedLog, let record = selectedRecord, record.operation == .run {
            candidates = [record]
        } else {
            candidates = []
        }
        var wanted: Set<String> = []
        for run in candidates where run.simulator.physical != true {
            guard let product = run.product,
                UnifiedLogWatch.installed(run) || !run.phase.active && macAppRunning(run, runs: runs, now: now)
            else { continue }
            wanted.insert(run.id)
            let session =
                unifiedSessions[run.id]
                ?? UnifiedLogSession(recordID: run.id, product: product)
            unifiedSessions[run.id] = session
            session.stopAt = nil
            session.start(client: client, destination: run.simulator)
        }
        let candidateIDs = Set(candidates.map(\.id))
        for (id, session) in unifiedSessions where session.live && !wanted.contains(id) {
            if !candidateIDs.contains(id) {
                session.stop()
            } else if let stopAt = session.stopAt {
                if now >= stopAt { session.stop() }
            } else {
                session.stopAt = now.addingTimeInterval(1)
            }
        }
        // Keep the entries of a few finished streams to read after their apps exit.
        let finished = unifiedSessions.values.filter { !$0.live && $0.recordID != selectedRecord?.id }
        for session in finished.sorted(by: { $0.createdAt > $1.createdAt }).dropFirst(4) {
            unifiedSessions[session.recordID] = nil
        }
        refreshUnifiedText(streaming: selectedRecord.map { wanted.contains($0.id) } ?? false)
    }

    /// Starts the run's stream, when it should have one, before the run launches its app, and waits up to three
    /// seconds for `log` to start, since `log stream` doesn't show messages from before it started.
    func prepareUnifiedLog(for run: BuildRecord) async {
        guard !shuttingDown, run.operation == .run else { return }
        updateUnifiedLogs(now: Date())
        await unifiedSessions[run.id]?.waitUntilStreaming(timeout: .seconds(3))
    }

    /// Stops every stream without waiting, such as when another project opens.
    func stopUnifiedLogs() {
        for session in unifiedSessions.values { session.stop() }
        unifiedSessions = [:]
        macAppChecks = [:]
        unifiedTextKey = ""
    }

    /// Stops every stream and waits for their `log` processes to exit, when lazyxcode quits.
    func finishUnifiedLogs() async {
        let sessions = Array(unifiedSessions.values)
        unifiedSessions = [:]
        for session in sessions { await session.finish() }
    }

    /// Whether the Mac app that a finished run opened on its own still runs, checked at most once a second. An app
    /// that has exited can't come back under the same run, so once it is gone it is never checked again.
    private func macAppRunning(_ run: BuildRecord, runs: [BuildRecord], now: Date) -> Bool {
        guard run.simulator.isMac, run.phase == .succeeded else { return false }
        if let check = macAppChecks[run.id], !check.running || now.timeIntervalSince(check.at) < 1 {
            return check.running
        }
        let running = UnifiedLogWatch.appAlive(run, runs: runs)
        macAppChecks[run.id] = (now, running)
        return running
    }

    private func refreshUnifiedText(streaming: Bool) {
        guard showingUnifiedLog else { return }
        let record = selectedRecord
        let session = record.flatMap { unifiedSessions[$0.id] }
        let key = [
            record?.id ?? "", record?.phase.rawValue ?? "", String(streaming), String(session?.live ?? false),
            session.map { "\(ObjectIdentifier($0).hashValue) \($0.buffer.version)" } ?? "", session?.failure ?? "",
            "\(unifiedFilter)",
        ].joined(separator: "\0")
        guard key != unifiedTextKey else { return }
        unifiedTextKey = key
        unifiedText = Self.unifiedLogText(
            record: record, session: session, filter: unifiedFilter, streaming: streaming)
    }

    static func unifiedLogText(
        record: BuildRecord?, session: UnifiedLogSession?, filter: UnifiedLogFilter, streaming: Bool
    ) -> String {
        guard let record, record.operation == .run else {
            return """
                UNIFIED LOG

                Select a run in Activity to see its app's os_log and Logger messages, or press r to run the app.

                [u] Back to output
                """
        }
        guard record.simulator.physical != true else {
            return "UNIFIED LOG · \(record.simulator.label)\n\n" + XcodeClient.deviceUnifiedLogMessage
        }
        let process = session?.process ?? record.product.map(XcodeClient.processName) ?? record.scheme
        var lines = ["UNIFIED LOG · \(process) · \(filter.summary)", ""]
        let entries = session?.buffer.entries ?? []
        let shown = entries.filter(filter.matches)
        lines += shown.suffix(2000).map(\.line)
        if !entries.isEmpty && shown.isEmpty {
            lines.append("\(entries.count) messages hidden by filters. [f] Filters")
        }
        if let failure = session?.failure {
            lines.append("The unified log stopped: \(failure)")
        } else if streaming || session?.live == true {
            if entries.isEmpty { lines.append("Waiting for log messages...") }
        } else if record.phase.active {
            lines.append("The unified log starts when the app launches (\(record.phase.rawValue)).")
        } else if session != nil {
            lines.append(entries.isEmpty ? "App exited without logging." : "App exited.")
        } else {
            lines.append(
                "The app isn't running. The unified log streams while it runs, from when you open this view. "
                    + "Press r to run it, or f to stream every run.")
        }
        return lines.joined(separator: "\n")
    }

    func openUnifiedLogFilters() {
        let filter = unifiedFilter
        showMenu(
            "Unified log filters",
            [
                MenuItem("Minimum level: \(filter.level.rawValue)", id: "level") { self.openUnifiedLevels() },
                MenuItem("Subsystem: \(filter.subsystem ?? "all")", id: "subsystem") {
                    self.openUnifiedValues(subsystems: true)
                },
                MenuItem("Category: \(filter.category ?? "all")", id: "category") {
                    self.openUnifiedValues(subsystems: false)
                },
                MenuItem("Stream every run of this project: \(filter.streamEveryRun ? "on" : "off")", id: "every") {
                    self.closeMenu()
                    var filter = self.unifiedFilter
                    filter.streamEveryRun.toggle()
                    self.setUnifiedFilter(filter)
                },
            ])
        menu?.searchable = false
    }

    private func openUnifiedLevels() {
        showMenu(
            "Minimum level",
            UnifiedLogLevel.allCases.map { level in
                MenuItem(level == .debug ? "debug (all messages)" : "\(level.rawValue) and above", id: level.rawValue) {
                    self.closeMenu()
                    var filter = self.unifiedFilter
                    filter.level = level
                    self.setUnifiedFilter(filter)
                }
            }, nested: true, selectedID: unifiedFilter.level.rawValue)
        menu?.searchable = false
    }

    /// Offers the subsystems or categories seen so far. Categories are those of the chosen subsystem.
    private func openUnifiedValues(subsystems: Bool) {
        let entries = unifiedSessions.values.flatMap(\.buffer.entries)
        var values = Set(
            subsystems
                ? entries.map(\.subsystem)
                : entries.filter { unifiedFilter.subsystem == nil || $0.subsystem == unifiedFilter.subsystem }
                    .map(\.category))
        values.remove("")
        if let current = subsystems ? unifiedFilter.subsystem : unifiedFilter.category { values.insert(current) }
        let all = MenuItem(subsystems ? "All subsystems" : "All categories", id: "\0all") {
            self.chooseUnifiedValue(nil, subsystems: subsystems)
        }
        showMenu(
            subsystems ? "Subsystem" : "Category",
            [all]
                + values.sorted().map { value in
                    MenuItem(value, id: value) { self.chooseUnifiedValue(value, subsystems: subsystems) }
                }, nested: true,
            selectedID: (subsystems ? unifiedFilter.subsystem : unifiedFilter.category) ?? "\0all")
    }

    private func chooseUnifiedValue(_ value: String?, subsystems: Bool) {
        closeMenu()
        var filter = unifiedFilter
        if subsystems {
            filter.subsystem = value
            // A category of another subsystem would hide everything.
            if value != nil { filter.category = nil }
        } else {
            filter.category = value
        }
        setUnifiedFilter(filter)
    }

    func setUnifiedFilter(_ filter: UnifiedLogFilter) {
        unifiedFilter = filter
        status = "Unified log · " + filter.summary + (filter.streamEveryRun ? " · streaming every run" : "")
        do { try manager.map { try filter.save(to: $0.store) } } catch {
            status = "Could not save unified log filters: \(error.localizedDescription)"
        }
        updateUnifiedLogs(now: Date())
    }
}

/// The style of row `index` of the unified log. Continuation lines of a multiline message take the style of the
/// message's first line.
func unifiedLogStyle(at index: Int, in lines: [OutputLine]) -> SemanticShapeStyle {
    var index = index
    while index > 0, lines[index].source.hasPrefix(UnifiedLogEntry.continuationIndent) { index -= 1 }
    return unifiedLogStyle(lines[index].source)
}

/// Errors and faults stand out; debug messages recede.
func unifiedLogStyle(_ line: String) -> SemanticShapeStyle {
    if line.hasPrefix("UNIFIED LOG") { return .info }
    switch UnifiedLogEntry.level(ofLine: line) {
    case .fault: return .danger
    case .error: return .warning
    case .debug: return .muted
    default: return .foreground
    }
}
