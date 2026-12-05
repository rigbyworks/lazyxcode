import Darwin
import Foundation
import LazyXcodeCore

/// Manages OSC 7501 (Program Status) and OSC 7577 (Program Resume) emissions for an interactive session.
@MainActor
final class TerminalSession {
    private enum Writer {
        case sync(@Sendable (String) -> Bool)
        case async(
            write: @Sendable (String, @escaping @Sendable (Bool) -> Void) -> Void,
            flush: () -> Void
        )
    }

    private let resumeToken: String?
    private let pid: Int32
    private let argv: [String]
    private let cwd: String
    private let writer: Writer
    private let now: () -> Int64
    private var lastResumeTimestamp: Int64 = 0
    private var lastStatus: ProgramStatus.Report?
    private var hasReportedStatus = false
    private var statusGeneration: UInt64 = 0
    private var continueSource: DispatchSourceSignal?

    init(
        resumeToken: String?,
        pid: Int32 = getpid(),
        argv: [String],
        cwd: String,
        now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) },
        write: @escaping @Sendable (String) -> Bool
    ) {
        self.resumeToken = resumeToken.flatMap { $0.isEmpty ? nil : $0 }
        self.pid = pid
        self.argv = argv
        self.cwd = cwd
        self.now = now
        self.writer = .sync(write)
    }

    init(
        resumeToken: String?,
        pid: Int32 = getpid(),
        argv: [String],
        cwd: String,
        now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) },
        flush: @escaping () -> Void = {},
        writeAsync: @escaping @Sendable (String, @escaping @Sendable (Bool) -> Void) -> Void
    ) {
        self.resumeToken = resumeToken.flatMap { $0.isEmpty ? nil : $0 }
        self.pid = pid
        self.argv = argv
        self.cwd = cwd
        self.now = now
        self.writer = .async(write: writeAsync, flush: flush)
    }

    convenience init(
        resumeToken: String?,
        pid: Int32 = getpid(),
        argv: [String],
        cwd: String,
        now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) },
        write: @escaping @Sendable (String) -> Void
    ) {
        self.init(
            resumeToken: resumeToken,
            pid: pid,
            argv: argv,
            cwd: cwd,
            now: now,
            write: { sequence in
                write(sequence)
                return true
            })
    }

    static func live(resumeToken: String?, argv: [String], cwd: String) -> TerminalSession {
        let isTTY = isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0
        return asyncFileDescriptor(
            resumeToken: resumeToken,
            argv: argv,
            cwd: cwd,
            fd: STDOUT_FILENO,
            enabled: isTTY)
    }

    static func asyncFileDescriptor(
        resumeToken: String?,
        pid: Int32 = getpid(),
        argv: [String],
        cwd: String,
        fd: Int32,
        enabled: Bool = true,
        timeoutMilliseconds: Int32 = 200,
        now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) }
    ) -> TerminalSession {
        guard enabled else {
            return TerminalSession(resumeToken: nil, pid: pid, argv: argv, cwd: cwd, now: now, write: { _ in true })
        }
        let queue = DispatchQueue(label: "lazyxcode.terminal-protocols")
        return TerminalSession(
            resumeToken: resumeToken,
            pid: pid,
            argv: argv,
            cwd: cwd,
            now: now,
            flush: { queue.sync {} },
            writeAsync: { sequence, completion in
                queue.async {
                    let delivered = Self.writeToFileDescriptor(
                        sequence, fd: fd, timeoutMilliseconds: timeoutMilliseconds)
                    completion(delivered)
                }
            })
    }

    /// Reads `OSC7577_TOKEN` and removes it from the process environment so child processes
    /// such as `xcodebuild`, build scripts, and launched apps never inherit it.
    static func consumeResumeToken() -> String? {
        let token = ProcessInfo.processInfo.environment[ProgramResume.tokenEnvironmentKey]
        unsetenv(ProgramResume.tokenEnvironmentKey)
        return token.flatMap { $0.isEmpty ? nil : $0 }
    }

    func reportResume() {
        guard let resumeToken else { return }
        let timestamp = nextTimestamp()
        guard
            let sequence = ProgramResume.report(
                pid: pid, timestamp: timestamp, argv: argv, cwd: cwd, token: resumeToken)
        else { return }
        sendRaw(sequence)
    }

    func clearResume() {
        guard let resumeToken else { return }
        let timestamp = nextTimestamp()
        guard let sequence = ProgramResume.clear(pid: pid, timestamp: timestamp, token: resumeToken) else { return }
        sendRaw(sequence)
    }

    func updateStatus(_ report: ProgramStatus.Report, force: Bool = false) {
        guard force || report != lastStatus else { return }
        guard let encoded = report.encode() else { return }
        sendStatus(report, encoded: encoded)
    }

    func clearStatus() {
        guard hasReportedStatus, lastStatus?.state != .clear else { return }
        guard let encoded = ProgramStatus.Report.clear.encode() else { return }
        sendStatus(.clear, encoded: encoded)
    }

    /// Re-reports resume and current status when the process is continued after suspension (SIGCONT).
    func startObservingContinueSignal(onContinue: @escaping @MainActor () -> Void) {
        stopObservingContinueSignal()
        let source = DispatchSource.makeSignalSource(signal: SIGCONT, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.reportResume()
                onContinue()
            }
        }
        source.resume()
        continueSource = source
    }

    func stopObservingContinueSignal() {
        continueSource?.cancel()
        continueSource = nil
    }

    /// Ends the session. Sends OSC 7577 `clear=1` and OSC 7501 `state=clear` only on user-initiated quit,
    /// preserving resume records when the terminal exits via SIGTERM, SIGHUP, or terminal loss.
    func finish(userInitiatedQuit: Bool) {
        stopObservingContinueSignal()
        if userInitiatedQuit {
            clearResume()
            clearStatus()
        }
        if case .async(_, let flush) = writer {
            flush()
        }
    }

    private func sendRaw(_ sequence: String) {
        switch writer {
        case .sync(let write):
            _ = write(sequence)
        case .async(let write, _):
            write(sequence) { _ in }
        }
    }

    private func sendStatus(_ report: ProgramStatus.Report, encoded: String) {
        statusGeneration &+= 1
        let generation = statusGeneration
        switch writer {
        case .sync(let write):
            if write(encoded) {
                hasReportedStatus = true
                lastStatus = report
            }
        case .async(let write, _):
            hasReportedStatus = true
            lastStatus = report
            write(encoded) { [weak self] delivered in
                guard !delivered else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.statusGeneration == generation else { return }
                        self.lastStatus = nil
                    }
                }
            }
        }
    }

    private func nextTimestamp() -> Int64 {
        let current = max(1, now())
        let timestamp = max(lastResumeTimestamp, current)
        lastResumeTimestamp = timestamp
        return timestamp
    }

    nonisolated static func writeToFileDescriptor(
        _ sequence: String,
        fd: Int32,
        timeoutMilliseconds: Int32 = 200
    ) -> Bool {
        let bytes = Array(sequence.utf8)
        guard !bytes.isEmpty else { return true }
        let deadline = ContinuousClock.now + .milliseconds(Int(max(1, timeoutMilliseconds)))
        return bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var written = 0
            while written < bytes.count {
                let result = Darwin.write(fd, base.advanced(by: written), bytes.count - written)
                if result > 0 {
                    written += result
                    continue
                }
                if result < 0 && errno == EINTR {
                    continue
                }
                if result < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    let remaining = deadline - ContinuousClock.now
                    let ms =
                        Int64(remaining.components.seconds) * 1000
                        + remaining.components.attoseconds / 1_000_000_000_000_000
                    guard ms > 0 else { return false }
                    var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let ready = poll(&descriptor, 1, Int32(min(Int64(Int32.max), ms)))
                    if ready > 0 {
                        if (descriptor.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 { return false }
                        continue
                    }
                    if ready < 0 && errno == EINTR {
                        continue
                    }
                    return false
                }
                return false
            }
            return true
        }
    }
}

extension WorkspaceModel {
    func acknowledgeTerminalStatus() {
        unseenTerminalOutcome = nil
        syncTerminalStatus()
    }

    func syncTerminalStatus(force: Bool = false) {
        guard !shuttingDown, !quitRequested else { return }

        var activeRecords: [BuildRecord] = []
        if !trackedActiveActivityIDs.isEmpty || hasActiveActivities {
            var activeIDs: Set<String> = []
            var finishedRecords: [BuildRecord] = []
            func inspect(_ records: [BuildRecord]) {
                for record in records {
                    if record.phase.active {
                        if activeIDs.insert(record.id).inserted {
                            activeRecords.append(record)
                        }
                    } else if trackedActiveActivityIDs.contains(record.id) {
                        finishedRecords.append(record)
                    }
                }
            }
            if let manager { inspect(manager.records) }
            for other in managers.values where other !== manager {
                inspect(other.records)
            }
            for record in finishedRecords where !activeIDs.contains(record.id) {
                recordTerminalOutcome(for: record)
            }
            trackedActiveActivityIDs = activeIDs
        }

        if simulatorCreation != nil, let draft = simulatorDraft {
            let trimmed = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { trackedSimulatorCreationName = trimmed }
        } else if simulatorCreation == nil, let name = trackedSimulatorCreationName {
            trackedSimulatorCreationName = nil
            if simulatorDraft == nil {
                if unseenTerminalOutcome?.state != .error {
                    unseenTerminalOutcome = ProgramStatus.Report(state: .done, msg: "Created simulator \(name)")
                }
            } else if let error = simulatorDraft?.error, error != "Cancelled" {
                unseenTerminalOutcome = ProgramStatus.Report(state: .error, msg: "Simulator creation failed · \(name)")
            }
        }

        guard let terminalSession else { return }
        terminalSession.updateStatus(currentTerminalStatus(activeRecords: activeRecords), force: force)
    }

    func currentTerminalStatus(activeRecords: [BuildRecord]) -> ProgramStatus.Report {
        if let menu, let kind = menu.promptKind {
            return ProgramStatus.Report(state: .blocked, kind: kind, msg: menu.promptMessage ?? menu.title)
        }
        if let primary = activeRecords.first {
            var message = Self.activeActivityMessage(primary)
            if activeRecords.count > 1 {
                message += " (+\(activeRecords.count - 1) more)"
            }
            return ProgramStatus.Report(state: .working, msg: message)
        }
        if !queuedRequests.isEmpty {
            return ProgramStatus.Report(state: .working, msg: "Starting activity...")
        }
        if simulatorCreation != nil {
            let name = trackedSimulatorCreationName ?? simulatorDraft?.name ?? "simulator"
            return ProgramStatus.Report(state: .working, msg: "Creating \(name)...")
        }
        if cacheClearing != nil {
            return ProgramStatus.Report(state: .working, msg: "Clearing DerivedData...")
        }
        if loading {
            return ProgramStatus.Report(state: .working, msg: loadingMessage ?? "Working...")
        }
        if (discovery != nil && schemes.isEmpty) || (destinationRefresh != nil && destinations.isEmpty) {
            return ProgramStatus.Report(state: .working, msg: discoveryStatus ?? "Loading project...")
        }
        if let outcome = unseenTerminalOutcome {
            return outcome
        }
        return ProgramStatus.Report(state: .idle, msg: idleTerminalMessage)
    }

    private func recordTerminalOutcome(for record: BuildRecord) {
        let duration = record.duration
        switch record.phase {
        case .succeeded:
            guard unseenTerminalOutcome?.state != .error else { return }
            let message: String
            switch record.operation ?? .build {
            case .build: message = "Built \(record.scheme) (\(duration))"
            case .test: message = "Tests passed · \(record.scheme) (\(duration))"
            case .run: message = "Ran \(record.scheme) (\(duration))"
            case .discoverTests: message = "Found tests · \(record.scheme)"
            }
            unseenTerminalOutcome = ProgramStatus.Report(state: .done, msg: message)
        case .buildFailed:
            unseenTerminalOutcome = ProgramStatus.Report(
                state: .error, msg: "Build failed · \(record.scheme) (\(duration))")
        case .testFailed:
            unseenTerminalOutcome = ProgramStatus.Report(
                state: .error, msg: "Tests failed · \(record.scheme) (\(duration))")
        case .runFailed:
            unseenTerminalOutcome = ProgramStatus.Report(
                state: .error, msg: "Run failed · \(record.scheme) (\(duration))")
        default:
            break
        }
    }

    private var idleTerminalMessage: String {
        if cloudMode {
            if let product = cloudProducts.first(where: { $0.id == cloudProduct })?.name {
                return "Xcode Cloud · \(product)"
            }
            return "Xcode Cloud · \(container.name)"
        }
        if !scheme.isEmpty {
            return destination.map { "\(scheme) · \($0.name)" } ?? scheme
        }
        return container.name
    }

    private static func activeActivityMessage(_ record: BuildRecord) -> String {
        switch record.phase {
        case .queued:
            return "Queued \(record.operationLabel.lowercased()) · \(record.scheme)"
        case .building:
            return "Building \(record.scheme) · \(record.simulator.name)"
        case .testing:
            return record.operation == .discoverTests
                ? "Discovering tests · \(record.scheme)"
                : "Testing \(record.scheme) · \(record.simulator.name)"
        case .booting:
            return "Booting \(record.simulator.name)"
        case .installing:
            return "Installing \(record.scheme) · \(record.simulator.name)"
        case .launching:
            return "Launching \(record.scheme) · \(record.simulator.name)"
        case .running:
            return "Running \(record.scheme) · \(record.simulator.name)"
        default:
            return "\(record.operationLabel) · \(record.scheme)"
        }
    }
}
