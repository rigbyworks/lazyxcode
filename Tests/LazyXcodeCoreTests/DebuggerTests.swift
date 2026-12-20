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
    try """
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    int main(int argc, char **argv) {
        const char *mode = getenv("RIG940_MODE");
        if (argc == 4 && !strcmp(argv[1], "--mode") && !strcmp(argv[2], "two words") &&
            !strcmp(argv[3], "") && mode && !strcmp(mode, "preview=selected")) {
            puts("resumed");
        }
    }
    """.write(to: source, atomically: true, encoding: .utf8)
    try await CommandRunner().run("xcrun", ["clang", "-o", executable.path, source.path])
    let product = Product(appPath: app.path, bundleID: "com.example.Hello")
    let mac = Destination(id: "mac", name: "My Mac", platform: "macOS")
    let client = XcodeClient()
    let url = fixture.root.appendingPathComponent("log")
    let log = try ActivityLog(url: url)
    var options = LaunchOptions()
    options.arguments = ["--mode", "two words", ""]
    options.environment = ["RIG940_MODE": "preview=selected"]
    try await client.launch(
        product, on: mac, log: log, options: options,
        debugger: { pid in
            defer { kill(pid, SIGCONT) }
            try await Task.sleep(for: .milliseconds(100))
            #expect(try await client.debugPID(product, on: mac) == pid)
            #expect(log.snapshot().text.isEmpty)
        })
    #expect(log.snapshot().text.contains("resumed"))
    #expect(try String(contentsOf: url, encoding: .utf8) == "resumed\n")
    await #expect(throws: AppError.self) { try await client.debugPID(product, on: mac) }
}

@Test func cancellingDebuggerWaitStopsAndReapsOnlyTheChild() async throws {
    // Like LLDB, the stand-in shares the terminal's foreground process group.
    let child = try CommandRunner.spawn(
        ["/bin/sleep", "8"], name: "Debugger fixture", environment: CommandRunner.childEnvironment(), terminal: true)
    let waiting = Task { await CommandRunner.wait(child, terminateOnCancel: true) }
    waiting.cancel()
    #expect(await waiting.value == 128 + SIGTERM)
    var status: Int32 = 0
    let result = waitpid(child, &status, WNOHANG)
    let error = errno
    #expect(result == -1 && error == ECHILD)
}
