import Foundation
import LazyXcodeCore
import Synchronization
import Testing

@Test(.timeLimit(.minutes(1))) func recordingStopsWithInterruptAndWaitsForTheFile() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let ready = root.appendingPathComponent("ready")
    let saved = root.appendingPathComponent("saved")
    let stop = AsyncStream<Void>.makeStream()
    let command = Task {
        try await CommandRunner().record(
            "/bin/sh",
            [
                "-c",
                """
                trap 'echo saved > "$2"; exit 0' INT
                touch "$1"
                while true; do sleep 1; done
                """, "recorder", ready.path, saved.path,
            ], readyMessage: nil, until: stop.stream, started: {})
    }
    defer { command.cancel() }
    for _ in 0..<500 where !FileManager.default.fileExists(atPath: ready.path) {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(FileManager.default.fileExists(atPath: ready.path))
    stop.continuation.yield()
    try await command.value
    #expect(try String(contentsOf: saved, encoding: .utf8) == "saved\n")
}

@Test(.timeLimit(.minutes(1))) func recordingWaitsForFirstFrameAcrossStderrReads() async throws {
    let frame = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: frame) }
    let stop = AsyncStream<Void>.makeStream()
    let starts = Mutex<[Bool]>([])
    try await CommandRunner().record(
        "/bin/sh",
        [
            "-c",
            """
            trap 'exit 0' INT
            echo "Recording started"
            printf "Starting up...\\nRecording" >&2
            sleep 1
            touch "$1"
            printf " started\\n" >&2
            for i in 1 2 3 4 5; do sleep 1; done
            exit 1
            """, "recorder", frame.path,
        ], readyMessage: "Recording started", until: stop.stream
    ) {
        starts.withLock { $0.append(FileManager.default.fileExists(atPath: frame.path)) }
        stop.continuation.yield()
    }
    #expect(starts.withLock { $0 } == [true])
}

@Test func recordingThatFailsBeforeTheFirstFrameNeverReportsStarted() async throws {
    let stop = AsyncStream<Void>.makeStream()
    do {
        try await CommandRunner().record(
            "/bin/sh", ["-c", "sleep 1; echo 'Could not open display' >&2; exit 1"],
            readyMessage: "Recording started", until: stop.stream
        ) { Issue.record("The recorder never confirmed a frame") }
        Issue.record("The recorder should have failed")
    } catch let error as AppError {
        #expect(error.message.contains("Could not open display"))
    }
}
