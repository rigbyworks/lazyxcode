import Darwin
import Foundation

public struct SimulatorDeviceType: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
}

public struct SimulatorRuntime: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let deviceTypes: [SimulatorDeviceType]
}

public struct SimulatorInventory: Sendable {
    public let devices: [Destination]
    public let runtimes: [SimulatorRuntime]

    public static func parse(_ data: Data) throws -> Self {
        let document = try JSONValue.decode(data)
        guard case .array = document["runtimes"], case .object = document["devices"] else {
            throw AppError("Xcode returned an invalid simulator list")
        }
        let runtimeValues = document["runtimes"].array
        // Group runtimes by platform, newest version first, so iOS leads the picker.
        let runtimes = runtimeValues.filter { $0["isAvailable"].bool }.map { runtime in
            (details: runtimeDetails(runtime["identifier"].string, runtime), value: runtime)
        }.sorted { a, b in
            if a.details.platform != b.details.platform {
                return a.details.platform.localizedStandardCompare(b.details.platform) == .orderedAscending
            }
            let order = a.details.version.compare(b.details.version, options: .numeric)
            return order == .orderedSame ? a.value["name"].string < b.value["name"].string : order == .orderedDescending
        }.map(\.value).map { runtime in
            SimulatorRuntime(
                id: runtime["identifier"].string, name: runtime["name"].string,
                deviceTypes: runtime["supportedDeviceTypes"].array.compactMap { type in
                    guard !type["identifier"].string.isEmpty, !type["name"].string.isEmpty else { return nil }
                    return SimulatorDeviceType(id: type["identifier"].string, name: type["name"].string)
                }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
        }
        let devices = document["devices"].object.flatMap { runtimeID, values in
            let details = runtimeDetails(runtimeID, runtimeValues.first { $0["identifier"].string == runtimeID })
            return values.array.compactMap { value -> Destination? in
                guard !value["udid"].string.isEmpty else { return nil }
                var device = Destination(
                    id: value["udid"].string, name: value["name"].string, os: details.version,
                    platform: details.platform + " Simulator",
                    state: value["isAvailable"].bool ? value["state"].string : "Unavailable")
                device.deviceType = value["deviceTypeIdentifier"].string
                return device
            }
        }.sorted { ($0.platform, $0.name, $0.os, $0.id) < ($1.platform, $1.name, $1.os, $1.id) }
        return Self(devices: devices, runtimes: runtimes)
    }

    /// Devices can outlive their runtime, so fall back to the identifier,
    /// such as `com.apple.CoreSimulator.SimRuntime.iOS-17-0`.
    static func runtimeDetails(_ id: String, _ runtime: JSONValue?) -> (platform: String, version: String) {
        let words = runtime?["name"].string.split(separator: " ", maxSplits: 1).map(String.init) ?? []
        let parts = id.split(separator: ".").last?.split(separator: "-").map(String.init) ?? []
        let parsed = parts.count > 1 && parts.dropFirst().allSatisfy { Int($0) != nil }
        let platform = [
            words.first ?? "", runtime?["platform"].string ?? "", parsed ? parts[0] : "",
        ].first { !$0.isEmpty }
        let version = [
            runtime?["version"].string ?? "", words.count > 1 ? words[1] : "",
            parsed ? parts.dropFirst().joined(separator: ".") : "",
        ].first { !$0.isEmpty }
        return (platform ?? "Unknown", version ?? id)
    }
}

extension XcodeClient {
    public func simulatorInventory() async throws -> SimulatorInventory {
        try await SimulatorInventory.parse(runner.run("xcrun", ["simctl", "list", "--json"]))
    }

    public func physicalDevices() async throws -> [Destination] {
        // A file works with both older devicectl versions and versions supporting stdout JSON.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        try await runner.run("xcrun", ["devicectl", "list", "devices", "--json-output", file.path, "--timeout", "10"])
        return try Self.parsePhysicalDevices(Data(contentsOf: file))
    }

    public static func parsePhysicalDevices(_ data: Data) throws -> [Destination] {
        let document = try JSONValue.decode(data)
        guard case .array = document["result"]["devices"] else {
            throw AppError("Xcode returned an invalid device list")
        }
        return document["result"]["devices"].array.compactMap { device in
            let properties = device["properties"]
            let hardware = properties["hardware"] == .null ? device["hardwareProperties"] : properties["hardware"]
            // Xcode 27.3 replaces `reality` and `platform` with `fidelity` and `osPlatform`, and will remove the old ones.
            let fidelity = hardware["fidelity"].string
            guard (fidelity.isEmpty ? hardware["reality"].string : fidelity) != "simulated" else { return nil }
            let platform = hardware["osPlatform"].string
            let legacy = device["deviceProperties"]
            let name = properties["state"]["name"].string
            let version = properties["software"]["osVersionNumber"]["stringValue"].string
            let connection = properties["connection"]["state"].string
            let state = connection.isEmpty ? device["connectionProperties"]["tunnelState"].string : connection
            let id = hardware["udid"].string.isEmpty ? device["identifier"].string : hardware["udid"].string
            guard !id.isEmpty else { return nil }
            return Destination(
                id: id, name: name.isEmpty ? legacy["name"].string : name,
                os: version.isEmpty ? legacy["osVersionNumber"].string : version,
                platform: platform.isEmpty ? hardware["platform"].string : platform,
                state: state.isEmpty ? "Unknown" : state.capitalized, physical: true)
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    public func createSimulator(name: String, deviceType: SimulatorDeviceType, runtime: SimulatorRuntime) async throws
        -> String
    {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else {
            throw AppError("Enter a simulator name without control characters")
        }
        guard runtime.deviceTypes.contains(where: { $0.id == deviceType.id }) else {
            throw AppError("This device model does not support the selected runtime")
        }
        let data = try await runner.run("xcrun", ["simctl", "create", name, deviceType.id, runtime.id])
        let id = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard UUID(uuidString: id) != nil else {
            throw AppError("Xcode did not return a simulator identifier. Refresh Devices before trying again.")
        }
        return id
    }

    /// A CLI screenshot and an erase can run in different processes. Captures can share
    /// a simulator, but erasing needs exclusive access from before shutdown through erase.
    func simulatorLock(_ id: String, erasing: Bool, stateRoot: URL) throws -> FileHandle {
        let directory = stateRoot.appendingPathComponent("simulator-locks")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent(Store.shortHash(id.lowercased())).path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AppError("Could not open simulator lock: \(String(cString: strerror(errno)))") }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, (erasing ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            let error = errno
            guard error == EWOULDBLOCK else {
                throw AppError("Could not lock the simulator: \(String(cString: strerror(error)))")
            }
            throw AppError(
                erasing
                    ? "A screen capture or erase is in progress on this simulator"
                    : "Wait for the simulator to finish erasing")
        }
        return lock
    }

    /// Shuts the simulator down if it is running, then erases all its content and settings.
    public func eraseSimulator(_ id: String, stateRoot: URL = Store.stateRoot) async throws {
        let lock = try simulatorLock(id, erasing: true, stateRoot: stateRoot)
        defer { try? lock.close() }
        do { try await runner.run("xcrun", ["simctl", "shutdown", id]) } catch {
            if !error.localizedDescription.contains("current state: Shutdown") { throw error }
        }
        try await runner.run("xcrun", ["simctl", "erase", id])
    }
}
