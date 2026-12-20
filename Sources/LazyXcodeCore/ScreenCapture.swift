import Foundation

public struct ScreenCapture: Sendable {
    public let file: URL
    public let warning: String?

    public static func directory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let path = environment["LAZYXCODE_CAPTURE_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        return Store.root("XDG_STATE_HOME", fallback: ".local/state", environment: environment)
            .appendingPathComponent("captures")
    }
}

extension XcodeClient {
    /// A stop stream requests a video. Without one, take a single screenshot.
    public func capture(
        _ device: Destination, clean: Bool, directory: URL = ScreenCapture.directory(),
        stateRoot: URL = Store.stateRoot, until stop: AsyncStream<Void>? = nil,
        started: @escaping @Sendable () async -> Void = {}
    ) async throws -> ScreenCapture {
        guard !device.isMac else { throw AppError("Choose a booted simulator or connected device to capture.") }
        let simulator = device.isSimulator ? try simulatorLock(device.id, erasing: false, stateRoot: stateRoot) : nil
        defer { try? simulator?.close() }
        // The target picker can predate a run that booted this simulator.
        if device.isSimulator { try await requireBooted(device) }
        let video = stop != nil
        let stamp = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
        let name = "\(video ? "Recording" : "Screenshot")-\(stamp)-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(name).appendingPathExtension(video ? "mp4" : "png")
        let arguments =
            device.isSimulator
            ? ["simctl", "io", device.id, video ? "recordVideo" : "screenshot", file.path]
            : [
                "devicectl", "device", "capture", video ? "screen-record" : "screenshot",
                "--device", device.id, "--destination", file.path,
            ]

        try Task.checkCancellation()
        // Overrides are device-wide. Another CLI or window must not clear ours mid-recording.
        var lease: SlotLease?
        defer { lease?.release() }
        if clean {
            let lock = stateRoot.appendingPathComponent("status-bars/" + Store.shortHash(device.id.lowercased()))
            lease = try SlotLease.acquire(lock, recordsUse: false)
            guard lease != nil else { throw AppError("A clean capture is already in progress on \(device.name).") }
            // Let the override finish even on cancellation so we know whether to clear it.
            _ = try await Task { try await runner.run("xcrun", device.statusBar(override: true)) }.value
        }
        var failure: (any Error)?
        do {
            try Task.checkCancellation()
            if let stop {
                // simctl confirms the first frame on stderr. devicectl has no such contract.
                try await runner.record(
                    "xcrun", arguments, readyMessage: device.isSimulator ? "Recording started" : nil,
                    until: stop, started: started)
            } else {
                try await runner.run("xcrun", arguments)
            }
            guard (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 else {
                throw AppError("Xcode didn't save a capture at \(file.path)")
            }
        } catch {
            failure = error
        }
        var warning: String?
        if clean {
            do {
                _ = try await Task { try await runner.run("xcrun", device.statusBar(override: false)) }.value
            } catch {
                warning = "Could not clear the status bar on \(device.name): \(error.localizedDescription)"
            }
        }
        if let failure {
            if let warning { throw AppError("\(failure.localizedDescription)\n\(warning)") }
            throw failure
        }
        return ScreenCapture(file: file, warning: warning)
    }
}

extension Destination {
    fileprivate func statusBar(override: Bool) -> [String] {
        if isSimulator {
            let base = ["simctl", "status_bar", id]
            return override
                ? base + [
                    "override", "--time", "9:41", "--batteryState", "charged", "--batteryLevel", "100",
                    "--dataNetwork", "wifi", "--wifiMode", "active", "--wifiBars", "3",
                    "--cellularMode", "active", "--cellularBars", "4",
                ] : base + ["clear"]
        }
        let base = ["devicectl", "device", "simulate", "statusBar", override ? "override" : "clear", "--device", id]
        return override
            ? base + [
                "--time", "9:41", "--battery-state", "charged", "--battery-level", "100",
                "--data-network", "wifi", "--wifi-mode", "active", "--wifi-strength", "3",
                "--cellular-mode", "active", "--cellular-strength", "5",
            ] : base
    }
}
