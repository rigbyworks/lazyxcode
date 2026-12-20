import Darwin
import Foundation
import Testing

@testable import LazyXcodeCore

@Test @MainActor func debuggerLaunchesMacAppSuspendedAndRecordsOutputAfterDetach() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let app = fixture.root.appendingPathComponent("Hello.app")
    let contents = app.appendingPathComponent("Contents")
    let executable = contents.appendingPathComponent("MacOS/Hello")
    try FileManager.default.createDirectory(
        at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
    try PropertyListSerialization.data(
        fromPropertyList: ["CFBundleExecutable": "Hello"], format: .xml, options: 0
    ).write(to: contents.appendingPathComponent("Info.plist"))
    let source = fixture.root.appendingPathComponent("app.c")
    try "#include <stdio.h>\nint main(void) { puts(\"resumed\"); }".write(to: source, atomically: true, encoding: .utf8)
    try await CommandRunner().run("xcrun", ["clang", "-o", executable.path, source.path])
    let product = Product(appPath: app.path, bundleID: "com.example.Hello")
    let mac = Destination(id: "mac", name: "My Mac", platform: "macOS")
    let client = XcodeClient()
    let log = try ActivityLog(url: fixture.root.appendingPathComponent("log"))
    try await client.launch(
        product, on: mac, log: log,
        debugger: { pid in
            defer { kill(pid, SIGCONT) }
            try await Task.sleep(for: .milliseconds(100))
            #expect(try await client.debugPID(product, on: mac) == pid)
            #expect(log.snapshot().text.isEmpty)
        })
    #expect(log.snapshot().text.contains("resumed"))
    await #expect(throws: AppError.self) { try await client.debugPID(product, on: mac) }
}
