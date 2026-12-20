import Foundation
import LazyXcodeCore
import Testing

@Test(arguments: [LazyXcodeCore.Operation.build, .run, .test, .discoverTests])
func sanitizerArguments(operation: LazyXcodeCore.Operation) {
    var record = BuildRecord(
        container: Container(kind: .project, name: "App", path: "/App.xcodeproj"), scheme: "App",
        destination: Destination(id: "mac", name: "Mac", platform: "macOS"), operation: operation,
        derivedData: "/cache", logPath: "/log")
    let client = XcodeClient()
    let plain = client.arguments(for: record)
    #expect(!plain.contains { $0.contains("Sanitizer") })
    for mode in [Sanitizers.Mode.address, .thread] {
        record.sanitizers = Sanitizers(mode: mode, undefinedBehavior: true)
        let flag = mode == .address ? "-enableAddressSanitizer" : "-enableThreadSanitizer"
        var expected = plain
        expected.insert(
            contentsOf: [flag, "YES", "-enableUndefinedBehaviorSanitizer", "YES"],
            at: expected.firstIndex(of: "-showBuildTimingSummary")! + 1)
        #expect(client.arguments(for: record) == expected)
    }
}

@Test func sanitizerConsoleReportsGainLocationsWithoutLosingTheRawConsole() throws {
    var output = BuildOutput()
    output.append(Data("[lazyxcode] App console\nLogging AddressSanitizer: off\n==42==ERROR: AddressSani".utf8))
    output.append(Data("tizer: heap-use-after-free on address 0x123\n".utf8))
    #expect(output.diagnostics.count == 1)
    output.append(
        Data(
            """
            READ of size 4
                #0 0x1000 in memcpy /build/compiler-rt/lib/asan/asan.cpp:12
                #1 0x2000 in read /My App/Buffer.m:19:5
                #2 0x3000 in main /My App/Main.m:3
            SUMMARY: AddressSanitizer: heap-use-after-free /My App/Buffer.m:19:5 in read

            """.utf8))
    let diagnostic = try #require(output.diagnostics.first)
    #expect(output.diagnostics.count == 1)
    #expect(diagnostic.location == CodeLocation(file: "/My App/Buffer.m", line: 19, column: 5))
    #expect(diagnostic.severity == "error")
    #expect(output.text().contains("Buffer.m:19:5 — AddressSanitizer: heap-use-after-free"))
    #expect(output.text().contains("==42==ERROR: AddressSanitizer:"))
}

@Test func sanitizerTestReportsUseSummaryAndInlineLocations() {
    var output = BuildOutput()
    output.append(
        Data(
            """
            [lazyxcode] testing
            WARNING: ThreadSanitizer: data race (pid=42)
              Write of size 8
            SUMMARY: ThreadSanitizer: data race Model.swift:87 in update
            Sources/Counter.c:29:4: runtime error: signed integer overflow
            SUMMARY: UndefinedBehaviorSanitizer: undefined-behavior Sources/Counter.c:29:4
            /src/App.swift:42: warning: unrelated warning

            """.utf8))
    #expect(output.diagnostics.dropFirst().first?.file == "Sources/Counter.c")
    #expect(
        output.diagnostics.map(\.summary) == [
            "warning: Model.swift:87 — ThreadSanitizer: data race (pid=42)",
            "error: Counter.c:29:4 — UndefinedBehaviorSanitizer: signed integer overflow",
            "warning: App.swift:42 — unrelated warning",
        ])
}
