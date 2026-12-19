import Foundation
import LazyXcodeCore
import Synchronization
import Testing

@testable import LazyXcode

extension CommandFixture {
    var mcpContext: MCPTools.Context {
        MCPTools.Context(
            directory: project, client: XcodeClient(runner: xcode), stateRoot: state, cacheRoot: cache,
            heartbeat: .milliseconds(1))
    }

    /// Calls a tool directly, collecting its progress messages. Pass `tools` to share one server's tools.
    @MainActor
    func call(
        _ name: String, _ arguments: [String: JSONValue] = [:], progress: Messages? = nil,
        tools: [MCPServer.Tool]? = nil
    ) async throws -> MCPServer.ToolResult {
        let tool = try #require((tools ?? MCPTools.all(mcpContext)).first { $0.name == name })
        let reporter =
            progress.map { messages in
                MCPServer.Progress(enabled: true) { message in messages.list.withLock { $0.append(message) } }
            } ?? .disabled
        return await tool.call(arguments, reporter)
    }

    @MainActor
    func discovery(_ name: DiscoveryCommand.Name, _ arguments: [String] = []) async -> (
        status: Int32, output: String, errors: String
    ) {
        let captured = Captured()
        let status = await DiscoveryCommand.run(
            name, arguments, directory: project, client: XcodeClient(runner: xcode), stateRoot: state,
            cacheRoot: cache,
            output: ActivityCommand.Output(
                standard: { line in captured.standard.withLock { $0 += line + "\n" } },
                error: { line in captured.errors.withLock { $0 += line + "\n" } }))
        return (status, captured.standard.withLock { $0 }, captured.errors.withLock { $0 })
    }
}

/// Progress messages a tool reported.
final class Messages: Sendable {
    let list = Mutex<[String]>([])
    var all: [String] { list.withLock { $0 } }
}

/// The parts of a report that differ between two runs of the same activity.
private func stable(_ report: JSONValue) -> JSONValue {
    var object = report.object
    for key in ["id", "startedAt", "durationSeconds", "logPath", "resultBundlePath"] { object[key] = nil }
    object["steps"] = .array(report["steps"].array.map { .object(["name": $0["name"]]) })
    return .object(object)
}

@Test @MainActor func toolsMatchTheCommandLine() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    let tools = MCPTools.all(fixture.mcpContext)
    #expect(tools.map(\.name) == ["build", "run", "test", "last", "activities", "schemes", "destinations"])
    #expect(tools.filter(\.readOnly).map(\.name) == ["last", "activities", "schemes", "destinations"])
    // Every schema rejects unknown arguments, like the command line rejects unknown flags.
    #expect(tools.allSatisfy { $0.inputSchema["additionalProperties"] == .bool(false) })
    #expect(tools.first { $0.name == "test" }?.inputSchema["properties"]["only"]["type"] == "array")
}

@Test @MainActor func buildToolReturnsTheBuildCommandsJSON() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let progress = Messages()
    let result = try await fixture.call("build", ["destination": "My Mac"], progress: progress)
    #expect(!result.isError)
    let report = try #require(result.structured)
    #expect(try JSONValue.decode(Data(result.text.utf8)) == report)
    #expect(report["status"] == "succeeded")
    #expect(report["destination"]["id"] == "MAC-1")
    // A loaded machine can send a heartbeat while the destination is still being chosen.
    #expect(progress.all.first { !$0.hasPrefix("Choosing the scheme and destination") } == "Building App on My Mac")

    let cli = await fixture.run(.build, ["--destination", "My Mac", "--json"])
    #expect(cli.status == 0)
    #expect(stable(try JSONValue.decode(Data(cli.output.utf8))) == stable(report))
    #expect(try fixture.history().map(\.phase) == [.succeeded, .succeeded])
}

@Test @MainActor func testToolRunsOnlyTheFilteredTests() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.failBuild("Test Case '-[AppTests.Suite testA]' failed (0.1 seconds).\n** TEST FAILED **\n")
    let result = try await fixture.call("test", ["only": ["AppTests/Suite/testA()"]])
    #expect(result.isError)
    let report = try #require(result.structured)
    #expect(report["status"] == "test_failed")
    #expect(report["exitCode"] == 1)
    #expect(report["failedTests"].array.first?["identifier"] == "AppTests/Suite/testA()")
    let test = try #require(await fixture.xcode.calls.first { $0.last == "test" })
    #expect(test.contains("-only-testing:AppTests/Suite/testA()"))
    // One test may be a plain string.
    _ = try await fixture.call("test", ["only": "AppTests/Suite/testB()"])
    #expect(await fixture.xcode.calls.contains { $0.contains("-only-testing:AppTests/Suite/testB()") })
}

@Test @MainActor func testToolReportsATestTargetCompileErrorAsABuildFailure() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.failBuild(testTargetCompileError)
    let result = try await fixture.call("test")
    #expect(result.isError)
    let report = try #require(result.structured)
    #expect(report["status"] == "build_failed")
    #expect(report["exitCode"] == 1)
    #expect(report["tests"] == .null)
    #expect(report["diagnostics"].array.count == 1)
}

@Test @MainActor func badArgumentsAreUsageErrors() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: nil)
    let cases: [(String, [String: JSONValue], String)] = [
        ("build", ["bogus": true], "unknown argument bogus"),
        ("build", ["only": ["A"]], "unknown argument only"),
        ("build", ["scheme": 3], "scheme must be a non-empty string"),
        ("test", ["only": [1]], "only must be an array of non-empty strings"),
        ("run", ["stopAfter": 0], "stopAfter must be a number of seconds greater than 0 and at most 86400"),
        ("last", ["kind": "deploy"], "kind must be build, run, or test, not deploy"),
        ("activities", ["limit": 1.5], "limit must be a positive integer"),
        ("schemes", ["scheme": "App"], "unknown argument scheme"),
    ]
    for (name, arguments, message) in cases {
        let result = try await fixture.call(name, arguments)
        #expect(result.isError)
        #expect(result.structured?["status"] == "usage_error")
        #expect(result.structured?["exitCode"] == 2)
        #expect(result.structured?["error"] == JSONValue.string(message))
    }
    // A missing destination lists the choices, like lazyxcode build --json.
    let result = try await fixture.call("build")
    #expect(result.structured?["status"] == "usage_error")
    #expect(result.structured?["destinations"].array.map { $0["id"] } == ["SIM-1", "MAC-1"])
    #expect(try fixture.history().isEmpty)
}

@Test @MainActor func runToolStopsTheAppAfterStopAfter() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.keepAppRunning()
    // The time simctl takes to start the app doesn't count.
    await fixture.xcode.delayLaunch(.milliseconds(500))
    let progress = Messages()
    let result = try await fixture.call("run", ["stopAfter": 0.2], progress: progress)
    #expect(!result.isError)
    let report = try #require(result.structured)
    #expect(report["status"] == "cancelled")
    #expect(report["appLaunched"] == true)
    #expect(report["exitCode"] == 0)
    #expect(result.more == ["App console:\nhello from the app"])
    #expect(report["console"] == "hello from the app")
    let messages = progress.all
    #expect(messages.contains("The app is running"))
    #expect(messages.contains("hello from the app"))
    #expect(await fixture.xcode.calls.contains(["xcrun", "simctl", "terminate", "SIM-1", "com.example.app"]))
}

@Test @MainActor func cancellingAToolCallStopsTheActivity() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.keepAppRunning()
    let wire = Wire()
    let server = MCPServer(
        name: "lazyxcode", version: "test", instructions: "", tools: MCPTools.all(fixture.mcpContext),
        send: wire.send)
    server.receive(
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"run","_meta":{"progressToken":1}}}"#)
    let deadline = Date().addingTimeInterval(60)
    while await !fixture.xcode.launched && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(await fixture.xcode.launched)
    server.receive(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#)
    try await wire.wait { _ in server.activeCalls == 0 }
    #expect(wire.response(1) == nil)
    #expect(wire.notifications.contains { $0["params"]["progressToken"] == 1 })
    #expect(await fixture.xcode.calls.contains(["xcrun", "simctl", "terminate", "SIM-1", "com.example.app"]))
    #expect(try fixture.history().first?.phase == .cancelled)
}

@Test @MainActor func historyToolsPrintWhatTheCommandsPrint() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let none = try await fixture.call("last")
    #expect(none.isError)
    #expect(none.structured?["status"] == "not_found")
    #expect(await fixture.run(.build).status == 0)
    #expect(await fixture.run(.test).status == 0)

    let last = try await fixture.call("last", ["kind": "build"])
    #expect(!last.isError)
    #expect(last.text + "\n" == (await fixture.history(.last, ["--kind", "build", "--json"])).output)
    #expect(last.structured?["operation"] == "build")
    let id = try #require(last.structured?["id"].string)
    #expect(
        try await fixture.call("last", ["id": .string(" " + id.prefix(8) + " ")]).structured?["id"]
            == JSONValue.string(id))

    let activities = try await fixture.call("activities", ["limit": 1])
    #expect(activities.text + "\n" == (await fixture.history(.activities, ["--limit", "1", "--json"])).output)
    #expect(activities.structured?["activities"].array.map { $0["operation"] } == ["test"])
}

@Test @MainActor func schemesAndDestinationsListXcodesChoices() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    // Without a saved scheme, destinations needs one, and says which exist.
    let unsaved = try await fixture.call("destinations")
    #expect(unsaved.structured?["status"] == "usage_error")
    #expect(unsaved.structured?["schemes"] == ["App", "Other"])
    let other = try await fixture.call("destinations", ["scheme": "Other"])
    #expect(other.structured?["scheme"] == "Other")
    #expect(other.structured?["saved"] == JSONValue.null)

    try fixture.savePreferences(destination: "SIM-1")
    let schemes = try await fixture.call("schemes")
    #expect(!schemes.isError)
    #expect(schemes.structured?["schemes"] == ["App", "Other"])
    #expect(schemes.structured?["saved"] == "App")
    #expect(schemes.text + "\n" == (await fixture.discovery(.schemes, ["--json"])).output)

    let destinations = try await fixture.call("destinations")
    #expect(destinations.structured?["scheme"] == "App")
    #expect(destinations.structured?["saved"] == "SIM-1")
    #expect(destinations.structured?["destinations"].array.map { $0["id"] } == ["SIM-1", "MAC-1"])
    #expect(destinations.text + "\n" == (await fixture.discovery(.destinations, ["--json"])).output)

    // The lists the TUI shows while it starts are updated too.
    let store = ProjectStore(container: try fixture.container, stateRoot: fixture.state, cacheRoot: fixture.cache)
    #expect(DiscoveryCache(store: store).schemes() == ["App", "Other"])
    #expect(DiscoveryCache(store: store).destinations(scheme: "App")?.map(\.id) == ["SIM-1", "MAC-1"])
}

@Test @MainActor func discoveryCommandsPrintConciseLists() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    let schemes = await fixture.discovery(.schemes)
    #expect(schemes.status == 0)
    #expect(schemes.output == "* App\n  Other\n")
    let destinations = await fixture.discovery(.destinations)
    #expect(destinations.status == 0)
    #expect(destinations.output.contains("* iPhone 16 (18.4)  Simulator  SIM-1\n"))
    #expect(destinations.output.contains("  My Mac            Mac        MAC-1\n"))
    let missing = await fixture.discovery(.destinations, ["--scheme", "Missing"])
    #expect(missing.status == 2)
    #expect(missing.errors.contains("has no scheme named “Missing”"))
    let usage = await fixture.discovery(.schemes, ["--scheme", "App"])
    #expect(usage.status == 2)
    #expect(usage.errors.contains("Usage: lazyxcode schemes"))
    #expect(
        try DiscoveryCommand.parse(.destinations, ["--scheme=Other", "--json"]) == .init(scheme: "Other", json: true))
}

@Test @MainActor func activityCallsRunOneAtATime() async throws {
    let fixture = try CommandFixture()
    defer { fixture.remove() }
    try fixture.savePreferences(destination: "SIM-1")
    await fixture.xcode.keepAppRunning()
    let tools = MCPTools.all(fixture.mcpContext)
    let run = Task { try await fixture.call("run", tools: tools) }
    let deadline = Date().addingTimeInterval(60)
    while await !fixture.xcode.launched && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(await fixture.xcode.launched)

    let progress = Messages()
    let build = Task { try await fixture.call("build", progress: progress, tools: tools) }
    while progress.all.isEmpty && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(progress.all == ["Waiting for the build, run, or test that's running to finish"])
    // A call can be cancelled while it waits.
    let test = Task { try await fixture.call("test", tools: tools) }
    try await Task.sleep(for: .milliseconds(50))
    test.cancel()
    let cancelled = try await test.value
    #expect(cancelled.structured?["status"] == "cancelled")
    #expect(cancelled.structured?["exitCode"] == 130)
    #expect(try fixture.history().count == 1)

    run.cancel()
    #expect(try await run.value.structured?["status"] == "cancelled")
    let built = try await build.value
    #expect(built.structured?["status"] == "succeeded")
    #expect(progress.all.contains("Building App on iPhone 16 (18.4)"))
    #expect(try fixture.history().map(\.operation) == [.build, .run])
}

@Test func progressWaitsForTheRestOfASplitCharacter() {
    let text = Data("ok 🙂".utf8)
    #expect(MCPTools.ProgressTicker.completeUTF8Length(text) == text.count)
    for cut in 1...3 {
        #expect(MCPTools.ProgressTicker.completeUTF8Length(text.dropLast(cut)) == text.count - 4)
    }
    #expect(MCPTools.ProgressTicker.completeUTF8Length(Data()) == 0)
    let messages = Messages()
    let ticker = MCPTools.ProgressTicker(
        .run, progress: MCPServer.Progress(enabled: true) { message in messages.list.withLock { $0.append(message) } })
    ticker.console(text.dropLast(2))
    ticker.flush()
    ticker.console(text.suffix(2) + Data("\n\n".utf8))
    ticker.flush()
    // Blank output sends nothing.
    ticker.console(Data("\n".utf8))
    ticker.flush(final: true)
    #expect(messages.all == ["ok ", "🙂"])
}

@Test func consoleTailKeepsTheLastLines() throws {
    let tail = MCPTools.ConsoleTail()
    #expect(tail.lines() == nil)
    tail.append(Data("one\r\ntwo\n".utf8))
    #expect(tail.lines()?.lines == ["one", "two"])
    #expect(tail.lines()?.truncated == false)
    for number in 0..<MCPTools.ConsoleTail.maximumLines { tail.append(Data("line \(number)\n".utf8)) }
    let lines = try #require(tail.lines())
    #expect(lines.truncated)
    #expect(lines.lines.count == MCPTools.ConsoleTail.maximumLines)
    #expect(lines.lines.last == "line \(MCPTools.ConsoleTail.maximumLines - 1)")
}
