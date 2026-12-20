import Darwin
import Foundation

extension CommandRunner {
    public func launchSuspended(_ executable: String, options: LaunchOptions, output: URL) throws -> pid_t {
        let environment = Self.childEnvironment().merging(options.environment) { _, value in value }
        let pid = try Self.spawn(
            [executable] + options.arguments, name: executable, environment: environment, terminal: false,
            suspendedOutput: output)
        // Reap the app even if the user stops recording its output.
        Task { _ = await Self.wait(pid) }
        return pid
    }

    public func debug(pid: pid_t) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let errorFile = directory.appendingPathComponent("error")
        var environment = Self.childEnvironment()
        environment["LAZYXCODE_LLDB_ERROR"] = errorFile.path
        try Task.checkCancellation()
        // Interrupted LLDB can leave its line editor's control keys disabled. Restore the cooked
        // settings before SwiftTUI saves them again for the next handoff or exit.
        var settings = termios()
        let saved = tcgetattr(STDIN_FILENO, &settings) == 0
        defer {
            if saved { tcsetattr(STDIN_FILENO, TCSANOW, &settings) }
        }
        let child = try Self.spawn(
            Self.debuggerCommand(pid: pid), name: "LLDB", environment: environment, terminal: true)
        let status = await Self.wait(child, terminateOnCancel: true)
        try Task.checkCancellation()
        if let message = try? String(contentsOf: errorFile, encoding: .utf8) {
            throw AppError(message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard status == 0 else { throw AppError("LLDB exited with status \(status)") }
    }

    /// LLDB normally drops into an unattached prompt on failure. Run the attach through its command interpreter
    /// so we can keep the diagnostic for the restored UI. A top-level quit ends the driver, unlike a nested quit.
    static func debuggerCommand(pid: pid_t) -> [String] {
        let attach = [
            "import os, pathlib",
            "result = lldb.SBCommandReturnObject()",
            "_ = lldb.debugger.GetCommandInterpreter().HandleCommand('process attach --pid \(pid)', result)",
            "error_path = os.environ.pop('LAZYXCODE_LLDB_ERROR')",
            "_ = result.Succeeded() or pathlib.Path(error_path).write_text(result.GetError() or 'LLDB attach failed')",
            "lldb.debugger.HandleCommand('command alias lazyxcode-result ' + ('process status' if result.Succeeded() else 'quit 1'))",
        ].joined(separator: "; ")
        return [
            "/usr/bin/xcrun", "lldb", "-Q", "-o", "script " + attach,
            "-o", "lazyxcode-result", "-o", "command unalias lazyxcode-result",
        ]
    }
}

extension XcodeClient {
    public static let deviceDebuggingUnavailable = "LLDB debugging isn't supported on physical devices yet."

    private static func debugExecutable(_ path: String) throws -> String {
        let app = URL(fileURLWithPath: path)
        guard path.hasPrefix("/"), path.hasSuffix(".app"),
            let executable = macExecutable(path) ?? bundleExecutable(app),
            Store.contains(URL(fileURLWithPath: executable), in: app)
        else { throw AppError("Could not locate the app's executable") }
        return resolvedPath(executable)
    }

    /// Resolve the executable in the selected installation, excluding helpers and copies in other simulators.
    /// Never take a PID from the app's own console, or use the lazyxcode PID in the activity history.
    public func debugPID(_ product: Product, on destination: Destination) async throws -> pid_t {
        let path: String
        if destination.isSimulator {
            let data = try await runner.run(
                "xcrun", ["simctl", "get_app_container", destination.id, product.bundleID, "app"])
            path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if destination.isMac {
            path = product.appPath
        } else {
            throw AppError(Self.deviceDebuggingUnavailable)
        }
        let matches = RunningProcesses.inside(path, executable: try Self.debugExecutable(path))
        guard matches.count == 1, let pid = matches.first else {
            throw AppError(matches.isEmpty ? "The app isn't running." : "More than one copy of the app is running.")
        }
        return pid
    }

    /// Complete the short launch command even if cancelled. Losing its PID would strand a paused app.
    private func launchPausedSimulator(
        _ product: Product, on destination: Destination, options: LaunchOptions, file: URL
    ) async throws -> pid_t {
        try Task.checkCancellation()
        return try await Task {
            let data = try await runner.run(
                "xcrun",
                [
                    "simctl", "launch", "--wait-for-debugger", "--terminate-running-process",
                    "--stdout=\(file.path)", "--stderr=\(file.path)", destination.id, product.bundleID,
                ] + options.arguments, environment: options.simulatorEnvironment, output: nil)
            let prefix = product.bundleID + ": "
            for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                if line.hasPrefix(prefix), let pid = pid_t(line.dropFirst(prefix.count)), pid > 0 { return pid }
            }
            return try await debugPID(product, on: destination)
        }.value
    }

    /// While the debugger owns the terminal the app can still write to the console. Redirect to a file so
    /// simctl returns its launch PID immediately and the activity can follow output after detach.
    func launchPaused(
        _ product: Product, on destination: Destination, log: ActivityLog, options: LaunchOptions,
        debugger: @MainActor @Sendable (pid_t) async throws -> Void
    ) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw AppError("Could not create a file for the app's output") }
        defer { try? FileManager.default.removeItem(at: file) }
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        @Sendable func drain() {
            while let data = try? reader.read(upToCount: 65536), !data.isEmpty { log.append(data) }
        }
        defer { drain() }

        let pid: pid_t
        if destination.isSimulator {
            pid = try await launchPausedSimulator(product, on: destination, options: options, file: file)
        } else if destination.isMac {
            let executable = try Self.debugExecutable(product.appPath)
            await Self.quit(product.appPath)
            try Task.checkCancellation()
            pid = try runner.launchSuspended(executable, options: options, output: file)
        } else {
            throw AppError(Self.deviceDebuggingUnavailable)
        }
        let launched = Date()
        // Keep logs --follow live while LLDB has the terminal.
        let recording = Task {
            while !Task.isCancelled {
                drain()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        do {
            do {
                try Task.checkCancellation()
                try await debugger(pid)
            } catch {
                recording.cancel()
                await recording.value
                // Don't strand a suspended launch if LLDB couldn't attach.
                if Store.isRunning(pid, startedBy: launched) { kill(pid, SIGCONT) }
                throw error
            }
            recording.cancel()
            await recording.value
            while Store.isRunning(pid, startedBy: launched) {
                try await Task.sleep(for: .milliseconds(200))
                drain()
            }
        } catch is CancellationError {
            if Store.isRunning(pid, startedBy: launched) {
                if destination.isMac { throw MacAppLeftOpen() }
                await Task { try? await terminate(product, on: destination) }.value
            }
            throw CancellationError()
        }
    }
}
