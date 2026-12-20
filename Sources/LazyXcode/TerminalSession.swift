import Darwin
import Foundation
import LazyXcodeCore
import SwiftTUI

/// Manages OSC 7501 (Program Status) and OSC 7577 (Program Resume) emissions for an interactive session.
///
/// While the TUI presents, reports go through ``TerminalOutOfBandOutput`` so they are written after a frame,
/// never inside one. Before and after the TUI runs, nothing else writes to the terminal, and reports go straight
/// to the terminal device.
@MainActor
final class TerminalSession {
    typealias Write = @Sendable (String) -> Bool

    private let resumeToken: String?
    private let pid: Int32
    private let argv: [String]
    private let cwd: String
    private let now: () -> Int64
    private let writeDirect: Write
    private let writeThroughHost: Write
    private let closeOutput: () -> Void
    private var presentsThroughHost = false
    private var lastResumeTimestamp: Int64 = 0
    private var lastStatus: ProgramStatus.Report?
    private var resumeReportPending = false
    private var continueSource: DispatchSourceSignal?

    /// The idle report sent when the user quits. The terminal may drop it once the process exits; unlike
    /// `state=clear` it leaves other programs' records alone.
    static let quitStatus = ProgramStatus.Report(state: .idle)

    init(
        resumeToken: String?,
        pid: Int32 = getpid(),
        argv: [String],
        cwd: String,
        now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) },
        writeThroughHost: @escaping Write = { TerminalOutOfBandOutput.submit($0) },
        closeOutput: @escaping () -> Void = {},
        write: @escaping Write
    ) {
        self.resumeToken = resumeToken.flatMap { $0.isEmpty ? nil : $0 }
        self.pid = pid
        self.argv = argv
        self.cwd = cwd
        self.now = now
        self.writeDirect = write
        self.writeThroughHost = writeThroughHost
        self.closeOutput = closeOutput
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
            writeThroughHost: { sequence in
                write(sequence)
                return true
            },
            write: { sequence in
                write(sequence)
                return true
            })
    }

    static func live(resumeToken: String?, argv: [String], cwd: String) -> TerminalSession {
        guard isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0 else {
            return TerminalSession(
                resumeToken: nil, argv: argv, cwd: cwd, writeThroughHost: { _ in true }, write: { _ in true })
        }
        // A descriptor of our own keeps O_NONBLOCK, and with it the write timeout, whatever the TUI does to the
        // file status flags of stdin and stdout.
        let reportFD = openTerminalDevice(of: STDOUT_FILENO)
        let fd = reportFD >= 0 ? reportFD : STDOUT_FILENO
        return TerminalSession(
            resumeToken: resumeToken,
            argv: argv,
            cwd: cwd,
            closeOutput: { if reportFD >= 0 { close(reportFD) } },
            write: { writeToFileDescriptor($0, fd: fd) })
    }

    /// Opens the terminal device behind `fd` for non-blocking writes, or returns -1.
    nonisolated static func openTerminalDevice(of fd: Int32) -> Int32 {
        guard let name = ttyname(fd) else { return -1 }
        return open(name, O_WRONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
    }

    /// Reads `OSC7577_TOKEN` and removes it from the process environment so child processes
    /// such as `xcodebuild`, build scripts, and launched apps never inherit it.
    static func consumeResumeToken() -> String? {
        let token = ProcessInfo.processInfo.environment[ProgramResume.tokenEnvironmentKey]
        unsetenv(ProgramResume.tokenEnvironmentKey)
        return token.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Routes reports through the TUI's terminal writer until ``endPresenting()``. Call just before the TUI starts.
    func beginPresenting() {
        presentsThroughHost = true
    }

    /// Writes reports straight to the terminal again. Call once the TUI has restored the terminal.
    func endPresenting() {
        presentsThroughHost = false
    }

    func reportResume() {
        guard let resumeToken else { return }
        let timestamp = nextTimestamp()
        guard
            let sequence = ProgramResume.report(
                pid: pid, timestamp: timestamp, argv: argv, cwd: cwd, token: resumeToken)
        else { return }
        resumeReportPending = !send(sequence)
    }

    /// Re-sends a resume report that failed to reach the terminal.
    func retryPendingReports() {
        if resumeReportPending { reportResume() }
    }

    @discardableResult
    func clearResume() -> Bool {
        guard let resumeToken else { return true }
        resumeReportPending = false
        let timestamp = nextTimestamp()
        guard let sequence = ProgramResume.clear(pid: pid, timestamp: timestamp, token: resumeToken) else {
            return true
        }
        return send(sequence)
    }

    /// Sends `report` unless it matches the last delivered one. A report that fails to reach the terminal is
    /// not recorded, so the next call with the same report sends it again.
    func updateStatus(_ report: ProgramStatus.Report, force: Bool = false) {
        guard force || report != lastStatus else { return }
        guard let encoded = report.encode() else { return }
        if send(encoded) { lastStatus = report }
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

    /// Ends the session. On user-initiated quit, sends OSC 7577 `clear=1` and an idle OSC 7501 report. Resume
    /// records survive SIGTERM, SIGHUP, and terminal loss.
    func finish(userInitiatedQuit: Bool) {
        stopObservingContinueSignal()
        endPresenting()
        if userInitiatedQuit {
            if !clearResume() { clearResume() }
            if lastStatus != nil { updateStatus(Self.quitStatus) }
        }
        closeOutput()
    }

    private func send(_ sequence: String) -> Bool {
        presentsThroughHost ? writeThroughHost(sequence) : writeDirect(sequence)
    }

    private func nextTimestamp() -> Int64 {
        let current = max(1, now())
        let timestamp = max(lastResumeTimestamp, current)
        lastResumeTimestamp = timestamp
        return timestamp
    }

    /// Writes `sequence` to a possibly non-blocking `fd`. It waits up to `timeoutMilliseconds` for the
    /// terminal to accept the first byte. Once any byte is written, it allows `completionTimeoutMilliseconds`
    /// to finish, so a slow terminal is not left inside an unterminated escape sequence.
    nonisolated static func writeToFileDescriptor(
        _ sequence: String,
        fd: Int32,
        timeoutMilliseconds: Int32 = 200,
        completionTimeoutMilliseconds: Int32 = 1000
    ) -> Bool {
        let bytes = Array(sequence.utf8)
        guard !bytes.isEmpty else { return true }
        var deadline = ContinuousClock.now + .milliseconds(Int(max(1, timeoutMilliseconds)))
        return bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var written = 0
            while written < bytes.count {
                let result = Darwin.write(fd, base.advanced(by: written), bytes.count - written)
                if result > 0 {
                    if written == 0 && result < bytes.count {
                        deadline = max(
                            deadline,
                            ContinuousClock.now + .milliseconds(Int(max(1, completionTimeoutMilliseconds))))
                    }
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
        terminalSession.retryPendingReports()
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
        // Only a cold load counts as work. Periodic destination refreshes stay silent, even for a scheme
        // that has no destinations.
        if (discovery != nil && schemes.isEmpty) || (destinationRefresh != nil && awaitingFirstDestinations) {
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
            case .resolvePackages, .resolveStrictly, .updatePackages, .resetPackageCache:
                message = "Resolved packages · \(record.container.name) (\(duration))"
            case .discoverTests: message = "Found tests · \(record.scheme)"
            case .archive: message = "Archived \(record.scheme) (\(duration))"
            case .export: message = "Exported \(record.scheme) (\(duration))"
            case .analyze: message = "Analyzed \(record.scheme) (\(duration))"
            }
            unseenTerminalOutcome = ProgramStatus.Report(state: .done, msg: message)
        case .packageFailed:
            unseenTerminalOutcome = ProgramStatus.Report(
                state: .error, msg: "Package resolution failed · \(record.container.name)")
        case .buildFailed:
            let noun = record.operation == .archive || record.operation == .export ? record.operationLabel : "Build"
            unseenTerminalOutcome = ProgramStatus.Report(
                state: .error, msg: "\(noun) failed · \(record.scheme) (\(duration))")
        case .testFailed:
            unseenTerminalOutcome = ProgramStatus.Report(
                state: .error, msg: "Tests failed · \(record.scheme) (\(duration))")
        case .runFailed:
            unseenTerminalOutcome = ProgramStatus.Report(
                state: .error, msg: "Run failed · \(record.scheme) (\(duration))")
        case .crashed:
            unseenTerminalOutcome = ProgramStatus.Report(
                state: .error, msg: "App crashed · \(record.scheme) (\(duration))")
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
        case .resolving: return "Resolving packages · \(record.container.name)"
        case .building:
            let verb =
                switch record.operation {
                case .archive: "Archiving"
                case .export: "Exporting"
                case .analyze: "Analyzing"
                default: "Building"
                }
            return "\(verb) \(record.scheme) · \(record.simulator.name)"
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
