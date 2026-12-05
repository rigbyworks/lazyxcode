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

@Test @MainActor func terminalSessionClearsOnlyOnUserInitiatedQuit() {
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
    #expect(userQuitRecorder.sequences[4] == "\u{1B}]7501;state=clear\u{1B}\\")

    // clearStatus deduplicates even after updateStatus(Report(state: .clear)) where app != nil.
    let clearDedupRecorder = SequenceRecorder()
    let clearDedupSession = TerminalSession(
        resumeToken: nil, pid: 74877, argv: ["lazyxcode"], cwd: "/Users/me/App",
        write: { clearDedupRecorder.append($0) })
    clearDedupSession.updateStatus(ProgramStatus.Report(state: .idle, msg: "App"))
    clearDedupSession.updateStatus(ProgramStatus.Report(state: .clear))
    clearDedupSession.clearStatus()
    #expect(clearDedupRecorder.sequences.count == 2)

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

    // Signal / terminal shutdown MUST NOT send OSC 7577 clear=1.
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
    #expect(!signalRecorder.sequences.contains { $0.contains("state=clear") })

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
    #expect(noTokenRecorder.sequences.last == "\u{1B}]7501;state=clear\u{1B}\\")
}

@Test func nonBlockingFileDescriptorWriteCompletesAcrossEAGAIN() async throws {
    var fds: [Int32] = [0, 0]
    #expect(pipe(&fds) == 0)
    let readFD = fds[0]
    let writeFD = fds[1]
    defer {
        close(readFD)
        close(writeFD)
    }
    let flags = fcntl(writeFD, F_GETFL, 0)
    #expect(flags >= 0)
    #expect(fcntl(writeFD, F_SETFL, flags | O_NONBLOCK) == 0)

    // Fill the pipe until EAGAIN so the OSC sequence must wait via poll(POLLOUT).
    let filler = [UInt8](repeating: 0x20, count: 4096)
    var filled = 0
    while true {
        let written = filler.withUnsafeBytes { Darwin.write(writeFD, $0.baseAddress, filler.count) }
        if written > 0 {
            filled += written
        } else {
            #expect(errno == EAGAIN || errno == EWOULDBLOCK)
            break
        }
    }

    let sequence = try #require(ProgramStatus.Report(state: .working, msg: "Building App").encode())
    let writer = Task.detached {
        TerminalSession.writeToFileDescriptor(sequence, fd: writeFD, timeoutMilliseconds: 1000)
    }

    // Drain the filler and then read the written sequence.
    try await Task.sleep(for: .milliseconds(20))
    var buffer = [UInt8](repeating: 0, count: 8192)
    var total = Data()
    let expectedTotal = filled + sequence.utf8.count
    while total.count < expectedTotal {
        let readCount = buffer.withUnsafeMutableBytes { Darwin.read(readFD, $0.baseAddress, $0.count) }
        if readCount > 0 {
            total.append(contentsOf: buffer.prefix(readCount))
        } else {
            break
        }
    }

    #expect(await writer.value == true)
    let tail = String(decoding: total.dropFirst(filled), as: UTF8.self)
    #expect(tail == sequence)
}

@Test @MainActor func asyncFileDescriptorRetriesTimedOutStatusOnceWritable() async throws {
    var fds: [Int32] = [0, 0]
    #expect(pipe(&fds) == 0)
    let readFD = fds[0]
    let writeFD = fds[1]
    defer {
        close(readFD)
        close(writeFD)
    }
    let flags = fcntl(writeFD, F_GETFL, 0)
    #expect(flags >= 0)
    #expect(fcntl(writeFD, F_SETFL, flags | O_NONBLOCK) == 0)

    // Fill the pipe so the first async status write times out on EAGAIN.
    let filler = [UInt8](repeating: 0x20, count: 4096)
    var filled = 0
    while true {
        let written = filler.withUnsafeBytes { Darwin.write(writeFD, $0.baseAddress, filler.count) }
        if written > 0 {
            filled += written
        } else {
            #expect(errno == EAGAIN || errno == EWOULDBLOCK)
            break
        }
    }

    let session = TerminalSession.asyncFileDescriptor(
        resumeToken: nil,
        argv: ["lazyxcode"],
        cwd: "/Users/me/App",
        fd: writeFD,
        timeoutMilliseconds: 20)
    let done = ProgramStatus.Report(state: .done, msg: "Built App")
    session.updateStatus(done)

    // Wait for the 20ms timeout to propagate back to @MainActor, then drain the pipe.
    try await Task.sleep(for: .milliseconds(80))
    var drained = 0
    var buffer = [UInt8](repeating: 0, count: 8192)
    while drained < filled {
        let count = buffer.withUnsafeMutableBytes { Darwin.read(readFD, $0.baseAddress, $0.count) }
        if count > 0 { drained += count } else { break }
    }

    // Re-reporting the identical status (as tick() does) must now retry and deliver it.
    session.updateStatus(done)
    session.finish(userInitiatedQuit: true)

    let expected = try #require(done.encode()) + (try #require(ProgramStatus.Report.clear.encode()))
    var received = Data()
    while received.count < expected.utf8.count {
        let count = buffer.withUnsafeMutableBytes { Darwin.read(readFD, $0.baseAddress, $0.count) }
        if count > 0 { received.append(contentsOf: buffer.prefix(count)) } else { break }
    }
    #expect(String(decoding: received, as: UTF8.self) == expected)
}

@Test @MainActor func asyncStatusFailureDoesNotInvalidateSupersedingStatusAndStillClearsOnQuit() async throws {
    let completions = Mutex<[@Sendable (Bool) -> Void]>([])
    let recorder = SequenceRecorder()
    let session = TerminalSession(
        resumeToken: nil,
        argv: ["lazyxcode"],
        cwd: "/Users/me/App",
        writeAsync: { sequence, completion in
            recorder.append(sequence)
            completions.withLock { $0.append(completion) }
        })

    let working = ProgramStatus.Report(state: .working, msg: "Building")
    let done = ProgramStatus.Report(state: .done, msg: "Built")
    session.updateStatus(working)
    session.updateStatus(done)

    // Older `working` fails after newer `done` was already sent and succeeded.
    let first = completions.withLock { $0[0] }
    let second = completions.withLock { $0[1] }
    second(true)
    first(false)
    try await Task.sleep(for: .milliseconds(20))

    // `done` must stay deduplicated rather than re-emitting because of the stale failure.
    session.updateStatus(done)
    #expect(recorder.sequences.count == 2)

    // If the latest status fails, user-initiated quit must still emit state=clear.
    let err = ProgramStatus.Report(state: .error, msg: "Failed")
    session.updateStatus(err)
    let third = completions.withLock { $0[2] }
    third(false)
    try await Task.sleep(for: .milliseconds(20))

    session.finish(userInitiatedQuit: true)
    #expect(recorder.sequences.last == "\u{1B}]7501;state=clear\u{1B}\\")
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
