import Foundation

/// Incremental summaries are independent of the bounded raw/console windows.
/// Progress markers use the Go log format so timings survive a restart.
public struct BuildOutput: Sendable {
    private struct Step: Sendable {
        var duration: TimeInterval = 0
        var started: Date?
    }
    private struct Suite: Sendable {
        var status = "running"
        var current = ""
        var passed = 0
        var failed = 0
        var duration: TimeInterval = 0
    }
    private static let definitions: [(String, [String])] = [
        (
            "Resolve packages",
            ["Resolve Package Graph", "Prepare packages", "ComputePackagePrebuildTargetDependencyGraph"]
        ),
        ("Plan build", ["ComputeTargetDependencyGraph"]),
        ("Prepare build", ["CreateBuildDescription", "CreateBuildDirectory"]),
        (
            "Compile resources",
            ["CompileAssetCatalog", "CompileStoryboard", "CompileXIB", "CompileMetalFile", "ProcessXCFramework"]
        ),
        (
            "Compile sources",
            ["SwiftDriver", "SwiftCompile", "SwiftEmitModule", "CompileSwift", "CompileC", "CompilePrecompiledHeader"]
        ),
        ("Link", ["Ld ", "Libtool ", "CreateUniversalBinary"]),
        ("Package", ["CopySwiftLibs", "ExtractAppIntentsMetadata", "GenerateDSYMFile", "Touch "]),
        ("Sign", ["CodeSign "]),
        ("Validate", ["Validate ", "RegisterExecutionPolicyException", "RegisterWithLaunchServices"]),
        // Last, since saved logs name steps by their index.
        ("Analyze", ["Analyze ", "AnalyzeShallow "]),
    ]
    private var pending: [UInt8] = []
    private var longLine = false
    /// Deduplicated compiler, linker, and test diagnostics in the order they first appeared.
    public private(set) var diagnostics: [Diagnostic] = []
    /// The static analyzer's warnings, which clang prints with the checker that found them. `diagnostics` has them too.
    /// Unlike `diagnostics`, every one up to `analyzerIssueLimit`, so an analysis can be compared with another.
    public private(set) var analyzerIssues: [AnalyzerIssue] = []
    /// Whether the log had more analyzer issues than `analyzerIssues` keeps.
    public private(set) var analyzerIssuesLimited = false
    static let analyzerIssueLimit = 10_000
    private var analyzerWarnings = Set<String>()
    private var seenDiagnostics = Set<String>()
    private var sanitizerReport: Diagnostic?
    private var locatedMessages = Set<String>()
    private var steps: [Int: Step] = [:]
    private var currentStep: Int?
    private var recordedProgress = false
    private var suites: [String: Suite] = [:]
    private var suiteOrder: [String] = []
    private var outcome = ""
    private var deployment: [String] = []
    private var console: [String] = []
    private var consoleBytes = 0
    private var running = false
    private var finished = false
    private var testing = false
    private var testsStarted = false
    private var testingCancelledByBuild = false
    /// The commands under "The following build commands failed:", while Xcode lists them.
    private var failedCommands: [String]?
    private var buildCommandFailed = false
    private var summaryLimited = false
    private var consoleLimited = false
    /// The crash section a crashed run records after the app's console output, as the Output pane shows it.
    private var crash: [String]?
    private var crashingNote: String?
    /// The source locations of the app's stack frames in the crash section, by the line that shows each one.
    public private(set) var crashLocations: [String: CodeLocation] = [:]
    public init() {}

    /// Whether a run's app started, so the rest of the output is its console.
    public var appStarted: Bool { running }

    /// Whether `xcodebuild test` stopped because the build failed, before any test started.
    public var buildFailedBeforeTests: Bool { (testingCancelledByBuild || buildCommandFailed) && !testsStarted }

    /// Returns timing records to persist alongside the original bytes.
    @discardableResult
    public mutating func append(_ data: Data, at now: Date = Date()) -> Data {
        var markers = Data()
        append(data, at: now) { _, marker in markers.append(contentsOf: marker.utf8) }
        return markers
    }

    /// Report each marker at its insertion index so live logs can copy unchanged bytes in bulk.
    mutating func append(_ data: Data, at now: Date, onMarker: (Data.Index, String) -> Void) {
        data.withUnsafeBytes { bytes in
            var start = 0
            for end in bytes.indices where bytes[end] == 10 {
                buffer(bytes[start..<end])
                let marker = consume(String(decoding: pending, as: UTF8.self), at: now)
                pending.removeAll(keepingCapacity: true)
                longLine = false
                start = end + 1
                if !marker.isEmpty { onMarker(data.startIndex + start, marker) }
            }
            if start < bytes.count { buffer(bytes[start...]) }
        }
    }

    private mutating func buffer(_ bytes: Slice<UnsafeRawBufferPointer>) {
        let remaining = 4096 - pending.count
        if bytes.count > remaining { longLine = true }
        pending.append(contentsOf: bytes.prefix(remaining))
    }

    @discardableResult
    public mutating func finish(at now: Date = Date()) -> Data {
        var markers = ""
        if !pending.isEmpty {
            markers += consume(String(decoding: pending, as: UTF8.self), at: now)
            pending.removeAll()
        }
        endFailedCommands()
        markers += finishStep(at: now)
        finished = true
        return Data(markers.utf8)
    }

    private mutating func finishStep(at now: Date) -> String {
        guard let index = currentStep, let start = steps[index]?.started else { return "" }
        steps[index]!.duration += max(0, now.timeIntervalSince(start))
        steps[index]!.started = nil
        currentStep = nil
        guard !recordedProgress else { return "" }
        return "[lazyxcode:step] done \(Int(steps[index]!.duration * 1000)) \(index) \(Self.definitions[index].0)\n"
    }

    private mutating func consume(_ raw: String, at now: Date) -> String {
        var plain = raw
        if plain.withUTF8({ $0.contains(27) }) {
            plain = raw.replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        }
        let line = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasPrefix("[lazyxcode:step]") {
            let parts = line.split(separator: " ", maxSplits: 4)
            if parts.count == 5, let value = Double(parts[2]), let index = Int(parts[3]),
                Self.definitions.indices.contains(index)
            {
                recordedProgress = true
                if parts[1] == "start" {
                    steps[index, default: Step()].started = Date(timeIntervalSince1970: value / 1000)
                    currentStep = index
                } else if parts[1] == "done" {
                    steps[index] = Step(duration: value / 1000)
                    if currentStep == index { currentStep = nil }
                }
            }
            return ""
        }
        if line.hasPrefix(CrashSummary.logMarker) {
            crash = ["  " + line.dropFirst(CrashSummary.logMarker.count).trimmingCharacters(in: .whitespaces)]
            crashingNote = nil
            return ""
        }
        if line == AppConsole.appExitedLine {
            crashingNote = "App exited. Looking for a crash report..."
            return ""
        }
        if line.hasPrefix("[lazyxcode ") || line.hasPrefix("[lazyxcode]") {
            endFailedCommands()
            crashingNote = nil
            if line.contains("] running") || line == "[lazyxcode] App console" {
                let marker = finishStep(at: now)
                running = true
                return marker
            }
            if line.contains("] testing") { testing = true }
            if line.contains("] succeeded") || line.contains("] cancelled") || line.contains("] build_failed")
                || line.contains("] test_failed") || line.contains("] run_failed") || line.contains("] crashed")
            {
                finished = true
                return finishStep(at: now)
            }
            if ["booting", "installing", "launching", "Build succeeded;", "Installing app", "Launching "].contains(
                where: line.contains)
            {
                if deployment.count < 8 { deployment.append(line) }
                return finishStep(at: now)
            }
            return ""
        }
        if crash != nil {
            // Frame lines keep their alignment.
            var kept = Substring(plain)
            while let last = kept.last, last.isWhitespace { kept = kept.dropLast() }
            recordCrash(String(kept))
            return ""
        }
        let sanitizer = observeSanitizer(line)
        if running {
            console.append(raw)
            consoleBytes += raw.utf8.count + 1
            consoleLimited = consoleLimited || longLine
            while console.count > 2000 || consoleBytes > 256 * 1024 {
                consoleBytes -= console.removeFirst().utf8.count + 1
                consoleLimited = true
            }
            return ""
        }
        if sanitizer { return "" }
        // Xcode lists the failed build commands after the outcome. Their names would restart build phases that
        // have finished, so they are kept apart from the build output.
        if failedCommands != nil {
            if line.isEmpty || line.range(of: #"^\(\d+ failures?\)$"#, options: .regularExpression) != nil {
                endFailedCommands()
            } else if failedCommands!.count < 64 {
                failedCommands!.append(line)
            }
            return ""
        }
        if line == "The following build commands failed:" {
            failedCommands = []
            return ""
        }
        if line == "Testing cancelled because the build failed." { testingCancelledByBuild = true }
        if let diagnostic = Self.diagnostic(line) {
            record(diagnostic)
            summaryLimited = summaryLimited || longLine
        }
        if line.hasPrefix("** ") || line.hasPrefix("✔ Test run with") || line.hasPrefix("✘ Test run with") {
            outcome = line
            return finishStep(at: now)
        }
        if line.hasPrefix("Test Suite '") || line.hasPrefix("Test Case '") || line.hasPrefix("◇")
            || line.hasPrefix("◆") || line.hasPrefix("✔") || line.hasPrefix("✘")
        {
            testing = true
            testsStarted = true
            observeTest(line)
            return finishStep(at: now)
        }
        guard !recordedProgress, !finished,
            let index = Self.definitions.firstIndex(where: { $0.1.contains(where: line.hasPrefix) }),
            index != currentStep
        else { return "" }
        let marker = finishStep(at: now)
        steps[index, default: Step()].started = now
        currentStep = index
        return marker
            + "[lazyxcode:step] start \(Int(now.timeIntervalSince1970 * 1000)) \(index) \(Self.definitions[index].0)\n"
    }

    /// A line of the crash section. A stack frame shows only its file's name, and links to the full path.
    private mutating func recordCrash(_ line: String) {
        guard crash!.count < 200, !line.isEmpty else { return }
        guard let at = line.range(of: " at /", options: .backwards),
            let colon = line[at.upperBound...].lastIndex(of: ":"),
            let number = Int(line[line.index(after: colon)...]), number > 0
        else {
            crash!.append("  " + line)
            return
        }
        let file = String(line[line.index(before: at.upperBound)..<colon])
        let shown = "  " + line[..<at.lowerBound] + " at " + URL(fileURLWithPath: file).lastPathComponent + ":\(number)"
        crash!.append(shown)
        crashLocations[shown] = CodeLocation(file: file, line: number)
    }

    /// Compiler and linker errors usually say what failed. When none did, the failed commands are the only clue.
    private mutating func endFailedCommands() {
        // Xcode also lists the test action itself, such as `Testing workspace App with scheme App`.
        guard
            let commands = failedCommands?.filter({
                $0.range(of: #"^Testing (project|workspace) .+ with scheme "#, options: .regularExpression) == nil
            })
        else { return }
        failedCommands = nil
        guard !commands.isEmpty else { return }
        buildCommandFailed = true
        guard !diagnostics.contains(where: { $0.severity != "warning" }) else { return }
        let shown = commands.prefix(3).joined(separator: "; ")
        record(
            Diagnostic(
                severity: "error",
                message: "Build commands failed: " + shown
                    + (commands.count > 3 ? "; and \(commands.count - 3) more" : ""),
                source: "Build"))
    }

    private mutating func updateSuite(_ name: String, _ update: (inout Suite) -> Void) {
        if suites[name] == nil {
            guard suites.count < 256 else {
                summaryLimited = true
                return
            }
            suiteOrder.append(name)
            suites[name] = Suite()
        }
        update(&suites[name]!)
    }
    private mutating func observeTest(_ line: String) {
        if let match = Self.matches(#"^Test Suite '(.+)' (started|passed|failed)"#, line) {
            updateSuite(match[0]) { $0.status = match[1] == "started" ? "running" : match[1] }
        } else if let match = Self.matches(
            #"^Test Case '[-+]\[(?:[^.]+\.)?([^ ]+) ([^]]+)\]' (started|passed|failed)(?: \(([0-9.]+) seconds\))?"#,
            line)
        {
            updateSuite(match[0]) { suite in
                suite.current = match[2] == "started" ? match[1] : ""
                if match[2] == "passed" { suite.passed += 1 }
                if match[2] == "failed" { suite.failed += 1 }
                if match.count > 3 { suite.duration += Double(match[3]) ?? 0 }
            }
        } else if let match = Self.matches(
            #"^[◇◆✔✘] Suite "?(.+?)"? (started|passed|failed)(?: after ([0-9.]+) seconds)?"#, line)
        {
            updateSuite(match[0]) { suite in
                suite.status = match[1] == "started" ? "running" : match[1]
                if match.count > 2 { suite.duration = Double(match[2]) ?? 0 }
            }
        } else if let match = Self.matches(#"^✘ Test .+ recorded an issue at (.+):(\d+):(\d+):\s+(.+)$"#, line) {
            record(
                Diagnostic(
                    file: match[0], line: Int(match[1]), column: Int(match[2]), severity: "error", message: match[3]),
                limited: false)
        }
    }

    /// Keeps the first copy of each diagnostic. Xcode repeats compiler errors without their location in its
    /// summary, so a copy without a location adds nothing when one with a location has the same message.
    private mutating func record(_ diagnostic: Diagnostic, limited: Bool = true) {
        let message = diagnostic.severity + "\0" + diagnostic.message
        if diagnostic.file == nil {
            guard !locatedMessages.contains(message) else { return }
        } else if !locatedMessages.contains(message),
            let index = diagnostics.firstIndex(where: {
                $0.file == nil && $0.severity == diagnostic.severity
                    && $0.message == diagnostic.message
            })
        {
            seenDiagnostics.remove(diagnostics.remove(at: index).compilerStyle)
        }
        guard seenDiagnostics.insert(diagnostic.compilerStyle).inserted else { return }
        // An analysis is compared with the issues it lists, so they aren't held to the shown diagnostics' limit.
        if diagnostic.severity == "warning", let (message, checker) = AnalyzerIssue.checker(in: diagnostic.message),
            !analyzerWarnings.contains(diagnostic.compilerStyle)
        {
            if analyzerIssues.count < Self.analyzerIssueLimit {
                analyzerWarnings.insert(diagnostic.compilerStyle)
                analyzerIssues.append(
                    AnalyzerIssue(
                        file: diagnostic.file, line: diagnostic.line, column: diagnostic.column, checker: checker,
                        message: message))
            } else {
                analyzerIssuesLimited = true
            }
        }
        if diagnostics.count < 256 {
            if diagnostic.file != nil { locatedMessages.insert(message) }
            diagnostics.append(diagnostic)
        } else {
            seenDiagnostics.remove(diagnostic.compilerStyle)
            if limited { summaryLimited = true }
        }
    }

    private static func matches(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return nil }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }
    /// Sanitizers print a header, stack frames and a SUMMARY, sometimes in separate reads.
    /// Show the header immediately, then upgrade it in place of the unlocated diagnostic.
    private mutating func observeSanitizer(_ line: String) -> Bool {
        guard sanitizerReport != nil || line.utf8.contains(UInt8(ascii: ":")) else { return false }
        if let range = line.range(of: "runtime error:", options: .literal),
            let location = Self.sanitizerLocation(String(line[..<range.lowerBound]))
        {
            let detail = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            let diagnostic = Diagnostic(
                file: location.file, line: location.line, column: location.column, severity: "error",
                message: "UndefinedBehaviorSanitizer: " + detail)
            record(diagnostic)
            sanitizerReport = diagnostic
            return true
        }
        var summary = false
        if line.contains("Sanitizer:"),
            let header = Self.matches(
                #"(?:^|\b(ERROR|WARNING|SUMMARY):\s+)((Address|Thread|UndefinedBehavior)Sanitizer:.+)"#, line)
        {
            summary = header[0] == "SUMMARY"
            if !summary || sanitizerReport?.message.hasPrefix(header[2] + "Sanitizer:") != true {
                sanitizerReport = Diagnostic(
                    severity: header[2] == "Thread" ? "warning" : "error", message: header[1], source: "Runtime")
            }
        } else {
            guard sanitizerReport != nil else { return false }
            if line.hasPrefix("Test Case ") || line.hasPrefix("Test Suite ") || line.hasPrefix("** ") {
                sanitizerReport = nil
            }
            guard line.hasPrefix("#"), sanitizerReport?.file == nil else { return false }
        }
        guard var report = sanitizerReport else { return false }
        if report.file == nil, let location = Self.sanitizerLocation(line) {
            report.file = location.file
            report.line = location.line
            report.column = location.column
        }
        record(report)
        sanitizerReport = summary ? nil : report
        return true
    }

    private static func sanitizerLocation(_ line: String) -> CodeLocation? {
        // Preserve paths from old logs even if the checkout is no longer present.
        if let location = CodeLocation.find(in: line, fileExists: { _ in true }) {
            return location.file.contains("/compiler-rt/") ? nil : location
        }
        guard let match = matches(#"(?:^|\s)([^\s:]+\.\w+):(\d+)(?::(\d+))?"#, line),
            let number = Int(match[1])
        else { return nil }
        return CodeLocation(file: match[0], line: number, column: Int(match[2]))
    }

    private static func diagnostic(_ line: String) -> Diagnostic? {
        // The diagnostic keywords are ASCII. Skip Unicode substring searches and regex work
        // for ordinary build lines, including compiler flags such as -warnings-as-errors.
        var lower = line.lowercased()
        let candidate = lower.withUTF8 { bytes in
            func contains(_ word: StaticString) -> Bool {
                memmem(bytes.baseAddress, bytes.count, word.utf8Start, word.utf8CodeUnitCount) != nil
            }
            return contains("error:") || contains("warning:") || bytes.starts(with: "ld:".utf8)
                || contains("undefined symbols") || contains("duplicate symbol")
                || contains("nonzero exit code")
        }
        guard candidate else { return nil }
        if let match = matches(#"^(.+):(\d+):(\d+):\s+(fatal error|error|warning):\s+(.+)$"#, line) {
            return Diagnostic(
                file: match[0], line: Int(match[1]), column: Int(match[2]), severity: match[3], message: match[4])
        }
        // XCTest reports assertion failures with a line but no column.
        if let match = matches(#"^(.+):(\d+):\s+(fatal error|error|warning):\s+(.+)$"#, line) {
            return Diagnostic(file: match[0], line: Int(match[1]), severity: match[2], message: match[3])
        }
        if lower.hasPrefix("ld:") {
            var message = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
            var severity = "error"
            for prefix in ["warning:", "error:"] where message.lowercased().hasPrefix(prefix) {
                severity = String(prefix.dropLast())
                message = message.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            }
            return Diagnostic(severity: severity, message: message, source: "Linker")
        }
        for fragment in [
            "undefined symbols for architecture", "duplicate symbol", "failed with a nonzero exit code",
        ] where lower.contains(fragment) {
            return Diagnostic(severity: "error", message: line, source: "Build")
        }
        for severity in ["fatal error", "error", "warning"] {
            if let range = lower.range(of: severity + ":"),
                range.lowerBound == lower.startIndex
                    || [" ", ":"].contains(lower[lower.index(before: range.lowerBound)])
            {
                var message = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
                var source = "Build"
                // `error: exportArchive: No signing certificate "iOS Distribution" found`.
                if message.hasPrefix("exportArchive") {
                    message = String(message.dropFirst("exportArchive".count))
                        .trimmingCharacters(in: CharacterSet(charactersIn: ": "))
                    source = "Export"
                }
                if isSigning(message) { source = "Signing" }
                return Diagnostic(severity: severity, message: message, source: source)
            }
        }
        return nil
    }
    /// Code signing problems, such as a missing team, profile, or certificate, which name no file.
    static func isSigning(_ message: String) -> Bool {
        let lower = " " + message.lowercased()
        return [" signing", "codesign", "code sign", "provisioning", "certificate", "development team", "profiles for"]
            .contains { lower.contains($0) }
    }

    /// The diagnostics that aren't the static analyzer's, which an analysis lists apart.
    public var compilerDiagnostics: [Diagnostic] {
        analyzerWarnings.isEmpty ? diagnostics : diagnostics.filter { !analyzerWarnings.contains($0.compilerStyle) }
    }

    /// One entry per build phase, in build order, including time spent so far in an unfinished phase.
    public func stepTimings(now: Date = Date()) -> [StepTiming] {
        steps.keys.sorted().map { index in
            let step = steps[index]!
            let elapsed = step.started.map { finished ? 0 : max(0, now.timeIntervalSince($0)) } ?? 0
            return StepTiming(name: Self.definitions[index].0, seconds: step.duration + elapsed)
        }
    }

    public static func duration(_ value: TimeInterval) -> String {
        let value = max(0, value)
        if value < 1 { return "\(Int((value * 1000).rounded()))ms" }
        if value < 60 { return String(format: "%.1fs", value) }
        return String(format: "%dm%02ds", Int(value) / 60, Int(value) % 60)
    }
    /// The concise summary.
    ///
    /// - Parameter analyzer: For an analysis, its issues, which are listed apart from the compiler's diagnostics.
    public func text(now: Date = Date(), phase: Phase? = nil, analyzer: AnalyzerResults? = nil) -> String {
        var lines: [String] = []
        if !steps.isEmpty {
            lines.append(testing && !buildFailedBeforeTests ? "BUILD PREPARATION" : "BUILD STEPS")
            for index in steps.keys.sorted() {
                let step = steps[index]!
                let active = step.started != nil && !finished && phase?.active != false
                let elapsed = active ? max(0, now.timeIntervalSince(step.started!)) : 0
                let name = Self.definitions[index].0.padding(toLength: 23, withPad: " ", startingAt: 0)
                lines.append("  \(active ? "●" : "✓") \(name) \(Self.duration(step.duration + elapsed))")
            }
        }
        if testing && !buildFailedBeforeTests {
            let visible = suiteOrder.filter { name in
                let aggregate =
                    ["all tests", "selected tests"].contains(name.lowercased()) || name.hasSuffix(".xctest")
                return !aggregate || suites[name]!.passed + suites[name]!.failed > 0
            }
            if !lines.isEmpty { lines.append("") }
            lines.append("TEST SUITES (\(visible.count))")
            if visible.isEmpty { lines.append("  ● Waiting for test suites...") }
            for name in visible {
                let suite = suites[name]!
                let complete = finished || phase?.active == false
                let status =
                    suite.failed > 0
                    ? "failed"
                    : suite.status == "running" && complete
                        ? (phase == .succeeded ? "passed" : "stopped") : suite.status
                let marker = status == "failed" ? "✗" : status == "passed" ? "✓" : status == "stopped" ? "○" : "●"
                let counts =
                    suite.passed + suite.failed > 0
                    ? "\(suite.passed) passed" + (suite.failed > 0 ? ", \(suite.failed) failed" : "") : status
                lines.append(
                    "  \(marker) \(name)  \(counts)" + (suite.duration > 0 ? "  \(Self.duration(suite.duration))" : ""))
                if !suite.current.isEmpty && !complete { lines.append("      ↳ \(suite.current)") }
            }
        }
        let diagnostics = analyzer == nil ? diagnostics : compilerDiagnostics
        if !diagnostics.isEmpty {
            lines += ["", "DIAGNOSTICS (\(diagnostics.count))"] + diagnostics.map { "  " + $0.summary }
        }
        if let analyzer { lines += [""] + analyzer.lines(active: phase?.active == true) }
        if !deployment.isEmpty { lines += ["", "DEPLOYMENT"] + deployment.map { "  " + $0 } }
        if !outcome.isEmpty { lines += ["", outcome] }
        if summaryLimited { lines.append("[Summary limit reached; see the complete log for remaining details.]") }
        if running {
            lines += ["", "APP CONSOLE"]
            if consoleLimited || longLine {
                lines.append("[Earlier console output omitted; browse the complete log with [ / ].]")
            }
            var console = console[...]
            // The blank line before lazyxcode's look for a crash report isn't the app's.
            if crash != nil || crashingNote != nil { while console.last?.isEmpty == true { console.removeLast() } }
            lines += console
            if !pending.isEmpty { lines.append(String(decoding: pending, as: UTF8.self)) }
            if console.isEmpty && pending.isEmpty && crash == nil { lines.append("  Waiting for app output...") }
        }
        if let crashingNote, phase?.active != false { lines += ["", crashingNote] }
        if let crash { lines += ["", "CRASH"] + crash }
        return lines.isEmpty
            ? "Waiting for build activity..." : lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }
}

public struct StepTiming: Codable, Hashable, Sendable {
    public var name: String
    public var seconds: TimeInterval
    public init(name: String, seconds: TimeInterval) {
        self.name = name
        self.seconds = seconds
    }
}

/// A compiler, linker, or test failure from a build log.
public struct Diagnostic: Codable, Hashable, Sendable {
    /// The path as Xcode printed it, usually absolute. Nil for diagnostics without a source location.
    public var file: String?
    public var line: Int?
    public var column: Int?
    /// `error`, `warning`, or `fatal error`.
    public var severity: String
    public var message: String
    /// What reported a diagnostic without a file, such as `Linker`. Shown in the TUI only.
    var source: String?
    enum CodingKeys: String, CodingKey { case file, line, column, severity, message }
    public init(
        file: String? = nil, line: Int? = nil, column: Int? = nil, severity: String, message: String,
        source: String? = nil
    ) {
        self.file = file
        self.line = line
        self.column = column
        self.severity = severity
        self.message = message
        self.source = source
    }
    /// `path:line:col: severity: message`, the format compilers and editors use, or `severity: message`.
    public var compilerStyle: String {
        guard let file else { return "\(severity): " + (source == "Linker" ? "ld: " : "") + message }
        return [file, line.map(String.init), column.map(String.init)].compactMap { $0 }.joined(separator: ":")
            + ": \(severity): \(message)"
    }
    /// The short form in the TUI's Output pane, which names only the file.
    public var summary: String {
        guard let file else { return "\(severity): \(source ?? "Build") — \(message)" }
        let location = [
            URL(fileURLWithPath: file).lastPathComponent, line.map(String.init), column.map(String.init),
        ].compactMap { $0 }.joined(separator: ":")
        return "\(severity): \(location) — \(message)"
    }
}
