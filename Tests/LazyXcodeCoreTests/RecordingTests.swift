import Foundation
import LazyXcodeCore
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
            ], until: stop.stream, started: {})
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
