import Foundation
import LazyXcodeCore

/// A one-line text form, such as the URL to open on a simulator.
struct TextPrompt {
    let id = UUID()
    let title: String
    let detail: String
    let label: String
    var text = ""
    var error: String?
    /// Returns an error to show under the field, or nil once the value is accepted.
    let submit: @MainActor (String) -> String?
}

extension WorkspaceModel {
    private static let simulatorActionNames = ["Open URL", "Send push", "Permissions", "Location", "Appearance"]

    /// Actions for a booted simulator, in the Devices window's Enter menu and, prefixed, in the `:` menu.
    func simulatorActionItems(_ simulator: Destination, prefix: String = "") -> [MenuItem] {
        let actions: [@MainActor () -> Void] = [
            { self.openURLMenu(simulator) },
            { self.pushMenu(simulator) },
            { self.permissionsMenu(simulator) },
            { self.locationMenu(simulator) },
            { self.appearanceMenu(simulator) },
        ]
        return zip(Self.simulatorActionNames, actions).map { name, action in
            MenuItem(prefix + name + "...", action: action)
        }
    }

    /// The `:` menu's simulator actions, which act on the build target. Without a simulator target they stay listed
    /// and explain what to choose.
    func targetSimulatorItems() -> [MenuItem] {
        if let destination, destination.isSimulator {
            return simulatorActionItems(destination, prefix: "Simulator: ")
        }
        let reason = destination.map { "\($0.name) isn't a simulator" } ?? "No simulator is selected"
        return Self.simulatorActionNames.map { name in
            MenuItem("Simulator: \(name) (choose a simulator target)") {
                self.closeMenu()
                self.status = "\(reason). Choose a simulator as the target, or use one from Devices (d)."
            }
        }
    }

    func promptText(
        _ title: String, detail: String, label: String, text: String = "", error: String? = nil,
        submit: @escaping @MainActor (String) -> String?
    ) {
        closeMenu()
        textPrompt = TextPrompt(title: title, detail: detail, label: label, text: text, error: error, submit: submit)
    }

    func submitTextPrompt() {
        guard let prompt = textPrompt else { return }
        let error = prompt.submit(prompt.text)
        // A form's submit can open its next step, which stays open.
        guard textPrompt?.id == prompt.id else { return }
        if let error { textPrompt?.error = error } else { textPrompt = nil }
    }

    private func reportSimulatorResult(_ message: String) {
        status = message
        if showingDevices { deviceStatus = message }
    }

    /// Checks that the simulator is booted and, when `needsApp`, that the scheme's app is installed, then runs `body`
    /// with the app's bundle identifier. `body` returns the message to show.
    private func runSimulatorAction(
        _ title: String, on simulator: Destination, needsApp: Bool = false,
        _ body: @escaping @MainActor (_ bundleID: String) async throws -> String
    ) {
        guard !isErasing(simulator) else { return }
        load(title) {
            try await self.client.requireBooted(simulator)
            var bundleID = ""
            if needsApp {
                bundleID = try await self.appBundleID(on: simulator)
                try await self.client.requireInstalled(bundleID, on: simulator)
            }
            try Task.checkCancellation()
            let message = try await body(bundleID)
            try Task.checkCancellation()
            self.reportSimulatorResult(message)
        }
    }

    /// The selected scheme's app on `simulator`: from the scheme's latest run there, or else from the build settings
    /// for that simulator. A run on another destination may have built an app with another bundle identifier.
    func appBundleID(on simulator: Destination) async throws -> String {
        guard !scheme.isEmpty else { throw AppError("Choose a scheme first, so lazyxcode knows which app to use") }
        // The app of the configuration that a run would use, since each configuration builds its own.
        let configuration = buildConfiguration(for: .run)
        if let product = records.first(where: {
            $0.container == container && $0.scheme == scheme && $0.configuration == configuration
                && $0.simulator.id == simulator.id && $0.product != nil
        })?.product {
            return product.bundleID
        }
        return try await client.appBundleID(
            container, scheme: scheme, configuration: configuration, destination: simulator)
    }

    // MARK: Open URL

    func openURLMenu(_ simulator: Destination) {
        let recent = preferences.recentURLs[container.path] ?? []
        let enter = MenuItem("Enter a URL...") {
            self.promptText(
                "Open URL", detail: "On \(simulator.name) · such as myapp://item/42 or https://example.com",
                label: "URL"
            ) { text in
                guard let url = SimulatorURL.parse(text) else { return "Enter a URL with a scheme, such as myapp://" }
                self.openURL(url, on: simulator)
                return nil
            }
        }
        showMenu(
            "Open URL · \(simulator.name)",
            [enter]
                + recent.map { url in
                    MenuItem(url, id: "recent:" + url) {
                        self.closeMenu()
                        self.openURL(url, on: simulator)
                    }
                }, nested: true)
    }

    func openURL(_ url: String, on simulator: Destination) {
        preferences.recentURLs[container.path] = RecentValues.adding(
            url, to: preferences.recentURLs[container.path] ?? [])
        savePreferences()
        runSimulatorAction("Opening \(url) on \(simulator.name)...", on: simulator) { _ in
            try await self.client.openURL(url, on: simulator)
            return "Opened \(url) on \(simulator.name)"
        }
    }

    // MARK: Send push

    func pushMenu(_ simulator: Destination) {
        let directory = projectDirectory
        load("Finding push payloads...") {
            let files = await Task.detached(priority: .userInitiated) { PushPayloads.find(in: directory) }.value
            try Task.checkCancellation()
            let enter = MenuItem("Enter a payload file path...") {
                self.promptText(
                    "Send push", detail: "To \(simulator.name) · an .apns or .json payload with an aps key",
                    label: "File"
                ) { text in
                    let path = (text.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
                    guard !path.isEmpty else { return "Enter the path of a payload file" }
                    let file = path.hasPrefix("/") ? path : directory.appendingPathComponent(path).path
                    guard FileManager.default.fileExists(atPath: file) else { return "No file at \(file)" }
                    self.sendPush(file, on: simulator)
                    return nil
                }
            }
            self.showMenu(
                "Send push · \(simulator.name)",
                [enter]
                    + files.map { file in
                        MenuItem(file, id: "file:" + file) {
                            self.closeMenu()
                            self.sendPush(directory.appendingPathComponent(file).path, on: simulator)
                        }
                    }, nested: true)
            self.reportSimulatorResult(
                files.isEmpty
                    ? "No .apns or push .json files found in \(directory.lastPathComponent). Enter a path instead."
                    : "\(files.count) push payload \(files.count == 1 ? "file" : "files") in \(directory.lastPathComponent)"
            )
        }
    }

    func sendPush(_ file: String, on simulator: Destination) {
        let name = URL(fileURLWithPath: file).lastPathComponent
        runSimulatorAction("Sending \(name) to \(simulator.name)...", on: simulator, needsApp: true) { bundleID in
            try await self.client.sendPush(file, bundleID: bundleID, to: simulator)
            return "Sent \(name) to \(bundleID) on \(simulator.name)"
        }
    }

    // MARK: Permissions

    func permissionsMenu(_ simulator: Destination) {
        showMenu(
            "Permissions · \(simulator.name)",
            PrivacyService.all.map { service in
                MenuItem(service.name, id: service.id) { self.privacyActionMenu(service, on: simulator) }
            }
                + PrivacyService.unsupported.map { service in
                    MenuItem("\(service.name) (not supported by simctl)") {
                        self.closeMenu()
                        self.reportSimulatorResult(service.reason)
                    }
                }, nested: true)
    }

    private func privacyActionMenu(_ service: PrivacyService, on simulator: Destination) {
        let titles: [PrivacyAction: (title: String, done: String)] = [
            .grant: ("Grant", "Granted"), .revoke: ("Revoke", "Revoked"), .reset: ("Reset, ask again", "Reset"),
        ]
        showMenu(
            "\(service.name) · \(simulator.name)",
            PrivacyAction.allCases.map { action in
                MenuItem(titles[action]!.title, id: action.rawValue) {
                    self.closeMenu()
                    self.runSimulatorAction(
                        "Changing \(service.name) access on \(simulator.name)...", on: simulator, needsApp: true
                    ) { bundleID in
                        try await self.client.setPrivacy(action, service, bundleID: bundleID, on: simulator)
                        return "\(titles[action]!.done) \(service.name) for \(bundleID) on \(simulator.name)"
                    }
                }
            }, nested: true)
    }

    // MARK: Location

    func locationMenu(_ simulator: Destination) {
        let recent = preferences.recentLocations[container.path] ?? []
        let enter = MenuItem("Enter a coordinate...") {
            self.promptText(
                "Location", detail: "On \(simulator.name) · latitude,longitude, such as 37.3349,-122.0090",
                label: "Coordinate"
            ) { text in
                guard let coordinate = Coordinate(text) else {
                    return "Enter latitude,longitude in degrees, such as 37.3349,-122.0090"
                }
                self.setLocation(coordinate, on: simulator)
                return nil
            }
        }
        showMenu(
            "Location · \(simulator.name)",
            [enter]
                + recent.compactMap(Coordinate.init).map { coordinate in
                    MenuItem(coordinate.text, id: "recent:" + coordinate.text) {
                        self.closeMenu()
                        self.setLocation(coordinate, on: simulator)
                    }
                }, nested: true)
    }

    func setLocation(_ coordinate: Coordinate, on simulator: Destination) {
        preferences.recentLocations[container.path] = RecentValues.adding(
            coordinate.text, to: preferences.recentLocations[container.path] ?? [])
        savePreferences()
        runSimulatorAction("Setting the location of \(simulator.name)...", on: simulator) { _ in
            try await self.client.setLocation(coordinate, on: simulator)
            return "Set the location of \(simulator.name) to \(coordinate.text)"
        }
    }

    // MARK: Appearance

    func appearanceMenu(_ simulator: Destination) {
        showMenu(
            "Appearance · \(simulator.name)",
            Appearance.allCases.map { appearance in
                MenuItem(appearance == .light ? "Light" : "Dark", id: appearance.rawValue) {
                    self.closeMenu()
                    self.runSimulatorAction(
                        "Switching \(simulator.name) to \(appearance.rawValue) mode...", on: simulator
                    ) { _ in
                        try await self.client.setAppearance(appearance, on: simulator)
                        return "Switched \(simulator.name) to \(appearance.rawValue) mode"
                    }
                }
            }, nested: true)
    }
}
