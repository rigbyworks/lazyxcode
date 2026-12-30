import Foundation
import Synchronization

public struct XcodeClient: Sendable {
    public let runner: any CommandRunning
    /// Where to look for a run's crash report. Off by default with a substitute runner, whose apps never really
    /// run and so leave no reports.
    public let crashReports: CrashReportSettings
    public init(runner: any CommandRunning = CommandRunner(), crashReports: CrashReportSettings? = nil) {
        self.runner = runner
        self.crashReports = crashReports ?? (runner is CommandRunner ? .standard : .disabled)
    }

    public func developerDirectory() async throws -> String {
        String(decoding: try await runner.run("xcode-select", ["-p"]), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    public func openInXcode(_ path: String) async throws {
        let app = URL(fileURLWithPath: try await developerDirectory()).deletingLastPathComponent()
            .deletingLastPathComponent()
        try await runner.run("open", ["-a", app.path, path])
    }
    public func checkEnvironment() async throws {
        let directory = try await developerDirectory()
        guard directory.hasPrefix("/"), FileManager.default.fileExists(atPath: directory + "/usr/bin/xcodebuild") else {
            throw AppError("Full Xcode is required. Select it with xcode-select or DEVELOPER_DIR.")
        }
        // Avoid starting xcodebuild just for its version before we can draw the first frame.
        let info = URL(fileURLWithPath: directory).deletingLastPathComponent().appendingPathComponent("Info.plist")
        let version: String
        if let data = try? Data(contentsOf: info),
            let bundle = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let number = bundle["CFBundleShortVersionString"] as? String, !number.isEmpty
        {
            version = "Xcode " + number
        } else {
            version = String(decoding: try await runner.run("xcodebuild", ["-version"]), as: UTF8.self)
        }
        let numbers = version.components(separatedBy: .newlines)[0].replacingOccurrences(of: "Xcode ", with: "").split(
            separator: "."
        ).compactMap { Int($0) }
        guard let major = numbers.first, major > 16 || major == 16 && numbers.count > 1 && numbers[1] >= 3 else {
            throw AppError("Xcode 16.3 or newer is required; found \(version)")
        }
    }
    public func schemes(_ container: Container) async throws -> [String] {
        let lock = try container.lockPackages()
        defer { try? lock?.close() }
        let data = try await metadata(container.arguments + ["-list", "-json"])
        let document = try JSONValue.decode(data)
        return document[container.kind.rawValue]["schemes"].array.map(\.string).sorted()
    }
    public func destinations(_ container: Container, scheme: String) async throws -> [Destination] {
        let lock = try container.lockPackages()
        defer { try? lock?.close() }
        async let reachable = reachableDevices()
        let (found, listing) = try await listedDestinations(container, scheme: scheme)
        guard !listing.devicePlatforms.isEmpty, await listing.omits(reachable) else { return found }
        let late = try await devicesAfterWaiting(container, scheme: scheme)
        return DestinationListing.sorted(found + late.filter { device in !found.contains { $0.id == device.id } })
    }

    /// The physical devices this Mac can reach, or none when `devicectl` can't say.
    private func reachableDevices() async -> [Destination] {
        ((try? await physicalDevices()) ?? []).filter { $0.state != "Unavailable" }
    }

    /// The physical devices Xcode offers for the scheme once it has had time to find them.
    ///
    /// `-showdestinations` prints its list without waiting for Xcode to find physical devices, and ignores
    /// `-destination-timeout`. Resolving packages happens to give it that time, so projects without packages miss
    /// connected devices. Xcode does wait when it looks for a destination, then lists what it found as part of the
    /// error, so this asks for one that doesn't exist. Xcode still decides which devices the scheme supports.
    private func devicesAfterWaiting(_ container: Container, scheme: String) async throws -> [Destination] {
        let output = Mutex(Data())
        // Xcode writes a result bundle for the error, which it would otherwise leave in the temporary folder.
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".xcresult")
        defer { try? FileManager.default.removeItem(at: bundle) }
        do {
            // Reading the output as it arrives keeps all of it. An error holds only the start and end.
            try await runner.run(
                "xcodebuild",
                container.arguments + [
                    "-scheme", scheme, "-showBuildSettings", "-destination", "id=\(UUID().uuidString)",
                    "-destination-timeout", "2", "-resultBundlePath", bundle.path, "-skipPackageUpdates",
                    "-disableAutomaticPackageResolution",
                ], output: { chunk in output.withLock { $0.append(chunk) } })
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Expected, since the destination doesn't exist.
        }
        let text = String(decoding: output.withLock { $0 }, as: UTF8.self)
        return (try? DestinationListing(text))?.destinations.filter { $0.physical == true } ?? []
    }

    private func listedDestinations(_ container: Container, scheme: String) async throws
        -> ([Destination], DestinationListing)
    {
        let arguments = container.arguments + ["-scheme", scheme, "-showdestinations"]
        async let inventory = simulatorStates()
        var listing = try DestinationListing(String(decoding: await metadata(arguments), as: UTF8.self))
        guard listing.supportsSimulators else { return (listing.destinations, listing) }
        var states = try await inventory
        var refreshedInventory = false
        for attempt in 1...3 {
            var result = listing.available(in: states)
            // simctl can finish before CoreSimulator is ready. Recheck the cheaper inventory once
            // when it is empty or disagrees with every eligible simulator in Xcode's list.
            if !refreshedInventory
                && (states.isEmpty || listing.hasSimulators && !result.contains(where: \.isSimulator))
            {
                states = try await simulatorStates()
                refreshedInventory = true
                result = listing.available(in: states)
            }
            if result.contains(where: \.isSimulator) { return (result, listing) }
            if listing.hasSimulators {
                // Don't silently switch the selected simulator to a physical phone.
                throw AppError("Simulator inventory is still loading. Press R to try again.")
            }
            if states.isEmpty { return (result, listing) }
            // Xcode returned only a simulator placeholder despite installed devices.
            guard attempt < 3 else { break }
            listing = try DestinationListing(String(decoding: await metadata(arguments), as: UTF8.self))
        }
        throw AppError("Xcode listed no simulators. Press R to try again.")
    }

    /// The UDIDs of available simulators, which is much faster to ask than Xcode's destination list.
    public func availableSimulators() async throws -> Set<String> { Set(try await simulatorStates().keys) }

    /// The state, such as `Booted` or `Shutdown`, of each available simulator by UDID.
    func simulatorStates() async throws -> [String: String] {
        try await Self.simulatorStates(runner.run("xcrun", ["simctl", "list", "devices", "available", "--json"]))
    }

    private static func simulatorStates(_ data: Data) throws -> [String: String] {
        struct Inventory: Decodable {
            struct Device: Decodable {
                let udid: String
                let isAvailable: Bool
                let state: String?
            }
            let devices: [String: [Device]]
        }
        var states: [String: String] = [:]
        for group in try JSONDecoder().decode(Inventory.self, from: data).devices.values {
            for device in group where device.isAvailable { states[device.udid] = device.state ?? "" }
        }
        return states
    }

    /// Asks Xcode from the local package cache without fetching or rewriting Package.resolved. When the cache lacks
    /// a pinned revision, falls back to resolving packages the way Xcode does on open: it fetches what is missing, and
    /// like Xcode it may write Package.resolved when the file is missing or out of date.
    func metadata(_ arguments: [String]) async throws -> Data {
        do {
            return try await runner.run(
                "xcodebuild", arguments + ["-skipPackageUpdates", "-disableAutomaticPackageResolution"])
        } catch let error as AppError where error.message.contains(Self.packageResolutionFailure) {
            do { return try await runner.run("xcodebuild", arguments) } catch let error as AppError
                where error.message.contains(Self.packageResolutionFailure)
            {
                throw Self.packageResolutionError(error.message)
            }
        }
    }
    static let packageResolutionFailure = "Could not resolve package dependencies:"
    /// Xcode ends its summary with SwiftPM's reason, such as "Couldn't check out revision '…':", but prints the git
    /// error that explains it earlier in the output.
    static func packageResolutionError(_ output: String) -> AppError {
        if let auth = packageAuthenticationError(output) { return auth }
        let output = redactPackageURLs(output)
        let lines = output.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        var reasons: [String] = []
        if let start = lines.lastIndex(where: { $0.hasSuffix(packageResolutionFailure) }) {
            reasons += lines[(start + 1)...].filter { !$0.isEmpty && $0 != "fatalError" && $0 != "…" }
        }
        for line in lines where line.hasPrefix("fatal:") && !reasons.contains(line) { reasons.append(line) }
        return AppError(
            """
            Xcode could not resolve this project's Swift packages, so it cannot list schemes or destinations. \
            Press p, then Enter, choose Reset package cache, then press R. If that fails, try \
            File > Packages > Reset Package Caches in Xcode. Also \
            check that this Mac can sign in to each package repository and that the pinned revisions still exist.
            """ + reasons.prefix(8).map { "\n" + $0 }.joined())
    }
    public static func parseDestinations(_ text: String, devices: Data) throws -> [Destination] {
        try DestinationListing(text).available(in: simulatorStates(devices))
    }

    private struct DestinationListing {
        let destinations: [Destination]
        var supportsSimulators = false
        /// The platforms of physical devices that the scheme supports, whether or not Xcode listed any device.
        private(set) var devicePlatforms = Set<String>()
        /// Every destination Xcode listed, including incompatible ones.
        private var listedIDs = Set<String>()
        var hasSimulators: Bool { destinations.contains(where: \.isSimulator) }

        /// Whether Xcode left out a device of a supported platform, rather than listing it as incompatible.
        func omits(_ devices: [Destination]) -> Bool {
            devices.contains { devicePlatforms.contains($0.platform) && !listedIDs.contains($0.id) }
        }

        static func sorted(_ destinations: [Destination]) -> [Destination] {
            destinations.sorted { ($0.platform, $0.name, $0.os) < ($1.platform, $1.name, $1.os) }
        }

        func available(in states: [String: String]) -> [Destination] {
            destinations.compactMap { destination in
                guard destination.isSimulator else { return destination }
                guard let state = states[destination.id] else { return nil }
                var device = destination
                device.state = state
                return device
            }
        }

        init(_ text: String) throws {
            var sawSection = false
            var seen = Set<String>()
            var result: [Destination] = []
            var eligible = false
            for raw in text.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("Available destinations") || line.hasPrefix("Destinations compatible") {
                    sawSection = true
                    eligible = true
                    continue
                }
                if line.hasPrefix("Ineligible destinations") || line.hasPrefix("Unavailable destinations")
                    || line.hasPrefix("Destinations incompatible")
                {
                    sawSection = true
                    eligible = false
                }
                guard sawSection, line.hasPrefix("{"), line.hasSuffix("}") else { continue }
                var fields: [String: String] = [:]
                for part in line.dropFirst().dropLast().split(separator: ",") {
                    let pair = part.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    if pair.count == 2 { fields[pair[0]] = pair[1] }
                }
                if let id = fields["id"] { listedIDs.insert(id) }
                guard eligible, let platform = fields["platform"] else { continue }
                let simulator = platform.contains("Simulator")
                if ["iOS", "tvOS", "watchOS", "visionOS"].contains(platform) { devicePlatforms.insert(platform) }
                if simulator { supportsSimulators = true }
                guard let id = fields["id"], !id.contains(":placeholder") else { continue }
                guard simulator || ["macOS", "iOS", "tvOS", "watchOS", "visionOS"].contains(platform) else { continue }
                guard seen.insert(id).inserted else { continue }
                result.append(
                    Destination(
                        id: id, name: fields["name"] ?? id, os: fields["OS"] ?? "", platform: platform,
                        state: simulator ? "" : "Connected",
                        physical: !simulator && platform != "macOS"))
            }
            guard sawSection else { throw AppError("Xcode returned an invalid destination list") }
            destinations = Self.sorted(result)
        }
    }
    public func arguments(for record: BuildRecord) -> [String] {
        var arguments =
            Self.target(record) + ["-derivedDataPath", record.derivedDataKey, "-showBuildTimingSummary"]
        arguments += record.sanitizers?.arguments ?? []
        if record.operation == .archive {
            if let path = record.archivePath { arguments += ["-archivePath", path] }
            arguments += ["archive"]
        } else if record.operation == .test || record.operation == .discoverTests {
            arguments += (record.testTargets ?? []).map { "-only-testing:\($0)" }
            if record.operation == .discoverTests, let path = record.enumerationPath {
                arguments += [
                    "-enumerate-tests", "-test-enumeration-style", "flat", "-test-enumeration-format", "json",
                    "-test-enumeration-output-path", path,
                ]
            } else {
                if let repetition = record.repetition { arguments += repetition.arguments }
                if let path = record.resultBundlePath { arguments += ["-resultBundlePath", path] }
                arguments += ["-enableCodeCoverage", record.coverage == true ? "YES" : "NO"]
            }
            arguments += ["test"]
        } else if record.operation == .analyze {
            if let path = record.resultBundlePath { arguments += ["-resultBundlePath", path] }
            arguments += ["analyze"]
        } else {
            arguments += ["build"]
        }
        return arguments
    }
    /// The project, scheme, configuration, and destination of an activity. Xcode keeps each configuration's products
    /// and intermediates in their own folders of the shared DerivedData, so switching back to one stays incremental.
    private static func target(_ record: BuildRecord) -> [String] {
        record.container.arguments + ["-scheme", record.scheme]
            + (record.configuration.map { ["-configuration", $0] } ?? [])
            + ["-destination", destination(for: record)]
    }
    /// An archive of a device's scheme is for every device of its platform, and needs none of them connected. A Mac
    /// keeps its own ID, because the generic macOS destination drops a variant such as Mac Catalyst.
    static func destination(for record: BuildRecord) -> String {
        guard record.operation == .archive, !record.simulator.isMac, !record.simulator.isSimulator else {
            return "id=\(record.simulator.id)"
        }
        return "generic/platform=\(record.simulator.platform)"
    }
    public func build(_ record: BuildRecord, log: ActivityLog) async throws {
        let lock = try record.container.lockPackages()
        defer { try? lock?.close() }
        try await runner.run("xcodebuild", arguments(for: record), output: { log.append($0) })
    }
    /// The arguments of an export. They leave out `-allowProvisioningUpdates`, so Xcode signs only with the
    /// certificates and profiles already on this Mac, and never creates a certificate or changes the team's profiles.
    public static func exportArguments(archive: String, export: ExportDetails) -> [String] {
        [
            "-exportArchive", "-archivePath", archive, "-exportOptionsPlist", export.optionsPath, "-exportPath",
            export.directory,
        ]
    }
    /// Exports the record's archive and returns the file Xcode wrote, such as `App.ipa`, or the export folder when
    /// it holds no app or package. The options' destination is always export, so nothing is uploaded.
    public func export(_ record: BuildRecord, log: ActivityLog) async throws -> String {
        guard let archive = record.archivePath, let export = record.export else {
            throw AppError("Choose an archive and how to export it")
        }
        guard FileManager.default.fileExists(atPath: archive) else {
            throw AppError("The archive is gone: \(archive)")
        }
        try await runner.run(
            "xcodebuild", Self.exportArguments(archive: archive, export: export), output: { log.append($0) })
        return Self.exportedFile(in: URL(fileURLWithPath: export.directory))?.path ?? export.directory
    }
    /// The app or package in an export folder, which also holds Xcode's logs and plists.
    static func exportedFile(in directory: URL) -> URL? {
        let kinds = ["ipa", "pkg", "app", "dmg", "zip"]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { kinds.contains($0.pathExtension) }.min {
            (kinds.firstIndex(of: $0.pathExtension)!, $0.lastPathComponent)
                < (kinds.firstIndex(of: $1.pathExtension)!, $1.lastPathComponent)
        }
    }
    public func product(_ record: BuildRecord) async throws -> Product {
        let arguments = Self.buildSettingsArguments(
            record.container, scheme: record.scheme, configuration: record.configuration,
            destination: record.simulator.id, derivedData: record.derivedDataKey)
        let lock = try record.container.lockPackages()
        defer { try? lock?.close() }
        let data = try await runner.run("xcodebuild", arguments + (record.sanitizers?.arguments ?? []))
        return try Self.runnableProduct(data)
    }
    /// The one app product in `-showBuildSettings -json` output.
    static func runnableProduct(_ data: Data) throws -> Product {
        let products = try parseBuildSettings(data).compactMap { target -> Product? in
            let settings = target.settings
            guard settings["WRAPPER_EXTENSION"] == "app", settings["SKIP_INSTALL"] != "YES",
                let bundleID = settings["PRODUCT_BUNDLE_IDENTIFIER"], !bundleID.isEmpty,
                let name = settings["FULL_PRODUCT_NAME"], !name.isEmpty
            else { return nil }
            return Product(appPath: (settings["TARGET_BUILD_DIR"] ?? "") + "/" + name, bundleID: bundleID)
        }
        guard products.count == 1 else { throw AppError("Expected one runnable app product, found \(products.count)") }
        return products[0]
    }
    public func boot(_ destination: Destination) async throws {
        guard destination.isSimulator else { return }
        do { try await runner.run("xcrun", ["simctl", "boot", destination.id]) } catch {
            if !error.localizedDescription.contains("current state: Booted") { throw error }
        }
        let developer = try await developerDirectory()
        let hub = URL(fileURLWithPath: developer).deletingLastPathComponent().appendingPathComponent(
            "Applications/DeviceHub.app")
        if FileManager.default.fileExists(atPath: hub.path) {
            var components = URLComponents(string: "devices://device/open")!
            components.queryItems = [URLQueryItem(name: "id", value: destination.id)]
            try await runner.run("open", ["-a", hub.path, components.string!])
        } else {
            try await runner.run(
                "open",
                [
                    "-a", developer + "/Applications/Simulator.app", "--args", "-CurrentDeviceUDID", destination.id,
                    "-AttachBootedOnStart", "NO",
                ])
        }
        try await runner.run("xcrun", ["simctl", "bootstatus", destination.id, "-b"])
    }
    public func install(_ product: Product, on destination: Destination) async throws {
        guard !destination.isMac else { return }
        let arguments =
            destination.isSimulator
            ? ["simctl", "install", destination.id, product.appPath]
            : ["devicectl", "device", "install", "app", "--device", destination.id, product.appPath]
        try await runner.run("xcrun", arguments)
    }
    /// Removes the app and its data from a booted simulator or a device.
    public func uninstall(_ bundleID: String, from destination: Destination) async throws {
        guard !destination.isMac else { throw AppError("lazyxcode can't uninstall a Mac app") }
        let arguments =
            destination.isSimulator
            ? ["simctl", "uninstall", destination.id, bundleID]
            : ["devicectl", "device", "uninstall", "app", "--device", destination.id, bundleID]
        try await runner.run("xcrun", arguments)
    }
    /// The folder that holds the app's Documents, Library, and tmp on a booted simulator.
    public func appDataFolder(_ bundleID: String, on destination: Destination) async throws -> String {
        guard destination.isSimulator else { throw AppError("Only a simulator's app data folder can be shown") }
        let data = try await runner.run("xcrun", ["simctl", "get_app_container", destination.id, bundleID, "data"])
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") else { throw AppError("Xcode did not return the app's data folder") }
        return path
    }
    /// Launches the app and returns when it exits, with its output in the log. With a `console` observer, a Mac app
    /// runs attached so cancelling quits it. Otherwise it opens on its own as usual, and cancelling stops only the
    /// recording of its output.
    ///
    /// - Parameter onOpen: Called once a Mac app that opens on its own has started, so it no longer needs its
    ///   DerivedData.
    /// - Returns: How the app ended, which only an attached Mac app reports.
    @discardableResult
    public func launch(
        _ product: Product, on destination: Destination, log: ActivityLog, options: LaunchOptions = LaunchOptions(),
        console: (@Sendable (Data) -> Void)? = nil,
        debugger: BuildManager.Debugger? = nil, onOpen: (@Sendable () -> Void)? = nil,
        pollInterval: Duration = .milliseconds(200)
    ) async throws -> AppEnding {
        if let debugger {
            try await launchPaused(product, on: destination, log: log, options: options, debugger: debugger)
            return .unknown
        }
        let output: @Sendable (Data) -> Void = { data in
            log.append(data)
            console?(data)
        }
        if destination.isMac {
            if console != nil, let executable = Self.macExecutable(product.appPath) {
                // A copy that an earlier run opened on its own would run beside this one.
                await Self.quit(product.appPath)
                do {
                    try await runner.run(
                        executable, options.arguments, environment: options.environment, output: output)
                } catch let error as CommandSignaled {
                    return .signaled(error.signal)
                }
                return .exited(0)
            }
            try await open(
                product.appPath, options: options, output: output, onOpen: onOpen, pollInterval: pollInterval)
            return .unknown
        }
        var arguments: [String]
        var environment: [String: String] = [:]
        if destination.isSimulator {
            arguments = ["simctl", "launch", "--console-pty", "--terminate-running-process", destination.id]
            environment = options.simulatorEnvironment
        } else {
            arguments = [
                "devicectl", "device", "process", "launch", "--console", "--terminate-existing", "--device",
                destination.id,
            ]
            if !options.environment.isEmpty {
                let json = try JSONEncoder().encode(options.environment)
                arguments += ["--environment-variables", String(decoding: json, as: UTF8.self)]
            }
        }
        // simctl exits 0 whether the app quit or crashed.
        try await runner.run(
            "xcrun", arguments + [product.bundleID] + options.arguments, environment: environment, output: output)
        return .unknown
    }
    /// Quits an app that a run left on a simulator. A physical device's app quits when its console session ends,
    /// and an attached Mac app when its process is stopped.
    public func terminate(_ product: Product, on destination: Destination) async throws {
        guard destination.isSimulator else { return }
        try await runner.run("xcrun", ["simctl", "terminate", destination.id, product.bundleID])
    }
    /// Opens a Mac app the way Finder does, with its stdout and stderr in a file that is read into `output` until
    /// the app exits.
    private func open(
        _ appPath: String, options: LaunchOptions, output: @escaping @Sendable (Data) -> Void,
        onOpen: (@Sendable () -> Void)?,
        pollInterval: Duration
    ) async throws {
        // `open` only brings forward a copy that is already running, such as one a previous run left open. That
        // copy is the previous build, and its output goes elsewhere.
        await Self.quit(appPath)
        // One file per app, which the next run of the app replaces.
        let file = Self.macOutputFile(appPath)
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw AppError("Could not create a file for the app's output") }
        var leftOpen = false
        defer {
            // An app left open keeps writing to the file. Emptying it frees what was recorded, and keeping it
            // leaves later output where it can be seen and removed.
            if leftOpen { truncate(file.path, 0) } else { try? FileManager.default.removeItem(at: file) }
        }
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        func drain() {
            if let data = try? reader.readToEnd(), !data.isEmpty { output(data) }
        }
        // Also when cancelled, so output written until then is kept.
        defer { drain() }
        // `open` appends both streams to the file, and returns once the app is running. Without NSUnbufferedIO,
        // `print` output written to a file arrives only when the app quits.
        let environment = ["NSUnbufferedIO": "YES"].merging(options.environment) { _, value in value }
        var arguments = environment.sorted { $0.key < $1.key }.flatMap { ["--env", $0.key + "=" + $0.value] }
        arguments += ["--stdout", file.path, "--stderr", file.path, appPath]
        if !options.arguments.isEmpty { arguments += ["--args"] + options.arguments }
        try await runner.run("open", arguments)
        onOpen?()
        do {
            try await watch(appPath, pollInterval: pollInterval, drain: drain)
        } catch let error as MacAppLeftOpen {
            leftOpen = true
            throw error
        }
    }

    /// Returns when the app opened from `appPath` has quit, calling `drain` as it runs.
    private func watch(_ appPath: String, pollInterval: Duration, drain: () -> Void) async throws {
        try await MacAppLeftOpen.whenCancelled {
            // The app's process is listed by the time `open` returns. If it isn't, look a little longer in case,
            // then count the app as quit, as one that crashed on launch has.
            var app = RunningProcesses.inside(appPath)
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(2)
            while app.isEmpty, clock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
                app = RunningProcesses.inside(appPath)
            }
            while app.contains(where: RunningProcesses.isAlive) {
                try await Task.sleep(for: pollInterval)
                drain()
            }
        }
    }

    /// Where a Mac app that opens on its own writes its stdout and stderr.
    static func macOutputFile(_ appPath: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "lazyxcode-app-\(Store.shortHash(appPath)).log")
    }

    /// Quits the copies of a Mac app that are running from `appPath`: SIGTERM, then SIGKILL after 3 seconds. Waits
    /// up to 5 seconds for them to exit.
    static func quit(_ appPath: String) async {
        let copies = RunningProcesses.inside(appPath)
        guard !copies.isEmpty else { return }
        func remaining() -> [pid_t] { copies.filter(RunningProcesses.isAlive) }
        for pid in copies { kill(pid, SIGTERM) }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        // Cancelling the run stops the wait, not the quitting.
        func pause() async -> Bool { (try? await Task.sleep(for: .milliseconds(50))) != nil }
        while !remaining().isEmpty, clock.now < deadline { guard await pause() else { return } }
        for pid in remaining() { kill(pid, SIGKILL) }
        while !remaining().isEmpty, clock.now < deadline + .seconds(2) { guard await pause() else { return } }
    }

    /// The executable inside a macOS app bundle. iOS apps running on a Mac have no Contents folder and open instead.
    static func macExecutable(_ appPath: String) -> String? {
        bundleExecutable(URL(fileURLWithPath: appPath).appendingPathComponent("Contents"), directory: "MacOS")
    }

    static func bundleExecutable(_ contents: URL, directory: String = "") -> String? {
        guard let data = try? Data(contentsOf: contents.appendingPathComponent("Info.plist")),
            let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let name = info["CFBundleExecutable"] as? String, !name.isEmpty, !name.contains("/"), !name.contains("\0")
        else { return nil }
        let executable = contents.appendingPathComponent(directory).appendingPathComponent(name).path
        return FileManager.default.isExecutableFile(atPath: executable) ? executable : nil
    }
}

/// A run of a Mac app that opened on its own was stopped. Stopping it ends the recording of the app's output, and
/// the app stays open.
public struct MacAppLeftOpen: LocalizedError {
    public static let message = "Stopped recording the app's output. The app is still open."
    public var errorDescription: String? { Self.message }

    static func whenCancelled(_ body: () async throws -> Void) async throws {
        do { try await body() } catch is CancellationError { throw MacAppLeftOpen() }
    }
}
