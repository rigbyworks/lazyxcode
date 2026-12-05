import Darwin
import Foundation
import LazyXcodeCore
import SwiftTUI
import Synchronization
import Testing

@testable import LazyXcode

private final class SequenceRecorder: Sendable {
    private let storage = Mutex<[String]>([])
    var sequences: [String] { storage.withLock { $0 } }
    func append(_ value: String) { storage.withLock { $0.append(value) } }
}

private func decodeStatus(_ sequence: String?) -> [String: String]? {
    guard let sequence, sequence.hasPrefix("\u{1B}]7501;"), sequence.hasSuffix("\u{1B}\\") else { return nil }
    let body = String(sequence.dropFirst("\u{1B}]7501;".count).dropLast("\u{1B}\\".count))
    var pairs: [String: String] = [:]
    for pair in body.split(separator: ":") {
        guard let eq = pair.firstIndex(of: "=") else { continue }
        let key = String(pair[..<eq])
        let rawValue = String(pair[pair.index(after: eq)...])
        if key == "msg" || key == "title", let data = Data(base64Encoded: rawValue) {
            pairs[key] = String(decoding: data, as: UTF8.self)
        } else {
            pairs[key] = rawValue
        }
    }
    return pairs
}

private let quitStatusSequence = "\u{1B}]7501;state=idle:app=lazyxcode\u{1B}\\"

@Test @MainActor func terminalSessionClearsResumeOnlyOnUserInitiatedQuit() {
    let userQuitRecorder = SequenceRecorder()
    var clock: Int64 = 1_795_543_200
    let userQuitSession = TerminalSession(
        resumeToken: "dummy-token-replace-me",
        pid: 74877,
        argv: ["lazyxcode"],
        cwd: "/Users/me/App",
        now: { clock },
        write: { userQuitRecorder.append($0) }
    )
    userQuitSession.reportResume()
    userQuitSession.updateStatus(ProgramStatus.Report(state: .idle, msg: "App"))
    // Duplicate status is deduplicated; force: true re-emits (used on SIGCONT).
    userQuitSession.updateStatus(ProgramStatus.Report(state: .idle, msg: "App"))
    userQuitSession.updateStatus(ProgramStatus.Report(state: .idle, msg: "App"), force: true)
    // Backward clock steps still emit monotonic timestamps.
    clock -= 50
    userQuitSession.finish(userInitiatedQuit: true)

    #expect(userQuitRecorder.sequences.count == 5)
    #expect(userQuitRecorder.sequences[0].hasPrefix("\u{1B}]7577;pid=74877:time=1795543200:argv="))
    #expect(decodeStatus(userQuitRecorder.sequences[1])?["state"] == "idle")
    #expect(decodeStatus(userQuitRecorder.sequences[2])?["state"] == "idle")
    #expect(userQuitRecorder.sequences[3].hasPrefix("\u{1B}]7577;pid=74877:time=1795543200:clear=1:mac="))
    // Quit reports idle instead of state=clear, which would erase every record on the terminal.
    #expect(userQuitRecorder.sequences[4] == quitStatusSequence)
    #expect(!userQuitRecorder.sequences.contains { $0.contains("state=clear") })

    // Failed write does not advance lastStatus, so a subsequent call retries.
    let shouldSucceed = Mutex(false)
    let retryRecorder = SequenceRecorder()
    let retrySession = TerminalSession(
        resumeToken: nil, pid: 74877, argv: ["lazyxcode"], cwd: "/Users/me/App",
        write: { sequence in
            guard shouldSucceed.withLock({ $0 }) else { return false }
            retryRecorder.append(sequence)
            return true
        })
    retrySession.updateStatus(ProgramStatus.Report(state: .working, msg: "Building"))
    #expect(retryRecorder.sequences.isEmpty)
    shouldSucceed.withLock { $0 = true }
    retrySession.updateStatus(ProgramStatus.Report(state: .working, msg: "Building"))
    #expect(retryRecorder.sequences.count == 1)

    // Signal / terminal shutdown MUST NOT send OSC 7577 clear=1 or a quit status.
    let signalRecorder = SequenceRecorder()
    let signalSession = TerminalSession(
        resumeToken: "dummy-token-replace-me",
        pid: 74877,
        argv: ["lazyxcode"],
        cwd: "/Users/me/App",
        now: { 1_795_543_200 },
        write: { signalRecorder.append($0) }
    )
    signalSession.reportResume()
    signalSession.updateStatus(ProgramStatus.Report(state: .working, msg: "Building App"))
    signalSession.finish(userInitiatedQuit: false)
    #expect(signalRecorder.sequences.count == 2)
    #expect(!signalRecorder.sequences.contains { $0.contains("clear=1") })
    #expect(!signalRecorder.sequences.contains { $0 == quitStatusSequence })

    // Without a token, resume reports are skipped while status reports still work.
    let noTokenRecorder = SequenceRecorder()
    let noTokenSession = TerminalSession(
        resumeToken: nil,
        pid: 74877,
        argv: ["lazyxcode"],
        cwd: "/Users/me/App",
        write: { noTokenRecorder.append($0) }
    )
    noTokenSession.reportResume()
    noTokenSession.updateStatus(ProgramStatus.Report(state: .idle, msg: "App"))
    noTokenSession.finish(userInitiatedQuit: true)
    #expect(noTokenRecorder.sequences.count == 2)
    #expect(!noTokenRecorder.sequences.contains { $0.contains("7577;") })
    #expect(noTokenRecorder.sequences.last == quitStatusSequence)

    // A session that never reported status sends no quit status.
    let silentRecorder = SequenceRecorder()
    let silentSession = TerminalSession(
        resumeToken: nil, argv: ["lazyxcode"], cwd: "/Users/me/App", write: { silentRecorder.append($0) })
    silentSession.finish(userInitiatedQuit: true)
    #expect(silentRecorder.sequences.isEmpty)
}

@Test @MainActor func terminalSessionRoutesThroughTerminalHostOnlyWhilePresenting() {
    let direct = SequenceRecorder()
    let host = SequenceRecorder()
    let hostAccepts = Mutex(true)
    let session = TerminalSession(
        resumeToken: "dummy-token-replace-me",
        pid: 74877,
        argv: ["lazyxcode"],
        cwd: "/Users/me/App",
        now: { 1_795_543_200 },
        writeThroughHost: { sequence in
            guard hostAccepts.withLock({ $0 }) else { return false }
            host.append(sequence)
            return true
        },
        write: { sequence in
            direct.append(sequence)
            return true
        })

    // Before the TUI starts, reports go straight to the terminal.
    session.reportResume()
    #expect(direct.sequences.count == 1)
    #expect(host.sequences.isEmpty)

    // While the TUI presents, every report goes through the host's writer, never directly.
    session.beginPresenting()
    session.updateStatus(ProgramStatus.Report(state: .working, msg: "Building"))
    session.reportResume()
    #expect(host.sequences.count == 2)
    #expect(direct.sequences.count == 1)

    // A report the host refuses (raw mode not up yet, or a pending write failure) is retried, not written
    // directly, so it can never interleave with a frame.
    hostAccepts.withLock { $0 = false }
    session.updateStatus(ProgramStatus.Report(state: .done, msg: "Built"))
    session.reportResume()
    #expect(host.sequences.count == 2)
    #expect(direct.sequences.count == 1)
    hostAccepts.withLock { $0 = true }
    session.retryPendingReports()
    session.updateStatus(ProgramStatus.Report(state: .done, msg: "Built"))
    #expect(host.sequences.count == 4)
    #expect(host.sequences[2].hasPrefix("\u{1B}]7577;"))
    #expect(decodeStatus(host.sequences[3])?["state"] == "done")
    // Once delivered, the resume report is not re-sent.
    session.retryPendingReports()
    #expect(host.sequences.count == 4)

    // After the TUI restores the terminal, quit reports go straight to the terminal again.
    session.finish(userInitiatedQuit: true)
    #expect(host.sequences.count == 4)
    #expect(direct.sequences.count == 3)
    #expect(direct.sequences[1].contains(":clear=1:mac="))
    #expect(direct.sequences[2] == quitStatusSequence)
}

@Test @MainActor func terminalSessionRetriesResumeClearOnceOnQuit() {
    let attempts = Mutex(0)
    let recorder = SequenceRecorder()
    let session = TerminalSession(
        resumeToken: "dummy-token-replace-me",
        pid: 74877,
        argv: ["lazyxcode"],
        cwd: "/Users/me/App",
        now: { 1_795_543_200 },
        write: { sequence in
            guard sequence.contains("clear=1") else { return true }
            let attempt = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            guard attempt > 1 else { return false }
            recorder.append(sequence)
            return true
        })
    session.finish(userInitiatedQuit: true)
    #expect(attempts.withLock { $0 } == 2)
    #expect(recorder.sequences.count == 1)
}

@Test @MainActor func resumeTokenIsRemovedFromProcessAndChildEnvironments() {
    setenv(ProgramResume.tokenEnvironmentKey, "dummy-token-replace-me", 1)
    #expect(TerminalSession.consumeResumeToken() == "dummy-token-replace-me")
    #expect(getenv(ProgramResume.tokenEnvironmentKey) == nil)
    #expect(CommandRunner.childEnvironment()[ProgramResume.tokenEnvironmentKey] == nil)
    #expect(TerminalSession.consumeResumeToken() == nil)
}

/// Reads up to `count` bytes from a non-blocking `fd`, giving up after `timeout`.
private func readBytes(from fd: Int32, count: Int, timeout: Duration = .seconds(2)) async -> Data {
    let deadline = ContinuousClock.now + timeout
    var received = Data()
    var buffer = [UInt8](repeating: 0, count: 8192)
    while received.count < count && ContinuousClock.now < deadline {
        let length = buffer.withUnsafeMutableBytes {
            Darwin.read(fd, $0.baseAddress, min($0.count, count - received.count))
        }
        if length > 0 {
            received.append(contentsOf: buffer.prefix(length))
        } else {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
    return received
}

/// Opens a pipe with both ends non-blocking and fills it until the write end returns EAGAIN.
private func filledNonBlockingPipe() -> (read: Int32, write: Int32, filled: Int) {
    var fds: [Int32] = [0, 0]
    #expect(pipe(&fds) == 0)
    for fd in fds {
        let flags = fcntl(fd, F_GETFL, 0)
        #expect(fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0)
    }
    let filler = [UInt8](repeating: 0x20, count: 4096)
    var filled = 0
    while true {
        let written = filler.withUnsafeBytes { Darwin.write(fds[1], $0.baseAddress, filler.count) }
        guard written > 0 else {
            #expect(errno == EAGAIN || errno == EWOULDBLOCK)
            break
        }
        filled += written
    }
    return (fds[0], fds[1], filled)
}

@Test func nonBlockingFileDescriptorWriteCompletesAcrossEAGAIN() async throws {
    let (readFD, writeFD, filled) = filledNonBlockingPipe()
    defer {
        close(readFD)
        close(writeFD)
    }

    let sequence = try #require(ProgramStatus.Report(state: .working, msg: "Building App").encode())
    let writer = Task.detached {
        TerminalSession.writeToFileDescriptor(sequence, fd: writeFD, timeoutMilliseconds: 1000)
    }

    // Drain the filler and then read the written sequence.
    let received = await readBytes(from: readFD, count: filled + sequence.utf8.count)

    #expect(await writer.value == true)
    #expect(String(decoding: received.dropFirst(filled), as: UTF8.self) == sequence)
}

@Test func nonBlockingFileDescriptorWriteTimesOutWithoutWritingWhenNeverWritable() async throws {
    let (readFD, writeFD, filled) = filledNonBlockingPipe()
    defer {
        close(readFD)
        close(writeFD)
    }

    let sequence = try #require(ProgramStatus.Report(state: .working, msg: "Building App").encode())
    #expect(!TerminalSession.writeToFileDescriptor(sequence, fd: writeFD, timeoutMilliseconds: 20))
    let received = await readBytes(from: readFD, count: filled + 1, timeout: .milliseconds(200))
    #expect(received.count == filled)
}

@Test func nonBlockingFileDescriptorWriteFinishesASequenceItStarted() async throws {
    let (readFD, writeFD, filled) = filledNonBlockingPipe()
    defer {
        close(readFD)
        close(writeFD)
    }

    // Free less room than the sequence needs, so the first write is partial.
    let sequence = String(repeating: "x", count: 1024)
    let partialRoom = 512
    var drain = [UInt8](repeating: 0, count: partialRoom)
    var freed = 0
    while freed < partialRoom {
        let count = drain.withUnsafeMutableBytes { Darwin.read(readFD, $0.baseAddress, partialRoom - freed) }
        if count > 0 { freed += count }
    }
    let writer = Task.detached {
        TerminalSession.writeToFileDescriptor(
            sequence, fd: writeFD, timeoutMilliseconds: 10, completionTimeoutMilliseconds: 2000)
    }

    // The initial timeout passes before the reader frees more room; the started sequence must still finish.
    try await Task.sleep(for: .milliseconds(100))
    let received = await readBytes(from: readFD, count: filled - partialRoom + sequence.utf8.count)

    #expect(await writer.value == true)
    #expect(received.count == filled - partialRoom + sequence.utf8.count)
    #expect(String(decoding: received.suffix(sequence.utf8.count), as: UTF8.self) == sequence)
}

@Test @MainActor func workspaceStatusTracksBuildLifecycleAndUserAcknowledgement() async throws {
    struct BuildRunner: CommandRunning {
        let shouldFail: Bool
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            if shouldFail { throw AppError("compile failed") }
            return Data("BUILD SUCCEEDED\n".utf8)
        }
    }

    for shouldFail in [false, true] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = SequenceRecorder()
        let session = TerminalSession(
            resumeToken: nil, argv: ["lazyxcode"], cwd: root.path, write: { recorder.append($0) })
        let container = Container(
            kind: .project, name: "App.xcodeproj", path: root.appendingPathComponent("App.xcodeproj").path)
        let client = XcodeClient(runner: BuildRunner(shouldFail: shouldFail))
        let manager = try BuildManager(
            store: ProjectStore(container: container, stateRoot: root, cacheRoot: root), client: client)
        let model = WorkspaceModel(containers: [container], client: client, terminalSession: session)
        model.manager = manager
        model.managers[container.path] = manager
        model.scheme = "App"
        model.schemes = ["App"]
        model.destinations = [Destination(id: "sim", name: "iPhone 16", platform: "iOS Simulator")]
        model.destinationID = "sim"
        model.syncTerminalStatus()
        #expect(decodeStatus(recorder.sequences.last)?["state"] == "idle")

        model.queue(.build)
        model.syncTerminalStatus()
        #expect(decodeStatus(recorder.sequences.last)?["state"] == "working")

        while model.hasActiveActivities {
            model.tick()
            try await Task.sleep(for: .milliseconds(10))
        }
        model.tick()

        let finished = try #require(decodeStatus(recorder.sequences.last))
        #expect(finished["state"] == (shouldFail ? "error" : "done"))
        #expect(finished["app"] == "lazyxcode")
        #expect(finished["msg"]?.contains("App") == true)

        // Pressing a navigation key acknowledges the completed result and returns to idle.
        let view = WorkspaceView(model: model, live: false)
        #expect(view.handle(KeyPress(.character("2"))) == .handled)
        let acknowledged = try #require(decodeStatus(recorder.sequences.last))
        #expect(acknowledged["state"] == "idle")
        #expect(acknowledged["msg"] == "App · iPhone 16")
    }
}

@Test @MainActor func workspaceStatusReportsBlockedPromptsIdleOnCancelAndModifiedQuitSafety() async throws {
    struct HangingBuild: CommandRunning {
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            try await Task.sleep(for: .seconds(60))
            return Data()
        }
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let recorder = SequenceRecorder()
    let session = TerminalSession(
        resumeToken: nil, argv: ["lazyxcode"], cwd: root.path, write: { recorder.append($0) })
    let container = Container(
        kind: .project, name: "App.xcodeproj", path: root.appendingPathComponent("App.xcodeproj").path)
    let client = XcodeClient(runner: HangingBuild())
    let manager = try BuildManager(
        store: ProjectStore(container: container, stateRoot: root, cacheRoot: root), client: client)
    let model = WorkspaceModel(containers: [container], client: client, terminalSession: session)
    model.manager = manager
    model.managers[container.path] = manager
    model.scheme = "App"
    model.schemes = ["App"]
    model.destinations = [Destination(id: "sim", name: "iPhone 16", platform: "iOS Simulator")]
    model.destinationID = "sim"
    let view = WorkspaceView(model: model, live: false)

    // Modified quit keys (Ctrl+Shift+C, Alt+q) must not latch quitRequested or freeze status.
    #expect(view.handle(KeyPress(.character("c"), modifiers: [.ctrl, .shift])) == .ignored)
    #expect(view.handle(KeyPress(.character("q"), modifiers: .alt)) == .ignored)
    #expect(!model.quitRequested)

    // Cache clear confirmation is a permission-blocked prompt.
    #expect(view.handle(KeyPress(.character("c"))) == .handled)
    let cachePrompt = try #require(decodeStatus(recorder.sequences.last))
    #expect(cachePrompt["state"] == "blocked")
    #expect(cachePrompt["kind"] == "permission")
    #expect(cachePrompt["msg"] == "Clear build cache?")
    #expect(view.handle(KeyPress(.escape)) == .handled)
    #expect(decodeStatus(recorder.sequences.last)?["state"] == "idle")

    // Active build + quit opens a permission-blocked confirmation; Shift+Return does not exit.
    model.queue(.build)
    while !manager.active {
        model.tick()
        try await Task.sleep(for: .milliseconds(10))
    }
    model.tick()
    #expect(decodeStatus(recorder.sequences.last)?["state"] == "working")

    #expect(view.handle(KeyPress(.character("q"))) == .handled)
    let quitPrompt = try #require(decodeStatus(recorder.sequences.last))
    #expect(quitPrompt["state"] == "blocked")
    #expect(quitPrompt["kind"] == "permission")
    model.menu?.index = 1
    #expect(view.handle(KeyPress(.return, modifiers: .shift)) == .handled)
    #expect(!model.quitRequested)
    #expect(view.handle(KeyPress(.escape)) == .handled)
    #expect(decodeStatus(recorder.sequences.last)?["state"] == "working")

    // Cancelling the running build reports idle (not error or done).
    model.cancelSelected()
    while model.hasActiveActivities {
        model.tick()
        try await Task.sleep(for: .milliseconds(10))
    }
    model.tick()
    #expect(decodeStatus(recorder.sequences.last)?["state"] == "idle")

    // Confirming "Cancel activities and quit" with unmodified Return sets quitRequested.
    model.queue(.build)
    while !manager.active {
        model.tick()
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(view.handle(KeyPress(.character("q"))) == .handled)
    model.menu?.index = 1
    #expect(view.handle(KeyPress(.return)) == .ignored)
    #expect(model.quitRequested)
    await model.shutdown()
}

@Test @MainActor func workspaceStatusLoadingDoesNotLeakSharedStatusAndHandlesConcurrentOutcomes() async throws {
    struct SplitBuildRunner: CommandRunning {
        func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data
        {
            if arguments.contains("FailingScheme") {
                try await Task.sleep(for: .milliseconds(30))
                throw AppError("build failed")
            }
            try await Task.sleep(for: .milliseconds(80))
            return Data("BUILD SUCCEEDED\n".utf8)
        }
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let recorder = SequenceRecorder()
    let session = TerminalSession(
        resumeToken: nil, argv: ["lazyxcode"], cwd: root.path, write: { recorder.append($0) })
    let container = Container(
        kind: .project, name: "App.xcodeproj", path: root.appendingPathComponent("App.xcodeproj").path)
    let client = XcodeClient(runner: SplitBuildRunner())
    let manager = try BuildManager(
        store: ProjectStore(container: container, stateRoot: root, cacheRoot: root), client: client)
    let model = WorkspaceModel(containers: [container], client: client, terminalSession: session)
    model.manager = manager
    model.managers[container.path] = manager
    model.schemes = ["FailingScheme", "PassingScheme"]
    let destA = Destination(id: "sim-a", name: "iPhone A", platform: "iOS Simulator")
    let destB = Destination(id: "sim-b", name: "iPhone B", platform: "iOS Simulator")
    model.destinations = [destA, destB]

    // While loading, overwriting model.status with a local path or stderr must not leak into OSC 7501 msg.
    model.load("Downloading artifact...") {
        model.status = "Downloaded /Users/secret/.cache/lazyxcode/private.zip"
        try await Task.sleep(for: .milliseconds(40))
    }
    model.tick()
    let loadingStatus = try #require(decodeStatus(recorder.sequences.last))
    #expect(loadingStatus["state"] == "working")
    #expect(loadingStatus["msg"] == "Downloading artifact...")
    await model.pending?.value

    // Concurrent builds show (+1 more), and a failure is preserved even when the second build succeeds later.
    model.scheme = "FailingScheme"
    model.destinationID = destA.id
    model.queue(.build)
    model.scheme = "PassingScheme"
    model.destinationID = destB.id
    model.queue(.build)

    var sawConcurrent = false
    while model.hasActiveActivities {
        model.tick()
        if let msg = decodeStatus(recorder.sequences.last)?["msg"], msg.contains("(+1 more)") {
            sawConcurrent = true
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    model.tick()
    #expect(sawConcurrent)
    let finalOutcome = try #require(decodeStatus(recorder.sequences.last))
    #expect(finalOutcome["state"] == "error")
    #expect(finalOutcome["msg"]?.contains("FailingScheme") == true)
}

@Test @MainActor func workspaceStatusCoversStartupPickerLowSpaceCloudAndSimulatorCreation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let recorder = SequenceRecorder()
    let session = TerminalSession(
        resumeToken: nil, argv: ["lazyxcode"], cwd: root.path, write: { recorder.append($0) })
    let c1 = Container(kind: .project, name: "One.xcodeproj", path: root.appendingPathComponent("One.xcodeproj").path)
    let c2 = Container(kind: .project, name: "Two.xcodeproj", path: root.appendingPathComponent("Two.xcodeproj").path)
    let client = XcodeClient(runner: DeviceManagerRunner())
    let model = WorkspaceModel(containers: [c1, c2], client: client, terminalSession: session)

    // Multi-container startup prompts with blocked/question; manual openContainers does not.
    model.openContainers(prompting: true)
    model.syncTerminalStatus()
    let startupPrompt = try #require(decodeStatus(recorder.sequences.last))
    #expect(startupPrompt["state"] == "blocked")
    #expect(startupPrompt["kind"] == "question")
    #expect(startupPrompt["msg"] == "Choose a project or workspace")

    model.openContainers()
    model.syncTerminalStatus()
    #expect(decodeStatus(recorder.sequences.last)?["state"] == "idle")
    model.closeMenu()

    // The first destination query for a newly chosen scheme is a cold load and reports working.
    model.scheme = "App"
    model.destinations = []
    model.awaitingFirstDestinations = true
    model.destinationRefresh = Task {}
    model.syncTerminalStatus()
    #expect(decodeStatus(recorder.sequences.last)?["state"] == "working")
    // Periodic refreshes stay silent, even for a scheme that has no destinations.
    model.awaitingFirstDestinations = false
    model.syncTerminalStatus()
    #expect(decodeStatus(recorder.sequences.last)?["state"] == "idle")
    model.destinationRefresh = nil
    model.scheme = ""

    // Low disk space prompt emits blocked/permission.
    model.warnLowSpace(5 * 1024 * 1024 * 1024) {}
    model.syncTerminalStatus()
    let spacePrompt = try #require(decodeStatus(recorder.sequences.last))
    #expect(spacePrompt["state"] == "blocked")
    #expect(spacePrompt["kind"] == "permission")
    model.closeMenu()

    // Empty Cloud products list must NOT emit blocked/question; non-empty list does.
    model.cloudProducts = []
    model.openCloudProducts(prompting: true)
    model.syncTerminalStatus()
    #expect(decodeStatus(recorder.sequences.last)?["state"] != "blocked")
    model.closeMenu()

    let productJSON = try JSONDecoder().decode(
        JSONValue.self, from: Data(#"{"id":"prod-1","type":"ciProducts","attributes":{"name":"MyApp"}}"#.utf8))
    model.cloudProducts = [CloudResource(productJSON)]
    model.openCloudProducts(prompting: true)
    model.syncTerminalStatus()
    let cloudPrompt = try #require(decodeStatus(recorder.sequences.last))
    #expect(cloudPrompt["state"] == "blocked")
    #expect(cloudPrompt["kind"] == "question")
    model.closeMenu()

    // Simulator creation reports working and then done on completion.
    model.showDevices()
    await model.deviceRefresh?.value
    let runtime = try #require(model.simulatorInventory?.runtimes.first)
    let deviceType = try #require(runtime.deviceTypes.first)
    model.simulatorDraft = SimulatorDraft(runtime: runtime, deviceType: deviceType, name: "QA Phone")
    model.submitSimulator()
    let creating = try #require(decodeStatus(recorder.sequences.last))
    #expect(creating["state"] == "working")
    #expect(creating["msg"] == "Creating QA Phone...")
    await model.simulatorCreation?.value
    model.syncTerminalStatus()
    let created = try #require(decodeStatus(recorder.sequences.last))
    #expect(created["state"] == "done")
    #expect(created["msg"] == "Created simulator QA Phone")

    await model.shutdown()
}
