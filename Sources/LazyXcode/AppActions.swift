import Foundation
import LazyXcodeCore

/// Actions on the selected scheme's app that reuse what lazyxcode already built, and erasing a simulator, to get
/// back to a clean state without a rebuild.
extension WorkspaceModel {
    func openAppActions() {
        guard !shuttingDown, !cloudMode, manager != nil else { return }
        guard !waitingForBuildChoices else {
            status = "Wait for project discovery to finish"
            return
        }
        guard let destination, !scheme.isEmpty else {
            status = "Choose a scheme and destination first"
            return
        }
        var items = [
            MenuItem("Relaunch without building") {
                self.closeMenu()
                self.rerun(.relaunch)
            }
        ]
        if !destination.isMac {
            items += [
                MenuItem("Reinstall without building: uninstall, install, launch") {
                    self.closeMenu()
                    self.rerun(.reinstall)
                },
                MenuItem("Uninstall") {
                    self.closeMenu()
                    self.uninstallApp()
                },
            ]
        }
        if destination.isSimulator {
            items += [
                MenuItem("Show and copy app data folder") {
                    self.closeMenu()
                    self.showAppDataFolder()
                },
                MenuItem("Erase simulator...") { self.requestErase(destination) },
            ]
        }
        showMenu("\(scheme) on \(destination.label)", items)
        menu?.searchable = false
    }

    /// Relaunches or reinstalls the last app built for the selected scheme and destination, as a run that skips the
    /// build.
    func rerun(_ kind: Reuse) {
        guard !shuttingDown, !cloudMode, let manager, let destination, !scheme.isEmpty else { return }
        guard !isErasing(destination) else { return }
        let container = container
        let scheme = scheme
        // The app built in the configuration a run would use.
        let configuration = buildConfiguration(for: .run)
        let token = generation
        load("Finding the last build of \(scheme)...") {
            guard
                let app = await manager.lastBuiltApp(
                    scheme: scheme, configuration: configuration, destination: destination),
                FileManager.default.fileExists(atPath: app.product.appPath)
            else {
                throw BuildManager.buildRequired(scheme: scheme, configuration: configuration, destination: destination)
            }
            try Task.checkCancellation()
            guard token == self.generation, !self.isErasing(destination) else { return }
            let id = try await manager.start(
                container: container, scheme: scheme, configuration: configuration, destination: destination,
                operation: .run, reusing: (app, kind))
            guard token == self.generation else { return }
            self.selectedRecordID = id
            self.resetOutput()
            self.pane = 2
            self.status = "Started \(kind.rawValue)"
            self.syncTerminalStatus()
        }
    }

    func uninstallApp() {
        guard !shuttingDown, !cloudMode, let manager, let destination, !destination.isMac, !scheme.isEmpty else {
            return
        }
        guard !isErasing(destination) else { return }
        let scheme = scheme
        load("Uninstalling \(scheme) from \(destination.name)...") {
            try await self.stopRuns(of: scheme, on: destination, in: manager)
            let bundleID = try await self.bundleID(scheme: scheme, destination: destination, manager: manager)
            if destination.isSimulator { try await self.client.boot(destination) }
            try await self.client.uninstall(bundleID, from: destination)
            try Task.checkCancellation()
            self.status = "Uninstalled \(bundleID) from \(destination.name)"
        }
    }

    func showAppDataFolder() {
        guard !shuttingDown, !cloudMode, let manager, let destination, destination.isSimulator, !scheme.isEmpty
        else { return }
        guard !isErasing(destination) else { return }
        let scheme = scheme
        load("Finding the app data folder of \(scheme)...") {
            let bundleID = try await self.bundleID(scheme: scheme, destination: destination, manager: manager)
            try await self.client.boot(destination)
            let path = try await self.client.appDataFolder(bundleID, on: destination)
            try Task.checkCancellation()
            let copied = self.copyToClipboard(path)
            self.showDetail(
                "App data folder of \(bundleID) on \(destination.label)\n\n\(path)\n\n"
                    + (copied ? "Copied to the clipboard." : "Could not copy it to the clipboard."))
            self.status = copied ? "Copied \(path)" : "Copy failed"
        }
    }

    /// Asks before erasing, unless an activity is using the simulator, which can't be erased then.
    func requestErase(_ device: Destination) {
        guard !shuttingDown, !cloudMode, device.isSimulator else { return }
        guard let blocked = eraseBlocker(device) else {
            showMenu(
                "Erase \(device.name)?",
                [
                    MenuItem("Keep \(device.name)") { self.closeMenu() },
                    MenuItem("Shut down and erase all content and settings") {
                        self.closeMenu()
                        self.erase(device)
                    },
                ],
                promptKind: .permission,
                promptMessage: "Erase all content and settings of \(device.name)?")
            menu?.searchable = false
            return
        }
        closeMenu()
        report(blocked)
    }

    /// Erasing runs on its own, so opening a menu or starting another action doesn't stop it halfway.
    private func erase(_ device: Destination) {
        if let blocked = eraseBlocker(device) {
            report(blocked)
            return
        }
        report("Erasing \(device.name)...")
        let task = Task {
            defer {
                erasing = nil
                markErasing()
            }
            do {
                try await client.eraseSimulator(device.id, stateRoot: preferencesRoot)
                report("Erased \(device.name)")
            } catch { report("Could not erase \(device.name): \(error.localizedDescription)") }
            if showingDevices && !shuttingDown { refreshDevices(force: true, note: deviceStatus) }
        }
        erasing = (device, task)
        markErasing()
    }

    /// Makes every project's activities, including those the command line and MCP start in this window, refuse the
    /// simulator being erased.
    func markErasing() {
        for manager in managers.values + [manager].compactMap({ $0 }) {
            manager.unavailable = erasing.map { [$0.device.id: "Wait for \($0.device.name) to finish erasing"] } ?? [:]
        }
    }

    /// Why the simulator can't be erased now, if it can't.
    func eraseBlocker(_ device: Destination) -> String? {
        if let erasing { return "Wait for \(erasing.device.name) to finish erasing" }
        if capturing?.device.id == device.id {
            return "Can't erase \(device.name) while a screen capture is in progress"
        }
        let records = managers.values.flatMap(\.records) + (manager?.records ?? [])
        if let record = records.first(where: { $0.simulator.id == device.id && $0.phase.active }) {
            return "Can't erase \(device.name) while the \(record.operationLabel.lowercased()) of \(record.scheme) "
                + "is using it. Stop it with x first."
        }
        // A build or run that is being started may use it next.
        if !queuedRequests.isEmpty || loading { return "Can't erase \(device.name) while an action is starting" }
        return nil
    }

    /// Reports that `destination` is being erased, so nothing should use it yet.
    func isErasing(_ destination: Destination) -> Bool {
        guard let erasing, erasing.device.id == destination.id else { return false }
        report("Wait for \(destination.name) to finish erasing")
        return true
    }

    /// Shows a message in the Devices window when it is open, as well as in the status line.
    private func report(_ message: String) {
        status = message
        if showingDevices { deviceStatus = message }
    }

    /// The bundle ID of the last app built for the scheme in the configuration a run would use, or else the one in the
    /// scheme's build settings for it.
    private func bundleID(scheme: String, destination: Destination, manager: BuildManager) async throws -> String {
        let configuration = buildConfiguration(for: .run)
        if let app = await manager.lastBuiltApp(scheme: scheme, configuration: configuration, destination: destination)
        {
            return app.product.bundleID
        }
        try Task.checkCancellation()
        return try await client.appBundleID(
            manager.store.container, scheme: scheme, configuration: configuration, destination: destination)
    }

    /// Stops this process's runs of the app before it is uninstalled, so they end as stopped rather than crashed.
    /// Refuses while the scheme is still building or installing for the destination.
    private func stopRuns(of scheme: String, on destination: Destination, in manager: BuildManager) async throws {
        let active = manager.records.filter {
            $0.scheme == scheme && $0.simulator.id == destination.id && $0.phase.active
        }
        if let busy = active.first(where: { $0.phase != .running }) {
            throw AppError("Wait for the \(busy.operationLabel.lowercased()) of \(scheme) to finish, or stop it with x")
        }
        for record in active { manager.cancel(record.id) }
        for record in active { await manager.wait(record.id) }
        try Task.checkCancellation()
    }
}
