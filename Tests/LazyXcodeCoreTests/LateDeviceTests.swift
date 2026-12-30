import Foundation
import Testing

@testable import LazyXcodeCore

/// Stands in for Xcode leaving physical devices out of `-showdestinations`, but listing them in the error for a
/// destination it waited for and didn't find.
private actor LateDeviceRunner: CommandRunning {
    let listed: String
    let afterWaiting: String
    let connection: String
    let cancelsWait: Bool
    private(set) var waits: [[String]] = []

    init(listed: String, afterWaiting: String = "", connection: String = "connected", cancelsWait: Bool = false) {
        self.listed = listed
        self.afterWaiting = afterWaiting
        self.connection = connection
        self.cancelsWait = cancelsWait
    }

    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        if arguments.first == "devicectl", let index = arguments.firstIndex(of: "--json-output") {
            let json = """
                {"result":{"devices":[{"hardwareProperties":{"udid":"PHONE","platform":"iOS","reality":"physical"},\
                "deviceProperties":{"name":"Phone"},"connectionProperties":{"tunnelState":"\(connection)"}}]}}
                """
            try Data(json.utf8).write(to: URL(fileURLWithPath: arguments[index + 1]))
            return Data()
        }
        if executable == "xcrun" {
            return Data(#"{"devices":{"iOS":[{"udid":"SIM","isAvailable":true,"state":"Shutdown"}]}}"#.utf8)
        }
        if arguments.contains("-showdestinations") { return Data(listed.utf8) }
        waits.append(arguments)
        if let index = arguments.firstIndex(of: "-resultBundlePath") {
            try FileManager.default.createDirectory(atPath: arguments[index + 1], withIntermediateDirectories: false)
        }
        if cancelsWait { throw CancellationError() }
        output?(Data(afterWaiting.utf8))
        throw AppError("xcodebuild exited 64:\n…")
    }

    static let simulator = "{ platform:iOS Simulator, id:SIM, OS:27.3, name:iPhone }"
    static let anyDevice =
        "{ platform:iOS, id:dvtdevice-DVTiPhonePlaceholder-iphoneos:placeholder, name:Any iOS Device }"
    static let phone = "{ platform:iOS, arch:arm64, id:PHONE, name:Phone }"
    static let mac = "{ platform:macOS, arch:arm64, id:MAC, name:My Mac }"

    static func list(_ compatible: [String], incompatible: [String] = []) -> String {
        (["Destinations compatible with the \"App\" scheme:"] + compatible
            + ["Destinations incompatible with the \"App\" scheme:"] + incompatible).joined(separator: "\n")
    }

    func destinations() async throws -> [String] {
        try await XcodeClient(runner: self).destinations(
            Container(kind: .project, name: "App", path: "/App"), scheme: "App"
        ).map(\.id)
    }
}

@Test func connectedDeviceXcodeLeftOutIsFoundByWaiting() async throws {
    let runner = LateDeviceRunner(
        listed: LateDeviceRunner.list([LateDeviceRunner.anyDevice, LateDeviceRunner.simulator]),
        afterWaiting: "xcodebuild: error: Unable to find a device matching the provided destination specifier:\n"
            + LateDeviceRunner.list([LateDeviceRunner.phone, LateDeviceRunner.anyDevice, LateDeviceRunner.simulator]))
    #expect(try await runner.destinations() == ["PHONE", "SIM"])
    let wait = try #require(await runner.waits.first)
    #expect(wait.contains("-destination-timeout") && !wait.contains("build"))
    let bundle = try #require(wait.firstIndex(of: "-resultBundlePath"))
    #expect(!FileManager.default.fileExists(atPath: wait[bundle + 1]))
    #expect(await runner.waits.count == 1)
}

@Test func deviceXcodeFindsIncompatibleIsNotOffered() async throws {
    let runner = LateDeviceRunner(
        listed: LateDeviceRunner.list([LateDeviceRunner.anyDevice, LateDeviceRunner.simulator]),
        afterWaiting: LateDeviceRunner.list(
            [LateDeviceRunner.anyDevice, LateDeviceRunner.simulator], incompatible: [LateDeviceRunner.phone]))
    #expect(try await runner.destinations() == ["SIM"])
    #expect(await runner.waits.count == 1)
}

@Test(arguments: [
    (LateDeviceRunner.list([LateDeviceRunner.phone, LateDeviceRunner.anyDevice]), "connected", ["PHONE"]),
    (LateDeviceRunner.list([LateDeviceRunner.anyDevice], incompatible: [LateDeviceRunner.phone]), "connected", []),
    (LateDeviceRunner.list([LateDeviceRunner.anyDevice, LateDeviceRunner.simulator]), "unavailable", ["SIM"]),
    (LateDeviceRunner.list([LateDeviceRunner.mac]), "connected", ["MAC"]),
])
func xcodeIsNotAskedToWaitWithoutAMissingDevice(listed: String, connection: String, expected: [String]) async throws {
    let runner = LateDeviceRunner(listed: listed, connection: connection)
    #expect(try await runner.destinations() == expected)
    #expect(await runner.waits.isEmpty)
}

@Test func failedWaitKeepsTheDestinationsXcodeListed() async throws {
    let runner = LateDeviceRunner(
        listed: LateDeviceRunner.list([LateDeviceRunner.anyDevice, LateDeviceRunner.simulator]))
    #expect(try await runner.destinations() == ["SIM"])
}

@Test func cancelledWaitIsNotReportedAsAMissingDevice() async throws {
    let runner = LateDeviceRunner(
        listed: LateDeviceRunner.list([LateDeviceRunner.anyDevice, LateDeviceRunner.simulator]), cancelsWait: true)
    await #expect(throws: CancellationError.self) { try await runner.destinations() }
}
