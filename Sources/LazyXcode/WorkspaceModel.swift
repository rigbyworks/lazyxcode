import AppKit
import Foundation
import LazyXcodeCore
import Observation
import SwiftTUI

@MainActor
struct MenuItem: Identifiable {
    let id: String
    let title: String
    let destination: Destination?
    let action: @MainActor () -> Void
    init(_ title: String, id: String? = nil, destination: Destination? = nil, action: @escaping @MainActor () -> Void) {
        self.id = id ?? title
        self.title = title
        self.action = action
        self.destination = destination
    }
}

@MainActor
struct MenuState {
    var title: String
    var items: [MenuItem]
    var query = ""
    var searchable = true
    var index = 0
    var promptKind: ProgramStatus.BlockedKind? = nil
    var promptMessage: String? = nil
    var numberPrompt: String?
    var filtered: [MenuItem] {
        if numberPrompt != nil { return items }
        return items.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
    }
}

@MainActor @Observable
final class WorkspaceModel {
    let containers: [Container]
    var container: Container
    var schemes: [String] = []
    var scheme = "" {
        didSet {
            launchForm = nil
            hasLaunchOverrides = manager?.store.hasLaunchOverrides(for: scheme, client: client) == true
        }
    }
    var launchForm: LaunchEditor?
    var hasLaunchOverrides = false
    var destinations: [Destination] = []
    var destinationID = ""
    /// The project's build configurations, read from its files when the Configuration picker or the Build settings
    /// view opens.
    var configurations: [String] = []
    /// The configurations the selected scheme uses when none is chosen.
    var schemeConfigurations = SchemeConfigurations()
    var configurationsLoad: Task<Void, Never>?
    @ObservationIgnored var configurationsLoadID = UUID()
    var manager: BuildManager? {
        didSet {
            oldValue?.onLaunchSettings = nil
            manager?.onLaunchSettings = { [weak self] scheme, active in
                if self?.scheme == scheme { self?.hasLaunchOverrides = active }
            }
        }
    }
    var preferences: Preferences
    /// Where `savePreferences` writes. Tests point it at a temporary folder.
    @ObservationIgnored var preferencesRoot = Store.stateRoot
    var sanitizers = Sanitizers() { didSet { sanitizerRevision += 1 } }
    var pinSanitizers = false { didSet { sanitizerRevision += 1 } }
    @ObservationIgnored private var sanitizerRevision = 0
    var status = "Loading schemes and destinations..." {
        didSet { if cloudMode { cloudNotice = (status, Date()) } }
    }
    /// What the last command in Cloud mode reported. The status line shows it in place of `cloudStatus` until the
    /// selection changes or a later refresh.
    var cloudNotice: (text: String, at: Date)?
    /// Sets `status` from a background lookup of schemes, destinations, or configurations. One that finishes after
    /// switching to Cloud isn't that mode's news, so it leaves `cloudNotice` alone.
    private func setLookupStatus(_ text: String) {
        let notice = cloudNotice
        status = text
        cloudNotice = notice
    }
    var pane = 0
    var cleanStatusBar = false
    var recording: Recording?
    var capturing: (device: Destination, task: Task<Void, Never>)?
    var captureTask: Task<Void, Never>? { capturing?.task }
    @ObservationIgnored var captureDirectory = ScreenCapture.directory()
    var showingDevices = false
    var deviceQuery = ""
    var filteringDevices = false
    var simulatorInventory: SimulatorInventory?
    var physicalDevices: [Destination] = []
    var selectedDeviceID: String?
    /// Without a store, as in tests and snapshots, pins last only for this session.
    let devicePins: DevicePins?
    var pinnedDeviceIDs: Set<String> = []
    var deviceStatus = "Press R to refresh devices"
    var deviceRefresh: Task<Void, Never>?
    /// The simulator half of `deviceRefresh`; its value is the failure message, if any.
    @ObservationIgnored var simulatorRefresh: Task<String?, Never>?
    var simulatorDraft: SimulatorDraft?
    var simulatorCreation: Task<Void, Never>?
    /// The simulator being erased. Nothing starts on it until erasing ends.
    var erasing: (device: Destination, task: Task<Void, Never>)?
    var textPrompt: TextPrompt?
    @ObservationIgnored var deviceRefreshID = UUID()
    /// The Build settings view, while it's open.
    var settingsBrowser: BuildSettingsBrowser?
    /// Resolved settings, kept for the session per scheme, configuration, and destination.
    var buildSettingsResults: [BuildSettingsKey: BuildSettingsResult] = [:]
    var buildSettingsLoads: [BuildSettingsKey: Task<Void, Never>] = [:]
    /// Copies text to the clipboard and returns whether it worked. Tests replace it.
    @ObservationIgnored var copyText: @MainActor (String) -> Bool = WorkspaceModel.copyToPasteboard
    var buildRow = 0
    var selectedRecordID: String?
    var raw = false
    /// Whether the Output pane shows the selected run's unified log instead of its output.
    var unifiedLogShown = false
    var unifiedFilter = UnifiedLogFilter()
    var unifiedText = ""
    @ObservationIgnored var unifiedSessions: [String: UnifiedLogSession] = [:]
    @ObservationIgnored var unifiedTextKey = ""
    /// Whether the Mac app of a finished run still runs, checked at most once a second.
    @ObservationIgnored var macAppChecks: [String: (at: Date, running: Bool)] = [:]
    var cloudMode = false
    var cloudRaw = false
    var outputText = ""
    var outputSummary: BuildOutput?
    /// An analysis's issues compared with the scheme's previous analysis, once loaded. Nil results when neither its
    /// result bundle nor its log is left.
    var analysis: (id: String, results: AnalyzerResults?)?
    @ObservationIgnored var analysisLoad: Task<Void, Never>?
    var detailText: String?
    var detailActions: [MenuItem] = []
    var outputOffset = 0
    var outputWidth = 60
    var outputHeight = 20
    var follow = true
    var menu: MenuState?
    var menuParents: [MenuState] = []
    var loading = false
    var cloudProducts: [CloudResource] = []
    var cloudWorkflows: [CloudResource] = []
    var cloudProduct = ""
    var cloudWorkflow = ""
    var cloudPage = CloudPage(items: [], included: [], next: "")
    var selectedCloudID: String?
    enum CloudDetailLoad {
        case loading(String)
        case failed(String, String)
    }
    var cloudDetailLoad: CloudDetailLoad?
    var cloudDetails: [String: CloudDetails] = [:]
    var cloudLogs: [String: String] = [:]
    var cloudStatus = "Press r to connect"
    var cloudRefreshing = false
    var cloudLastRefresh: Date?
    var clock = Date()
    var quitRequested = false
    var cacheBytes: Int64 = 0
    /// DerivedData of every project. Nil until measured, and in tests.
    var cacheTotalBytes: Int64?
    var freeBytes: Int64?
    var pausedOutput: String?
    var savedLocalOutput = OutputPosition()
    var savedCloudOutput = OutputPosition()
    struct OutputPosition {
        var offset = 0
        var follow = true
        var detail: String?
        var actions: [MenuItem] = []
        var paused: String?
    }
    @ObservationIgnored var cacheSizeTask: Task<Void, Never>?
    /// Nil in tests and snapshots, which must not prune the real cache.
    @ObservationIgnored let buildCache: BuildCache?
    @ObservationIgnored var cachePruning: Task<Void, Never>?
    @ObservationIgnored var cacheClearing: Task<Void, Never>?
    /// Keeps other lazyxcode processes from pruning the open project's DerivedData.
    @ObservationIgnored var openMarker: OpenProject?
    @ObservationIgnored var lowSpaceThreshold = CachePolicy.lowDiskSpace
    /// Set once the person chooses to build despite low disk space, so the warning shows once per session.
    @ObservationIgnored var lowSpaceAcknowledged = false
    @ObservationIgnored var wasActive = false
    @ObservationIgnored var wrappedCache: (text: String, width: Int, lines: [OutputLine])?
    /// The output line with a file location that Enter opens, chosen with n and N.
    var outputHighlight: OutputHighlight?
    /// Paths of files that Swift Testing names only by file name. Nil where the project has no such file.
    var sourceFiles: [String: String?] = [:]
    @ObservationIgnored var sourceFileSearch: Task<Void, Never>?
    @ObservationIgnored var diagnosticLinks: (diagnostics: [Diagnostic], links: [String: [CodeLocation?]])?
    @ObservationIgnored var outputLocationCache: (text: String, locations: [Int: CodeLocation])?
    @ObservationIgnored var foundLocations: [String: CodeLocation?] = [:]
    @ObservationIgnored var editorEnvironment = ProcessInfo.processInfo.environment
    /// Runs an editor and returns its exit status. Tests replace it.
    @ObservationIgnored var launchEditor: @MainActor (EditorCommand) async throws -> Int32 = WorkspaceModel.runEditor
    /// Puts text on the clipboard and returns whether it worked. Tests replace it.
    @ObservationIgnored var copyToClipboard: @MainActor (String) -> Bool = { text in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }
    @ObservationIgnored var editing = false
    /// Puts a path on the pasteboard and returns whether it worked. Tests replace it.
    @ObservationIgnored var copyPath: @MainActor (String) -> Bool = { path in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(path, forType: .string)
    }
    @ObservationIgnored var debugging = false
    @ObservationIgnored var debuggerHandoff = TerminalHandoffAction { try await TerminalHandoffAction.perform($0) }
    /// Starts the watch mode's action after files in the project change.
    @ObservationIgnored var watchTask: Task<Void, Never>?
    /// The activity that watch mode started last, which the next change cancels if it still runs.
    @ObservationIgnored var watchRecordID: String?
    /// Cancels the watched activity, waits for it to end, then starts the next one. Changes during it join it.
    @ObservationIgnored var watchRestart: Task<Void, Never>?
    @ObservationIgnored var watchRestartID = UUID()
    /// The changes the next watched activity is for.
    @ObservationIgnored var watchChanges: [String] = []
    /// The project's file changes in batches. Tests replace FSEvents.
    @ObservationIgnored var fileEvents: @Sendable (URL) -> AsyncStream<[String]> = FileEvents.stream
    @ObservationIgnored var watchDebounce: Duration = .milliseconds(500)

    @ObservationIgnored let client: XcodeClient
    @ObservationIgnored var managers: [String: BuildManager] = [:]
    var discovery: Task<Void, Never>?
    @ObservationIgnored var discoveryID = UUID()
    var destinationRefresh: Task<Void, Never>?
    @ObservationIgnored var destinationRefreshID = UUID()
    @ObservationIgnored var pending: Task<Void, Never>?
    @ObservationIgnored var cloudRefresh: Task<Void, Never>?
    /// Loads the selected run's details. Separate from `pending`, so a refresh doesn't block or cancel anything else.
    @ObservationIgnored var cloudDetailTask: Task<Void, Never>?
    @ObservationIgnored var cloudClient: CloudClient?
    /// Where the setup form saves the App Store Connect key. Tests use one in memory.
    @ObservationIgnored var cloudKeys: any CloudKeyStore = KeychainKeyStore()
    /// Builds the client for a key. Tests point it at a stub session.
    @ObservationIgnored var makeCloudClient: (CloudCredentials) -> CloudClient = { CloudClient(credentials: $0) }
    /// Read for the `LAZYXCODE_ASC_*` variables, which override the saved key.
    @ObservationIgnored var environment = ProcessInfo.processInfo.environment
    @ObservationIgnored var generation = UUID()
    @ObservationIgnored var cloudGeneration = UUID()
    @ObservationIgnored var historyLoad: Task<Void, Never>?
    @ObservationIgnored var queuedRequests: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var shuttingDown = false
    /// Set when a signal asks lazyxcode to end, before the interface has.
    var ending = false
    @ObservationIgnored var pendingID = UUID()
    @ObservationIgnored var outputVersion = -1
    @ObservationIgnored var outputRecordID: String?
    @ObservationIgnored var pageStart: UInt64 = 0
    @ObservationIgnored var pageEnd: UInt64?
    @ObservationIgnored var newerPages: [UInt64?] = []
    @ObservationIgnored var lastDestinationRefresh = Date.distantPast
    /// The time that decides whether destinations are fresh enough to reuse. Tests fix it, so the 15 seconds don't run
    /// out while a slow machine runs them.
    @ObservationIgnored var destinationClock: @MainActor () -> Date = { Date() }
    @ObservationIgnored var recentDestinations: [String: (destinations: [Destination], refreshedAt: Date)] = [:]
    @ObservationIgnored var discoveryRecordID: String?
    @ObservationIgnored var terminalSession: TerminalSession?
    @ObservationIgnored var trackedActiveActivityIDs: Set<String> = []
    @ObservationIgnored var trackedSimulatorCreationName: String?
    @ObservationIgnored var unseenTerminalOutcome: ProgramStatus.Report?
    @ObservationIgnored var loadingMessage: String?
    /// Set while the first destination query for a newly chosen scheme runs with nothing to show yet.
    @ObservationIgnored var awaitingFirstDestinations = false
    @ObservationIgnored var retryInitialDestinations = false
    /// Since when Xcode has been listing schemes or destinations.
    @ObservationIgnored var discoveryWaitingSince: Date?
    /// Why Xcode is taking long to list schemes or destinations, for the status line.
    var discoveryDelay: String?
    @ObservationIgnored var gitSignInIsWaiting: @Sendable () -> Bool = { RunningProcesses.gitSignInIsWaiting() }
    /// Shown once in place of the first "Ready", which would otherwise replace it at once.
    @ObservationIgnored var startupNotice: String?

    init(
        containers: [Container], preferences: Preferences = Preferences(), client: XcodeClient = XcodeClient(),
        buildCache: BuildCache? = nil, devicePins: DevicePins? = nil, terminalSession: TerminalSession? = nil
    ) {
        self.containers = containers
        self.preferences = preferences
        self.client = client
        self.buildCache = buildCache
        self.devicePins = devicePins
        self.terminalSession = terminalSession
        pinnedDeviceIDs = (try? devicePins?.load()) ?? []
        let directory = URL(fileURLWithPath: containers[0].path).deletingLastPathComponent().path
        container = containers.first { $0.path == preferences.containers[directory] } ?? containers[0]
    }
    var records: [BuildRecord] { manager?.records ?? [] }
    var selectedRecord: BuildRecord? { records.first { $0.id == selectedRecordID } ?? records.first }
    var selectedCloud: CloudResource? { cloudPage.items.first { $0.id == selectedCloudID } ?? cloudPage.items.first }
    var destination: Destination? { destinations.first { $0.id == destinationID } }
    var configurationKey: String { container.path + "\0" + scheme }
    /// The configuration chosen for the scheme. Nil uses the scheme's default.
    var configuration: String? { scheme.isEmpty ? nil : preferences.configurations[configurationKey] }
    /// The configuration that builds and runs use, as the Build pane shows it.
    var configurationLabel: String { configuration ?? schemeConfigurations.run ?? "Scheme default" }
    /// The configuration `operation` uses: the chosen one, else the scheme's default for it, if the scheme names one.
    /// The choice is for builds, runs, and tests. An analysis keeps the scheme's Analyze configuration, and package
    /// actions build nothing.
    func buildConfiguration(for operation: LazyXcodeCore.Operation) -> String? {
        guard operation.packageTitle == nil else { return nil }
        return operation.usesChosenConfiguration
            ? configuration ?? schemeConfigurations.configuration(for: operation)
            : schemeConfigurations.configuration(for: operation)
    }
    var waitingForBuildChoices: Bool { discovery != nil && (!schemes.contains(scheme) || destination == nil) }
    var coverage: Bool { preferences.coverageDisabled[container.path] != true }
    var title: String { cloudMode ? "Xcode Cloud · read-only" : "Local" }
    var discoveryCache: DiscoveryCache? { manager.map { DiscoveryCache(store: $0.store) } }
    var discoveryStatus: String? { discoveryWork.map { $0 + (discoveryDelay ?? "") } }
    private var discoveryWork: String? {
        if discovery != nil && destinationRefresh != nil {
            return schemes.isEmpty || destinations.isEmpty
                ? "Loading schemes and destinations..." : "Refreshing schemes and destinations..."
        }
        if discovery != nil { return schemes.isEmpty ? "Loading schemes..." : "Refreshing schemes..." }
        if destinationRefresh != nil {
            return destinations.isEmpty ? "Loading destinations..." : "Refreshing destinations..."
        }
        return nil
    }
    var menuDiscoveryStatus: String? {
        if menu?.title == "Scheme", discovery != nil { return "Loading schemes..." }
        if menu?.title == "Configuration", configurationsLoad != nil {
            return configurations.isEmpty ? "Loading configurations..." : "Refreshing configurations..."
        }
        if menu?.title == "Destination" {
            if destinationRefresh != nil { return "Loading destinations..." }
            if scheme.isEmpty && discovery != nil { return "Loading schemes..." }
        }
        return nil
    }

    func start() {
        let directory = URL(fileURLWithPath: container.path).deletingLastPathComponent().path
        let needsPicker = containers.count > 1 && preferences.containers[directory] == nil
        // Launch pruning already measures every project's DerivedData.
        chooseContainer(container, measureCache: buildCache == nil)
        if needsPicker { openContainers(prompting: true) }
        startCachePruning()
        syncTerminalStatus()
    }
    /// Prunes managed DerivedData at launch and every few hours, at background priority.
    func startCachePruning() {
        guard let buildCache, cachePruning == nil else { return }
        var policy = CachePolicy()
        do { policy = try CachePolicy(environment: ProcessInfo.processInfo.environment) } catch {
            status = error.localizedDescription
        }
        cachePruning = Task { [policy] in
            while !Task.isCancelled {
                let keeping = manager?.store
                let measurement = cacheSizeTask
                let prune = Task.detached(priority: .background) {
                    buildCache.prune(policy: policy, keeping: keeping)
                }
                let report = await withTaskCancellationHandler {
                    await prune.value
                } onCancel: {
                    prune.cancel()
                }
                guard !Task.isCancelled else { return }
                if report.freedBytes > 0 {
                    status = "Freed \(Self.bytes(report.freedBytes)) of unused DerivedData"
                }
                // A build or cleanup during pruning may have changed an already measured slot.
                refreshCacheSize(totalBytes: cacheSizeTask == measurement ? report.keptBytes : nil)
                try? await Task.sleep(for: .seconds(6 * 3600))
            }
        }
    }
    func savePreferences() {
        do { try preferences.save(root: preferencesRoot) } catch {
            status = "Could not save preferences: \(error.localizedDescription)"
        }
    }
    func chooseContainer(_ value: Container, measureCache: Bool = true) {
        cancelPending()
        discovery?.cancel()
        destinationRefresh?.cancel()
        configurationsLoad?.cancel()
        discoveryID = UUID()
        destinationRefreshID = UUID()
        configurationsLoadID = UUID()
        cloudRefresh?.cancel()
        generation = UUID()
        cloudGeneration = UUID()
        discovery = nil
        destinationRefresh = nil
        configurationsLoad = nil
        container = value
        schemes = []
        scheme = ""
        destinations = []
        configurations = []
        schemeConfigurations = SchemeConfigurations()
        awaitingFirstDestinations = false
        retryInitialDestinations = false
        recentDestinations = [:]
        destinationID = ""
        selectedRecordID = nil
        savedLocalOutput = OutputPosition()
        savedCloudOutput = OutputPosition()
        resetOutput()
        cloudPage = CloudPage(items: [], included: [], next: "")
        selectedCloudID = nil
        cloudProducts = []
        cloudWorkflows = []
        cancelCloudDetails()
        cloudDetailLoad = nil
        cloudDetails = [:]
        cloudLogs = [:]
        cloudProduct = preferences.cloudProducts[value.path] ?? ""
        cloudWorkflow = preferences.cloudWorkflows[value.path] ?? ""
        cloudLastRefresh = nil
        cloudRefreshing = false
        do {
            if let existing = managers[value.path] {
                manager = existing
            } else {
                let new = try BuildManager(store: ProjectStore(container: value), client: client)
                managers[value.path] = new
                manager = new
            }
            markErasing()
            if buildCache != nil { openMarker = manager?.store.markOpen() }
            manager?.beforeLaunch = { [weak self] run in await self?.prepareUnifiedLog(for: run) }
            stopUnifiedLogs()
            unifiedFilter = manager.map { UnifiedLogFilter.load(from: $0.store) } ?? UnifiedLogFilter()
            let directory = URL(fileURLWithPath: value.path).deletingLastPathComponent().path
            if preferences.containers[directory] != value.path {
                preferences.containers[directory] = value.path
                savePreferences()
            }
            reload(useCache: true)
            if measureCache { refreshCacheSize() }
            startWatching()
        } catch {
            stopWatching()
            manager = nil
            openMarker = nil
            status = error.localizedDescription
        }
    }
    func reload(useCache: Bool = false) {
        guard manager?.active != true else {
            status = "Stop active activities before reloading project metadata"
            return
        }
        recentDestinations = [:]
        // The project may have changed, so settings are asked for again.
        forgetBuildSettings()
        restartDiscoveryClock()
        discovery?.cancel()
        discoveryID = UUID()
        let requestID = discoveryID
        let token = generation
        let container = container
        let cache = discoveryCache
        let cached = useCache ? cache?.schemes() ?? [] : []
        let initial = useCache && cached.isEmpty ? client.localSchemes(container) : cached
        // The scheme's default may have changed, as after editing the scheme in Xcode.
        if !scheme.isEmpty { schemeConfigurations = client.schemeConfigurations(container, scheme: scheme) }
        if !initial.isEmpty {
            schemes = initial
            let remembered = preferences.schemes[container.path] ?? ""
            // Both local files and an older cache can omit the remembered scheme. Let Xcode validate it.
            chooseScheme(remembered.isEmpty ? initial[0] : remembered)
        } else if scheme.isEmpty, let remembered = preferences.schemes[container.path], !remembered.isEmpty {
            // Start destination discovery while Xcode validates the remembered scheme.
            // The fresh scheme list below replaces it if the scheme was removed.
            chooseScheme(remembered)
        } else if !scheme.isEmpty {
            hasLaunchOverrides = manager?.store.hasLaunchOverrides(for: scheme, client: client) == true
            // Refresh both queries concurrently when we already know a scheme.
            destinationRefresh?.cancel()
            destinationRefresh = nil
            refreshDestinations(force: true)
        }
        setLookupStatus(schemes.isEmpty ? "Loading schemes..." : "Refreshing schemes and destinations...")
        discovery = Task {
            defer {
                if requestID == discoveryID {
                    discovery = nil
                    updateDestinationStatus(recovering: false)
                }
            }
            do {
                let found = try await client.schemes(container)
                guard !Task.isCancelled, token == generation, requestID == discoveryID else { return }
                cache?.saveSchemes(found)
                schemes = found
                if var menu, menu.title == "Scheme" {
                    let selected = menu.filtered.indices.contains(menu.index) ? menu.filtered[menu.index].id : nil
                    menu.items = schemeItems()
                    menu.index = menu.filtered.firstIndex(where: { $0.id == selected }) ?? 0
                    self.menu = menu
                }
                let remembered = scheme.isEmpty ? preferences.schemes[container.path] ?? "" : scheme
                let selected = found.contains(remembered) ? remembered : found.first ?? ""
                if selected != scheme || selected.isEmpty { chooseScheme(selected) }
                if found.isEmpty {
                    setLookupStatus("No schemes. Share a scheme in Xcode and press R.")
                } else if destinationRefresh == nil {
                    updateDestinationStatus(recovering: false)
                }
            } catch {
                if !Task.isCancelled && token == generation { setLookupStatus(error.localizedDescription) }
            }
        }
    }
    func chooseScheme(_ value: String) {
        if value == scheme && !value.isEmpty {
            refreshDestinations()
            return
        }
        restartDiscoveryClock()
        destinationRefresh?.cancel()
        destinationRefreshID = UUID()
        destinationRefresh = nil
        scheme = value
        schemeConfigurations =
            value.isEmpty ? SchemeConfigurations() : client.schemeConfigurations(container, scheme: value)
        retryInitialDestinations = false
        let recent = recentDestinations[value]
        destinations = value.isEmpty ? [] : recent?.destinations ?? discoveryCache?.destinations(scheme: value) ?? []
        destinationID = preferences.simulators[container.path + "\0" + scheme] ?? ""
        // Only a live list can rule out a remembered device missing from the disk cache.
        if let fallback = Self.defaultDestination(in: destinations),
            destinationID.isEmpty || (recent != nil && destination == nil)
        {
            destinationID = fallback.id
        }
        awaitingFirstDestinations = !value.isEmpty && destination == nil
        updateDestinationMenu()
        if preferences.schemes[container.path] != value {
            preferences.schemes[container.path] = value
            savePreferences()
        }
        lastDestinationRefresh = recent?.refreshedAt ?? .distantPast
        if !value.isEmpty {
            setLookupStatus(destinations.isEmpty ? "Loading destinations..." : "Refreshing destinations...")
            refreshDestinations()
            updateDestinationStatus()
        }
    }
    func refreshDestinations(force: Bool = false) {
        guard destinationRefresh == nil, !scheme.isEmpty,
            !records.contains(where: { $0.operation?.packageTitle != nil && manager?.log($0.id) != nil })
        else { return }
        guard force || destinationClock().timeIntervalSince(lastDestinationRefresh) >= 15 else { return }
        destinationRefreshID = UUID()
        let requestID = destinationRefreshID
        let token = generation
        let scheme = scheme
        let container = container
        let cache = discoveryCache
        let firstLookup = lastDestinationRefresh == .distantPast
        lastDestinationRefresh = destinationClock()
        retryInitialDestinations = false
        destinationRefresh = Task {
            defer {
                if requestID == destinationRefreshID {
                    lastDestinationRefresh = destinationClock()
                    destinationRefresh = nil
                    awaitingFirstDestinations = false
                    updateDestinationStatus(recovering: false)
                }
            }
            do {
                let found = try await client.destinations(container, scheme: scheme)
                guard !Task.isCancelled, token == generation, requestID == destinationRefreshID else { return }
                // Confirm an empty startup result before replacing a saved selection and its cache.
                if firstLookup && found.isEmpty {
                    retryInitialDestinations = true
                    return
                }
                recentDestinations[scheme] = found.isEmpty ? nil : (found, destinationClock())
                cache?.saveDestinations(found, scheme: scheme)
                destinations = found
                if let fallback = Self.defaultDestination(in: found),
                    !found.contains(where: { $0.id == destinationID })
                {
                    destinationID = fallback.id
                }
                updateDestinationMenu()
                updateDestinationStatus()
            } catch {
                if !Task.isCancelled && token == generation && requestID == destinationRefreshID {
                    retryInitialDestinations = firstLookup
                    setLookupStatus("Destination refresh failed: \(error.localizedDescription)")
                }
            }
        }
        updateDestinationStatus(recovering: false)
    }
    /// The target to use when none is chosen or the chosen one is gone. Never a physical device, so an app is only
    /// built for or installed on one that the user picked.
    private static func defaultDestination(in destinations: [Destination]) -> Destination? {
        destinations.first { $0.physical != true }
    }
    private func updateDestinationMenu() {
        guard var menu, menu.title == "Destination" else { return }
        let items = menu.filtered
        let selected = items.indices.contains(menu.index) ? items[menu.index].id : destinationID
        menu.items = destinationItems()
        menu.index = menu.filtered.firstIndex(where: { $0.id == selected }) ?? 0
        self.menu = menu
    }
    func updateDestinationStatus(recovering: Bool = true) {
        if status == "Ready" || status.hasPrefix("Loading") || status.hasPrefix("Refreshing")
            || status.hasPrefix("No compatible") || recovering && status.hasPrefix("Destination refresh failed")
        {
            setLookupStatus(
                discoveryStatus
                    ?? (destinations.isEmpty
                        ? "No compatible destinations. Install a simulator runtime or connect a device."
                        : startupNotice.take() ?? "Ready"))
        }
    }
    /// Reads the project's configurations again, then forgets a chosen one that the project no longer has.
    func refreshConfigurations() {
        configurationsLoad?.cancel()
        configurationsLoadID = UUID()
        let requestID = configurationsLoadID
        let token = generation
        let container = container
        let client = client
        configurationsLoad = Task {
            defer { if requestID == configurationsLoadID { configurationsLoad = nil } }
            let found = await Task.detached(priority: .utility) { client.configurations(container) }.value
            guard !Task.isCancelled, token == generation, requestID == configurationsLoadID else { return }
            configurations = found
            if let chosen = configuration, !found.isEmpty, !found.contains(chosen) {
                preferences.configurations[configurationKey] = nil
                savePreferences()
                setLookupStatus(
                    "\(container.name) no longer has a \(chosen) configuration. Using the scheme's default.")
            }
            if var menu, menu.title == "Configuration" {
                let selected = menu.filtered.indices.contains(menu.index) ? menu.filtered[menu.index].id : nil
                menu.items = configurationItems()
                menu.index = menu.filtered.firstIndex(where: { $0.id == selected }) ?? 0
                self.menu = menu
            }
        }
    }
    /// Saves the configuration for the project and scheme. Nil follows the scheme's default.
    func chooseConfiguration(_ name: String?) {
        guard !scheme.isEmpty else { return }
        preferences.configurations[configurationKey] = name
        savePreferences()
        status = "Builds, runs, and tests of \(scheme) use \(configurationLabel)"
    }
    func chooseDestination(_ id: String) {
        destinationID = id
        preferences.simulators[container.path + "\0" + scheme] = id
        savePreferences()
    }
    /// - Parameters:
    ///   - export: For an export, the archive to export and how. Its scheme and destination are the archive's.
    ///   - onStart: Called with the activity's ID once it has started.
    /// - Returns: The request, which ends once the activity has started or failed to, or nil when nothing starts
    ///   now, such as while the low disk space warning asks first.
    @discardableResult
    func queue(
        _ operation: LazyXcodeCore.Operation, targets: [String] = [], scope: String = "All tests",
        original: BuildRecord? = nil, repetition: TestRepetition? = nil,
        export: (archive: ArchiveSummary, options: ExportOptions)? = nil,
        onStart: (@MainActor (String) -> Void)? = nil, debugger: BuildManager.Debugger? = nil
    ) -> Task<Void, Never>? {
        guard !shuttingDown, !cloudMode, let manager else { return nil }
        if operation.packageTitle != nil {
            guard discovery == nil, destinationRefresh == nil else {
                status = "Wait for project discovery to finish"
                return nil
            }
            // Package actions build nothing, so no configuration applies or is checked.
            return self.start(
                manager, operation, container: container, scheme: scheme, configuration: nil,
                checkingConfiguration: false, destination: Destination(id: "", name: container.name), targets: [],
                scope: "", coverage: false, repetition: nil, sanitizers: Sanitizers(), reservation: nil, export: nil,
                debugger: nil, onStart: onStart)
        }
        guard !waitingForBuildChoices else {
            status = "Wait for project discovery to finish"
            return nil
        }
        guard let destination = export?.archive.destination ?? original?.simulator ?? destination,
            !(export?.archive.scheme ?? original?.scheme ?? scheme).isEmpty
        else {
            status = "Choose a scheme and destination first"
            return nil
        }
        guard !isErasing(destination) else { return nil }
        let container = original?.container ?? container
        let scheme = export?.archive.scheme ?? original?.scheme ?? scheme
        // A rerun keeps the configuration it ran in. Analyze and archive keep the scheme's own configuration for
        // them, and an export builds nothing.
        let chosen = original == nil && operation.usesChosenConfiguration ? self.configuration : nil
        let configuration =
            original.map(\.configuration) ?? buildConfiguration(for: operation)
        let coverage = original?.coverage ?? coverage
        let token = generation
        // A retry repeats the original test configuration, including a run with no flags.
        // Picking a test from discovery is a fresh run and uses the workspace selection.
        let isRerun = original?.operation == .test
        // Sanitizers apply to the app that is built, run, or tested. An analysis leaves the selection for that, and so
        // does an archive or export, which is for distribution and never sanitized.
        let flags =
            isRerun
            ? (original?.sanitizers ?? Sanitizers())
            : operation == .analyze || operation == .archive || operation == .export ? Sanitizers() : sanitizers
        var reservation: Int?
        func reserveSanitizers() {
            // Reserve one-shot flags before asynchronous cleanup. Discovery still needs
            // them for the individual test the user chooses.
            if !isRerun, operation != .discoverTests, !pinSanitizers, flags != Sanitizers() {
                sanitizers = Sanitizers()
                reservation = sanitizerRevision
            }
        }
        func start() -> Task<Void, Never>? {
            guard !shuttingDown, !cloudMode, token == generation else { return nil }
            return self.start(
                manager, operation, container: container, scheme: scheme, configuration: configuration,
                checkingConfiguration: chosen != nil, destination: destination, targets: targets, scope: scope,
                coverage: coverage, repetition: repetition, sanitizers: flags, reservation: reservation,
                export: export, debugger: debugger, onStart: onStart)
        }
        if let buildCache, !lowSpaceAcknowledged, let free = BuildCache.availableCapacity(at: buildCache.root),
            free < lowSpaceThreshold
        {
            // Clearing other projects finishes after the menu closes, so start what was asked for even if
            // the selection has changed since, and nothing at all if the project has.
            warnLowSpace(free, onContinue: reserveSanitizers) { _ = start() }
            return nil
        }
        reserveSanitizers()
        return start()
    }
    private func start(
        _ manager: BuildManager, _ operation: LazyXcodeCore.Operation, container: Container, scheme: String,
        configuration: String?, checkingConfiguration: Bool, destination: Destination, targets: [String],
        scope: String, coverage: Bool, repetition: TestRepetition?, sanitizers: Sanitizers, reservation: Int?,
        export: (archive: ArchiveSummary, options: ExportOptions)?, debugger: BuildManager.Debugger?,
        onStart: (@MainActor (String) -> Void)?
    ) -> Task<Void, Never> {
        let token = generation
        let requestID = UUID()
        let resolver = ActivityResolver(
            client: client, preferences: preferences, stateRoot: manager.store.buildCache.stateRoot,
            cacheRoot: manager.store.buildCache.root)
        let request = Task {
            defer { queuedRequests[requestID] = nil }
            do {
                var configuration = configuration
                // The chosen configuration may be gone from the project, as after switching branches.
                if checkingConfiguration, let name = configuration {
                    let found = await Task.detached(priority: .userInitiated) {
                        resolver.configuration(named: name, in: container)
                    }.value
                    // Cancelled meanwhile, as when watch mode stops: nothing starts, the same as below.
                    try Task.checkCancellation()
                    guard token == generation else { return }
                    guard let match = found.match else {
                        // Nothing started, so one-shot sanitizers stay chosen, as when a start fails.
                        if reservation == sanitizerRevision { self.sanitizers = sanitizers }
                        status = "\(container.name) no longer has a \(name) configuration. Choose one in Build."
                        return
                    }
                    configuration = match
                }
                let id = try await manager.start(
                    container: container, scheme: scheme, configuration: configuration, destination: destination,
                    operation: operation, targets: targets, scope: scope, coverage: coverage, repetition: repetition,
                    sanitizers: sanitizers, archive: export?.archive.path, exportOptions: export?.options,
                    debugger: debugger)
                guard token == generation else { return }
                selectedRecordID = id
                resetOutput()
                pane = 2
                if operation == .discoverTests { discoveryRecordID = id }
                if let title = operation.packageTitle {
                    raw = false
                    unifiedLogShown = false
                    status = title
                } else {
                    status = "Started \(operation.rawValue)"
                }
                onStart?(id)
                syncTerminalStatus()
            } catch {
                guard token == generation else { return }
                // A rejected or cancelled request didn't start a run, such as a watched start cancelled while it
                // waited for another activity to stop. Give back one-shot sanitizers, unless chosen again since.
                if reservation == sanitizerRevision { self.sanitizers = sanitizers }
                guard !Task.isCancelled else { return }
                status = error.localizedDescription
            }
        }
        queuedRequests[requestID] = request
        return request
    }
    func tick() {
        guard !shuttingDown, !ending else { return }
        defer { syncTerminalStatus() }
        let now = Date()
        if Int(now.timeIntervalSince1970) != Int(clock.timeIntervalSince1970) { clock = now }
        let active = hasActiveActivities
        if wasActive && !active { refreshCacheSize() }
        wasActive = active
        updateUnifiedLogs(now: now)
        explainSlowDiscovery(now: now)
        // A scheme or destination chosen since, or a reload, needs settings the view hasn't asked for.
        if settingsBrowser != nil { ensureBuildSettings() }
        if !cloudMode {
            // Retry an empty first load once, even if Xcode is still listing schemes. Subsequent
            // failures use the normal polling interval so unsupported schemes don't spin.
            if retryInitialDestinations && now.timeIntervalSince(lastDestinationRefresh) >= 2 {
                refreshDestinations(force: true)
            } else if discovery == nil && now.timeIntervalSince(lastDestinationRefresh) >= 15 {
                refreshDestinations()
            }
        }
        if cloudMode {
            let interval: TimeInterval = cloudPage.items.contains(where: \.active) ? 15 : 60
            if clock.timeIntervalSince(cloudLastRefresh ?? .distantPast) >= interval && !cloudRefreshing {
                refreshCloud()
            }
            return
        }
        if let manager, !manager.lastError.isEmpty { status = manager.lastError }
        if let id = discoveryRecordID, let record = records.first(where: { $0.id == id }), !record.phase.active {
            discoveryRecordID = nil
            if record.phase == .succeeded && selectedRecord?.id == id { openDiscoveredTests(record, prompting: true) }
        }
        guard detailText == nil, pageEnd == nil, let record = selectedRecord else { return }
        if record.operation == .analyze, record.phase == .succeeded, analysis?.id != record.id, analysisLoad == nil {
            loadAnalysis(record)
        }
        if outputRecordID != record.id {
            outputRecordID = record.id
            outputVersion = -1
        }
        if let log = manager?.log(record.id) {
            if log.version != outputVersion {
                let snapshot = log.snapshot()
                outputVersion = snapshot.version
                outputText = snapshot.text
                outputSummary = log.summary()
                findSourceFiles()
            }
        } else if outputVersion != Int.max {
            do { outputText = try manager?.store.logPage(record, size: 256 * 1024).text ?? "" } catch {
                outputText = "No retained log: \(error.localizedDescription)"
            }
            outputVersion = Int.max
            loadHistorySummary(record)
        }
    }
    /// Forgets how long the last queries took, so new ones aren't reported as slow from the start.
    private func restartDiscoveryClock() {
        discoveryWaitingSince = nil
        if discoveryDelay != nil { discoveryDelay = nil }
    }
    /// After 15 seconds, says how long Xcode has been listing schemes and destinations and what it may be waiting for.
    func explainSlowDiscovery(now: Date) {
        guard discovery != nil || destinationRefresh != nil else { return restartDiscoveryClock() }
        let since = discoveryWaitingSince ?? now
        discoveryWaitingSince = since
        // Looking through the running processes every 5 seconds is enough.
        let seconds = Int(now.timeIntervalSince(since)) / 5 * 5
        let elapsed = " \(seconds)s · "
        guard seconds >= 15, discoveryDelay?.hasPrefix(elapsed) != true else { return }
        discoveryDelay =
            elapsed
            + (gitSignInIsWaiting()
                ? "Git may need a keychain prompt answered on this Mac"
                : "Xcode is waiting on packages or another build")
        updateDestinationStatus(recovering: false)
    }
    func resetOutput() {
        pausedOutput = nil
        outputHighlight = nil
        // Look again for files that weren't found, in case the project has changed.
        if sourceFiles.values.contains(where: { $0 == nil }) { sourceFiles = sourceFiles.filter { $0.value != nil } }
        historyLoad?.cancel()
        historyLoad = nil
        analysisLoad?.cancel()
        analysisLoad = nil
        outputSummary = nil
        detailText = nil
        detailActions = []
        outputText = ""
        outputOffset = 0
        follow = true
        outputVersion = -1
        outputRecordID = nil
        pageEnd = nil
        newerPages = []
    }
    func loadHistorySummary(_ record: BuildRecord) {
        historyLoad?.cancel()
        guard let store = manager?.store else { return }
        let url = URL(fileURLWithPath: record.logPath)
        guard Store.contains(url, in: store.state.appendingPathComponent("logs")) else { return }
        let reader = Task.detached {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var summary = BuildOutput()
            while let chunk = try file.read(upToCount: 64 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                summary.append(chunk)
            }
            summary.finish(at: record.finishedAt ?? Date())
            return summary
        }
        historyLoad = Task {
            do {
                let summary = try await withTaskCancellationHandler {
                    try await reader.value
                } onCancel: {
                    reader.cancel()
                }
                guard !Task.isCancelled, selectedRecord?.id == record.id else { return }
                outputSummary = summary
                findSourceFiles()
            } catch { if !Task.isCancelled { status = "Could not read complete log: \(error.localizedDescription)" } }
        }
    }
    /// Reads an analysis's issues off the main actor and compares them with the scheme's previous analysis.
    func loadAnalysis(_ record: BuildRecord) {
        guard let store = manager?.store else { return }
        let history = ActivityHistory(store: store, client: client)
        let reader = Task.detached { await history.analysis(of: record) }
        analysisLoad = Task {
            let results = await withTaskCancellationHandler {
                await reader.value
            } onCancel: {
                reader.cancel()
            }
            guard !Task.isCancelled else { return }
            analysisLoad = nil
            analysis = (record.id, results)
        }
    }
    /// The selected analysis's issues: compared with the previous analysis once loaded, and until then as its log
    /// lists them.
    var displayedAnalysis: AnalyzerResults? {
        guard let record = selectedRecord, record.operation == .analyze else { return nil }
        if let analysis, analysis.id == record.id, let results = analysis.results { return results }
        return AnalyzerResults(issues: outputSummary?.analyzerIssues ?? [])
    }
    func selectRecord(_ id: String) {
        cancelPending()
        selectedRecordID = id
        resetOutput()
        tick()
    }
    func move(_ amount: Int) {
        if showingDevices {
            let devices = visibleDevices
            let index = devices.firstIndex { $0.id == selectedDeviceID } ?? 0
            if !devices.isEmpty { selectedDeviceID = devices[min(devices.count - 1, max(0, index + amount))].id }
        } else if pane == 0 {
            let count = 3
            buildRow = ((buildRow + amount) % count + count) % count
        } else if pane == 1 {
            if cloudMode {
                let items = cloudPage.items
                let index = items.firstIndex { $0.id == selectedCloud?.id } ?? 0
                if index + amount >= items.count && !cloudPage.next.isEmpty {
                    refreshCloud(older: true)
                } else if !items.isEmpty {
                    selectCloud(items[min(items.count - 1, max(0, index + amount))].id)
                }
            } else {
                let index = records.firstIndex { $0.id == selectedRecord?.id } ?? 0
                if !records.isEmpty { selectRecord(records[min(records.count - 1, max(0, index + amount))].id) }
            }
        } else {
            if follow { pausedOutput = displayedText }
            let last = max(0, outputLines(width: outputWidth).count - outputHeight)
            let current = follow ? last : min(last, outputOffset)
            follow = false
            outputOffset = min(last, max(0, current + amount))
        }
    }
    func jump(last: Bool) {
        if showingDevices {
            selectedDeviceID = (last ? visibleDevices.last : visibleDevices.first)?.id
        } else if pane == 1 {
            if cloudMode, let run = last ? cloudPage.items.last : cloudPage.items.first {
                selectCloud(run.id)
            } else if let record = last ? records.last : records.first {
                selectRecord(record.id)
            }
        } else if pane == 2 {
            if !last && follow { pausedOutput = displayedText }
            if last { pausedOutput = nil }
            follow = last
            outputOffset = 0
            if last && !cloudMode && detailText == nil {
                pageEnd = nil
                newerPages = []
                outputVersion = -1
            }
        }
    }
    func logPage(older: Bool) {
        pausedOutput = nil
        guard !cloudMode, let record = selectedRecord, let store = manager?.store else { return }
        do {
            let end: UInt64?
            if older {
                if let pageEnd {
                    guard pageStart > 0 else {
                        status = "Beginning of log"
                        return
                    }
                    newerPages.append(pageEnd)
                    end = pageStart
                } else {
                    end = nil
                }
            } else {
                guard !newerPages.isEmpty else {
                    pageEnd = nil
                    follow = true
                    outputVersion = -1
                    tick()
                    status = "Following latest output"
                    return
                }
                end = newerPages.removeLast()
            }
            let page = try store.logPage(record, end: end)
            outputHighlight = nil
            pageStart = page.start
            pageEnd = page.end
            outputText = page.text
            raw = true
            detailText = nil
            follow = false
            outputOffset = 0
            if end == nil { outputVersion = -1 }
            status = "Log bytes \(page.start)...\(page.end)"
        } catch { status = error.localizedDescription }
    }
    func outputLines(width: Int) -> [OutputLine] {
        let text = displayedText
        if let cached = wrappedCache, cached.width == width, cached.text == text { return cached.lines }
        let lines = OutputFormatter.wrappedLines(text, width: max(1, width), limit: nil)
        wrappedCache = (text, width, lines)
        return lines
    }
    var displayedText: String {
        if let pausedOutput, !follow, !showingCloudSummary { return pausedOutput }
        if let detailText { return detailText }
        if unifiedLogShown && !cloudMode { return unifiedText }
        if cloudMode {
            guard let run = selectedCloud else { return cloudStatus }
            if cloudRaw, cloudDetails[run.id]?.complete == true {
                return cloudLogs[run.id] ?? (loading ? status : "Build logs aren't loaded.\n[r] Retry")
            }
            return cloudStatus + "\n\n" + cloudSummary(for: run)
        }
        guard let record = selectedRecord else {
            return
                "Ready when you are\n\n[b] Build  [r] Run  [t] Test\n[1] Choose a scheme and destination\n\n[2] Browse activity history\n[3] Read output and results\n[d] Manage simulators and devices\n[p] Manage packages\n\nPress ? for keyboard help."
        }
        if raw { return pageEnd == nil ? OutputFormatter.rawWindow(outputText) : outputText }
        if let title = record.operation?.packageTitle {
            let heading = "\(title) · \(record.container.name)\n\(record.statusLabel) · \(record.duration)"
            return heading + "\n\n" + (record.error ?? record.packageSummary ?? "Resolving packages…")
        }
        let flags = record.sanitizers.map { " · " + $0.label } ?? ""
        let header =
            ([record.scheme, record.simulator.label] + [record.configuration].compactMap { $0 }).joined(
                separator: " · ")
            + "\n\(record.statusLabel) · \(record.duration)\(flags)\n\n"
        var text =
            header
            + (outputSummary?.text(now: clock, phase: record.phase, analyzer: displayedAnalysis)
                ?? "Loading build summary...")
        if let section = record.archiveSection { text += "\n\n" + section }
        if let error = record.error, !error.isEmpty { text += "\n\n[\(record.statusLabel)] \(error)" }
        if !record.phase.active && record.resultBundlePath != nil && record.operation != .analyze {
            text += "\n\n[Enter] Results, rerun failures, coverage"
        }
        if record.operation == .discoverTests && record.phase == .succeeded {
            text += "\n\n[Enter] Choose a test to run"
        }
        return text
    }
    func showDetail(_ text: String, actions: [MenuItem] = []) {
        pausedOutput = nil
        outputHighlight = nil
        detailText = text
        detailActions = actions
        outputOffset = 0
        follow = false
        pane = 2
    }
    func showMenu(
        _ title: String, _ items: [MenuItem], nested: Bool = false, selectedID: String? = nil,
        promptKind: ProgramStatus.BlockedKind? = nil, promptMessage: String? = nil
    ) {
        cancelPending()
        if nested, let menu { menuParents.append(menu) } else { menuParents = [] }
        var next = MenuState(title: title, items: items, promptKind: promptKind, promptMessage: promptMessage)
        next.index = items.firstIndex { $0.id == selectedID } ?? 0
        menu = next
    }
    func closeMenu() {
        menu = nil
        menuParents = []
    }
    func back() {
        if textPrompt != nil && menu == nil {
            textPrompt = nil
            return
        }
        // The quit confirmation can open over the name form.
        if simulatorDraft != nil && menu == nil {
            if simulatorCreation != nil { cancelSimulatorCreation() } else { simulatorDraft = nil }
            return
        }
        if loading {
            cancelPending()
            return
        }
        if menu != nil {
            menu = menuParents.popLast()
            return
        }
        if showingDevices {
            if deviceQuery.isEmpty && !filteringDevices { showingDevices = false } else { clearDeviceFilter() }
            return
        }
        // A highlight whose line has scrolled out of the output is dropped without using up the Esc.
        if outputHighlight != nil {
            let visible = highlightedLocation != nil
            outputHighlight = nil
            if visible { return }
        }
        if let recording, detailText == recording.message || detailText == nil {
            stopRecording()
            return
        }
        guard detailText != nil else {
            if cloudMode { cancelCloudDetails() }
            return
        }
        pausedOutput = nil
        detailText = nil
        detailActions = []
        outputOffset = 0
        follow = true
    }
    func activateMenu() {
        guard let menu, menu.filtered.indices.contains(menu.index) else { return }
        let action = menu.filtered[menu.index].action
        action()
    }
    func openContainers(prompting: Bool = false) {
        showMenu(
            "Project or workspace",
            containers.map { value in
                MenuItem(value.name) {
                    self.closeMenu()
                    self.chooseContainer(value)
                }
            },
            promptKind: prompting ? .question : nil,
            promptMessage: prompting ? "Choose a project or workspace" : nil)
    }
    func destinationItems() -> [MenuItem] {
        destinations.map { value in
            MenuItem("\(value.label) · \(value.kindLabel) · \(value.state)", id: value.id, destination: value) {
                self.closeMenu()
                self.chooseDestination(value.id)
            }
        }
    }
    /// The scheme's default first, then the project's other configurations.
    func configurationItems() -> [MenuItem] {
        let fallback = schemeConfigurations.run
        var names = configurations.filter { $0 != fallback }
        // Keep a chosen configuration that the list doesn't have yet, such as while it loads.
        if let configuration, configuration != fallback, !names.contains(configuration) { names.append(configuration) }
        let first = MenuItem(fallback.map { "\($0) · scheme default" } ?? "Scheme default", id: "") {
            self.closeMenu()
            self.chooseConfiguration(nil)
        }
        return [first]
            + names.map { name in
                MenuItem(name, id: name) {
                    self.closeMenu()
                    self.chooseConfiguration(name)
                }
            }
    }
    func schemeItems() -> [MenuItem] {
        schemes.map { value in
            MenuItem(value, id: value) {
                self.closeMenu()
                self.chooseScheme(value)
            }
        }
    }
    func activate() {
        if showingDevices {
            openDeviceActions()
        } else if pane == 2, let location = highlightedLocation {
            openInEditor(file: location.file, line: location.line, column: location.column)
        } else if pane == 2, detailText != nil && !detailActions.isEmpty {
            showMenu("Result actions", detailActions)
        } else if pane == 0 {
            openBuildSetting(buildRow)
        } else if cloudMode {
            openArtifacts(resultsOnly: true)
        } else if let record = selectedRecord {
            if record.operation == .archive || record.operation == .export {
                openArchiveActivity(record)
            } else if record.operation?.packageTitle != nil {
                showPackages()
            } else {
                openTestActivity(record)
            }
        }
    }
    func openBuildSetting(_ row: Int) {
        pane = 0
        buildRow = row
        if cloudMode {
            openCloudSetting()
            return
        }
        switch row {
        case 0:
            showMenu("Scheme", schemeItems(), selectedID: scheme)
        case 1:
            refreshDestinations(force: destinations.isEmpty || retryInitialDestinations)
            showMenu("Destination", destinationItems(), selectedID: destinationID)
        default:
            guard !scheme.isEmpty else {
                status = "Choose a scheme first"
                return
            }
            showMenu("Configuration", configurationItems(), selectedID: configuration ?? "")
            refreshConfigurations()
        }
    }
    func toggleCoverage() {
        preferences.coverageDisabled[container.path] = coverage
        savePreferences()
        status = "Coverage \(coverage ? "on" : "off")"
    }
    func cancelSelected() {
        if loading {
            cancelPending()
        } else if cloudMode {
            cancelCloudDetails()
        } else if let record = selectedRecord {
            manager?.cancel(record.id)
        }
    }
    func cancelPending() {
        pending?.cancel()
        pending = nil
        pendingID = UUID()
        finishLoading()
    }
    private func finishLoading() {
        // Nothing replaced the title, so it would keep saying that the work is still going.
        if let loadingMessage, cloudNotice?.text == loadingMessage { cloudNotice = nil }
        loading = false
        loadingMessage = nil
    }
    func load(_ title: String, work: @escaping @MainActor () async throws -> Void) {
        cancelPending()
        let token = pendingID
        loading = true
        loadingMessage = title
        status = title
        syncTerminalStatus()
        pending = Task {
            defer {
                if token == pendingID {
                    finishLoading()
                    pending = nil
                    syncTerminalStatus()
                }
            }
            do { try await work() } catch {
                if !Task.isCancelled && token == pendingID {
                    status = error.localizedDescription
                    if showingDevices { deviceStatus = status }
                }
            }
        }
    }
    func openProject() {
        load("Opening Xcode...") { try await self.client.openInXcode(self.container.path) }
    }
    enum CacheScope { case project, others }
    /// Clears DerivedData off the main actor, then runs `next`. Slots a build is using are kept.
    func clearCache(_ scope: CacheScope, then next: (@MainActor () -> Void)? = nil) {
        guard cacheClearing == nil else {
            status = "Already clearing DerivedData"
            return
        }
        guard let store = manager?.store else { return }
        let cache = buildCache
        status = "Clearing DerivedData..."
        let work = Task.detached(priority: .utility) {
            scope == .project ? store.clearDerivedData() : cache?.clearAll(except: store) ?? BuildCache.Report()
        }
        // Not awaited at shutdown. Anything left half-deleted is in the trash, which the next prune empties.
        cacheClearing = Task {
            let report = await work.value
            cacheClearing = nil
            let kept = CacheCommand.kept(report)
            status =
                report.removed == 0 && kept.isEmpty
                ? "No DerivedData to clear"
                : "Cleared \(Self.bytes(report.freedBytes)) of DerivedData"
                    + (kept.isEmpty ? "" : ". " + kept.joined(separator: " "))
            refreshCacheSize()
            next?()
        }
    }
    nonisolated static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
    func copyOutput() {
        let text = OutputFormatter.sanitize(displayedText)
        status = copyToClipboard(text) ? "Copied output" : "Copy failed"
    }
    /// Copies where the selected run's crash report is, to open it in Console or attach it to a bug.
    func copyCrashReportPath() {
        guard let record = selectedRecord, record.phase == .crashed else {
            status = "The selected activity didn't crash"
            return
        }
        guard let path = record.crash?.reportPath else {
            status = "No crash report was found for this run"
            return
        }
        status = copyToClipboard(path) ? "Copied \(path)" : "Copy failed"
    }
    func information() {
        if showingDevices {
            showingDevices = false
            showDetail(
                deviceStatus + "\n\n"
                    + (selectedDevice.map { "\($0.label)\n\($0.platform) · \($0.state)\n\($0.id)" } ?? "No devices"))
            return
        }
        if cloudMode {
            showDetail(cloudInformation)
            return
        }
        showDetail(
            "\(container.path)\n\n\(cloudMode ? cloudStatus : status)\n\nScheme: \(scheme)\nDestination: \(destination?.label ?? "None")\nConfiguration: \(configurationLabel)\n\nLog: \(selectedRecord?.logPath ?? "None")\nResults: \(selectedRecord?.resultBundlePath ?? "None")"
                + (selectedRecord?.crash.map { "\nCrash report: \($0.reportPath ?? "None found")" } ?? "")
                + (selectedRecord?.archivePath.map { "\nArchive: \($0)" } ?? "")
                + (selectedRecord?.export.map { "\nExported: \($0.file ?? "Not yet")" } ?? "")
        )
    }
    /// Stops everything that keeps the interface drawing. SwiftTUI handles a signal only once no frame is due, which on
    /// a busy Mac may never happen while a spinner runs.
    func stopUpdating() {
        ending = true
        discovery?.cancel()
        destinationRefresh?.cancel()
    }
    func shutdown() async {
        shuttingDown = true
        if recording != nil { stopRecording() } else { captureTask?.cancel() }
        let background =
            [
                historyLoad, pending, discovery, destinationRefresh, cloudRefresh, cloudDetailTask, cacheSizeTask,
                deviceRefresh, simulatorCreation, sourceFileSearch, analysisLoad, configurationsLoad, watchTask,
                watchRestart,
            ].compactMap { $0 }
            + Array(queuedRequests.values) + Array(buildSettingsLoads.values)
        for task in background { task.cancel() }
        // Pruning is not awaited. Anything it leaves half-deleted is in the trash, which the next prune empties.
        cachePruning?.cancel()
        cancelPending()
        await captureTask?.value
        await finishUnifiedLogs()
        for task in background { await task.value }
        // Stopping simctl partway would leave the simulator half erased.
        await erasing?.task.value
        for manager in managers.values { await manager.shutdown() }
    }
}

enum OutputFormatter {
    static func sanitize(_ text: String) -> String {
        var plain = text
        if plain.withUTF8({ $0.contains(27) }) {
            plain = text.replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
                .replacingOccurrences(
                    of: "\u{1B}\\][^\u{7}\u{1B}]*(?:\u{7}|\u{1B}\\\\)", with: "", options: .regularExpression)
        }
        // ASCII controls cannot occur inside a multibyte UTF-8 scalar.
        func allowed(_ byte: UInt8) -> Bool { byte == 10 || byte == 9 || byte >= 32 && byte != 127 }
        guard !plain.withUTF8({ $0.allSatisfy(allowed) }) else { return plain }
        return plain.withUTF8 { String(decoding: $0.filter(allowed), as: UTF8.self) }
    }
    static func rawWindow(_ text: String) -> String {
        let lines = lines(text, limit: nil)
        var shortened = lines.count > 2000 || text.utf8.count >= 256 * 1024
        let visible = lines.suffix(2000).map { line in
            if line.utf8.count > 4096 {
                shortened = true
                return "[long line truncated] " + String(line.suffix(4096))
            }
            return line
        }.joined(separator: "\n")
        return (shortened ? "[Earlier output omitted from this window; [ / ] browse the complete log.]\n" : "")
            + visible
    }
    static func truncate(_ text: String, width: Int) -> String {
        guard text.count > max(0, width) else { return text }
        return String(text.prefix(max(0, width - 1))) + (width > 0 ? "…" : "")
    }
    static func lines(_ text: String, limit: Int? = 2000) -> [String] {
        var clean = sanitize(text)
        let lines = clean.withUTF8 { bytes -> [String] in
            // Sanitization leaves LF and the Unicode line breaks NEL, LS and PS.
            var rows: [String] = []
            var start = 0
            for i in bytes.indices {
                if bytes[i] == 10 {
                    rows.append(String(decoding: bytes[start..<i], as: UTF8.self))
                    start = i + 1
                } else if bytes[i] == 0xC2 && bytes[i...].starts(with: "\u{85}".utf8)
                    || bytes[i] == 0xE2
                        && (bytes[i...].starts(with: "\u{2028}".utf8) || bytes[i...].starts(with: "\u{2029}".utf8))
                {
                    return String(decoding: bytes, as: UTF8.self).components(separatedBy: .newlines)
                }
            }
            rows.append(String(decoding: bytes[start...], as: UTF8.self))
            return rows
        }
        guard let limit else { return lines }
        return lines.suffix(limit).map { String($0.prefix(4096)) }
    }
}
