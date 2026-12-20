import Foundation
import LazyXcodeCore

extension WorkspaceModel {
    func debuggerAction(_ title: String, on destination: Destination?, action: @escaping @MainActor () -> Void)
        -> MenuItem
    {
        let unavailable = destination.map { !$0.isSimulator && !$0.isMac } ?? false
        return MenuItem(unavailable ? title + " (unavailable on physical devices)" : title) {
            self.closeMenu()
            if unavailable {
                self.status = XcodeClient.deviceDebuggingUnavailable
            } else {
                action()
            }
        }
    }

    func canDebug(_ run: BuildRecord) -> Bool {
        guard run.operation == .run else { return false }
        if run.phase == .running { return true }
        // Stopping a Mac run can leave its app open.
        guard run.error == MacAppLeftOpen.message, run.simulator.isMac, let product = run.product else { return false }
        return records.first(where: {
            $0.operation == .run && $0.simulator.isMac && $0.product == product
        })?.id == run.id && XcodeClient.appProcessRunning(product)
    }

    func debug(_ run: BuildRecord) {
        guard !isErasing(run.simulator) else { return }
        guard let product = run.product else {
            status = "No app for this run"
            return
        }
        load("Finding the running app...") {
            let pid = try await self.client.debugPID(product, on: run.simulator)
            try Task.checkCancellation()
            guard self.records.contains(where: { $0.id == run.id && self.canDebug($0) }) else {
                throw AppError("The app isn't running.")
            }
            try await self.attachDebugger(pid)
        }
    }

    func attachDebugger(_ pid: pid_t) async throws {
        guard !shuttingDown, !quitRequested else { throw CancellationError() }
        guard !editing, !debugging else { throw AppError("The terminal is already in use") }
        debugging = true
        defer {
            debugging = false
            if !shuttingDown {
                terminalSession?.reportResume()
                syncTerminalStatus(force: true)
            }
        }
        do {
            try await debuggerHandoff { try await self.client.runner.debug(pid: pid) }
            status = "LLDB exited"
        } catch {
            try Task.checkCancellation()
            status = error.localizedDescription
            showDetail("LLDB\n\n" + status)
            throw error
        }
    }
}
