import Foundation

public struct AppError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct Container: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case workspace, project }
    public var kind: Kind
    public var name: String
    public var path: String
    public var id: String { path }
    public var arguments: [String] { [kind == .workspace ? "-workspace" : "-project", path] }
    public init(kind: Kind, name: String, path: String) {
        self.kind = kind
        self.name = name
        self.path = path
    }
    public static func discover(in directory: URL) throws -> [Container] {
        try FileManager.default.contentsOfDirectory(
            at: directory.standardizedFileURL,
            includingPropertiesForKeys: [.isDirectoryKey]
        ).compactMap { url in
            guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { return nil }
            let kind: Kind
            switch url.pathExtension {
            case "xcworkspace": kind = .workspace
            case "xcodeproj": kind = .project
            default: return nil
            }
            return Container(kind: kind, name: url.lastPathComponent, path: url.path)
        }.sorted {
            $0.kind == $1.kind ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.kind == .workspace
        }
    }
}

public struct Destination: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var os = ""
    public var platform = ""
    public var state = ""
    public var deviceType: String? = nil
    public var physical: Bool? = nil
    public var isMac: Bool { platform == "macOS" }
    public var isSimulator: Bool { !isMac && physical != true }
    public var label: String { name + (os.isEmpty ? "" : " (\(os))") }
    public var kindLabel: String { isMac ? "Mac" : isSimulator ? "Simulator" : "Device" }
    enum CodingKeys: String, CodingKey {
        case id, name, platform, state, deviceType, physical
        case os = "os"
    }
    public init(
        id: String, name: String, os: String = "", platform: String = "", state: String = "", physical: Bool = false
    ) {
        self.id = id
        self.name = name
        self.os = os
        self.platform = platform
        self.state = state
        self.physical = physical
    }
}

public enum Phase: String, Codable, Sendable {
    case resolving, queued, building, testing, booting, installing, launching, running, succeeded, cancelled
    /// A run whose app crashed: a crash report was found for it, or a signal stopped it.
    case crashed
    case packageFailed = "package_failed"
    case buildFailed = "build_failed"
    case testFailed = "test_failed"
    case runFailed = "run_failed"
    public var active: Bool {
        switch self {
        case .resolving, .queued, .building, .testing, .booting, .installing, .launching, .running: true
        default: false
        }
    }
}

public enum Operation: String, Codable, Sendable {
    case build, run, test
    case discoverTests = "discover_tests"
    /// `xcodebuild archive` of the scheme, for a device platform or the Mac.
    case archive
    /// `xcodebuild -exportArchive` of an archive that lazyxcode made. It never uploads.
    case export
    /// Xcode's static analyzer, through the scheme's analyze action.
    case analyze
    case resolvePackages = "resolve_packages"
    case resolveStrictly = "resolve_strictly"
    case updatePackages = "update_packages"
    case resetPackageCache = "reset_package_cache"

    public var packageTitle: String? {
        switch self {
        case .resolvePackages: "Resolve packages"
        case .resolveStrictly: "Resolve strictly"
        case .updatePackages: "Update packages"
        case .resetPackageCache: "Reset package cache"
        default: nil
        }
    }

    public var isBuildRequest: Bool { self == .build || self == .test || self == .run || self == .analyze }
    /// Whether `lazyxcode last` and `activities` list it: builds, runs, tests, analyses, archives, and exports. Package
    /// actions and the test discovery behind the TUI's test picker are left out.
    public var isListedActivity: Bool { isBuildRequest || self == .archive || self == .export }
    /// Whether the configuration chosen for the scheme applies. Analyze and archive use the scheme's configuration for
    /// them, package actions build nothing, and an export signs an archive that is already built.
    public var usesChosenConfiguration: Bool {
        switch self {
        case .build, .run, .test, .discoverTests: true
        default: false
        }
    }
}

public struct Sanitizers: Codable, Equatable, Sendable {
    // Address and Thread require mutually exclusive runtimes.
    public enum Mode: String, Codable, Sendable {
        case address = "ASan"
        case thread = "TSan"
    }
    public var mode: Mode?
    public var undefinedBehavior: Bool

    public init(mode: Mode? = nil, undefinedBehavior: Bool = false) {
        self.mode = mode
        self.undefinedBehavior = undefinedBehavior
    }

    public var label: String {
        [mode?.rawValue, undefinedBehavior ? "UBSan" : nil].compactMap { $0 }.joined(separator: "+")
    }

    var arguments: [String] {
        var flags: [String] = []
        if mode == .address { flags += ["-enableAddressSanitizer", "YES"] }
        if mode == .thread { flags += ["-enableThreadSanitizer", "YES"] }
        if undefinedBehavior { flags += ["-enableUndefinedBehaviorSanitizer", "YES"] }
        return flags
    }
}

public struct BuildRecord: Codable, Identifiable, Sendable {
    public var id: String
    public var container: Container
    public var scheme: String
    /// The build configuration passed to xcodebuild, such as `Release`. Nil when the scheme's default was used
    /// without knowing its name, and for activities from before a configuration could be chosen.
    public var configuration: String? = nil
    // Retain the existing history key for all destination types.
    public var simulator: Destination
    public var phase: Phase = .queued
    public var operation: Operation? = .build
    public var packageSummary: String? = nil
    public var repetition: TestRepetition?
    public var testIterations: Int?
    public var testScope: String? = nil
    public var resultBundlePath: String? = nil
    public var enumerationPath: String? = nil
    public var coverage: Bool? = nil
    public var sanitizers: Sanitizers?
    public var testTargets: [String]? = nil
    public var startedAt: Date = Date()
    public var finishedAt: Date? = nil
    public var error: String? = nil
    public var derivedDataKey: String
    public var logPath: String
    /// The lazyxcode process running the activity, so other processes can tell it apart from one that crashed.
    public var processID: Int32? = ProcessInfo.processInfo.processIdentifier
    /// The app that a run installed, or that a command-line build reported.
    public var product: Product? = nil
    /// Who started the activity from outside the TUI, such as `cli`. The Activity pane shows it next to the activity.
    public var requester: String? = nil
    /// Why and where a run's app crashed.
    public var crash: CrashSummary? = nil
    /// Set on a run that launched an app an earlier activity built, without building it again.
    public var reuse: Reuse? = nil
    /// The archive that an archive activity makes, or that an export activity exports.
    public var archivePath: String? = nil
    /// What an export activity exports with, and where.
    public var export: ExportDetails? = nil
    public init(
        id: String = UUID().uuidString, container: Container, scheme: String,
        destination: Destination, operation: Operation, derivedData: String, logPath: String
    ) {
        self.id = id
        self.container = container
        self.scheme = scheme
        self.simulator = destination
        self.operation = operation
        self.derivedDataKey = derivedData
        self.logPath = logPath
    }
    public var duration: String {
        let seconds = max(0, Int((finishedAt ?? Date()).timeIntervalSince(startedAt)))
        return seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
    }
}

public struct TestCase: Identifiable, Hashable, Sendable {
    public var id: String
    public var identifier: String
    public var name: String
    public var result: String
    public var duration: String
    public struct Iteration: Hashable, Sendable {
        public var number: Int
        public var result: String
        public var duration: String
        public var failures: [Diagnostic]
        public var failed: Bool { TestCase.isFailure(result) }
    }
    public var iterations: [Iteration] = []
    public var flaky: Bool {
        iterations.contains(where: \.failed) && iterations.contains { $0.result == "Passed" }
    }
    /// Assertion failures from the result bundle, with their source locations when Xcode recorded them.
    public var failures: [Diagnostic] = []
    /// An expected failure, from `XCTExpectFailure` or `withKnownIssue`, isn't a failure.
    public var failed: Bool { Self.isFailure(result) }
    private static func isFailure(_ result: String) -> Bool {
        result.localizedCaseInsensitiveContains("fail") && !result.localizedCaseInsensitiveContains("expected")
    }
}

/// How a run used an app that an earlier activity built.
public enum Reuse: String, Codable, Sendable {
    /// Launched the installed app again.
    case relaunch
    /// Uninstalled the app, then installed and launched it.
    case reinstall
}

/// An app an earlier activity built, and the DerivedData slot it was built in.
public struct BuiltApp: Sendable {
    public var product: Product
    public var derivedData: String
    public init(product: Product, derivedData: String) {
        self.product = product
        self.derivedData = derivedData
    }
}

public struct Product: Codable, Hashable, Sendable {
    public var appPath: String
    public var bundleID: String
    public init(appPath: String, bundleID: String) {
        self.appPath = appPath
        self.bundleID = bundleID
    }
}
