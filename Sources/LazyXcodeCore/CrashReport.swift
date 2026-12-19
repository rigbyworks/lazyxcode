import Foundation

/// Why and where a run's app crashed, from the crash report macOS wrote, or from how its process ended when no
/// report appeared. `lazyxcode last --json` reports it as `crash`.
public struct CrashSummary: Codable, Hashable, Sendable {
    public struct Frame: Codable, Hashable, Sendable {
        /// The frame's number in the crashed thread's stack, 0 for the innermost.
        public var index: Int
        /// The binary the frame's code is in, such as `App.debug.dylib` or `libswiftCore.dylib`.
        public var image: String
        public var symbol: String?
        /// The source file, an absolute path when symbolication found one.
        public var file: String?
        public var line: Int?
        /// The frame is in the app's own code: a binary inside the app bundle.
        public var inApp: Bool
        public init(
            index: Int, image: String, symbol: String? = nil, file: String? = nil, line: Int? = nil,
            inApp: Bool = false
        ) {
            self.index = index
            self.image = image
            self.symbol = symbol
            self.file = file
            self.line = line
            self.inApp = inApp
        }
        /// `/path/File.swift:12` when the file is known.
        var location: String? {
            guard let file, let line, line > 0 else { return nil }
            return "\(file):\(line)"
        }
    }

    /// The Mach exception with its signal, such as `EXC_BAD_ACCESS (SIGSEGV)`.
    public var exceptionType: String?
    /// More about the exception, such as `KERN_INVALID_ADDRESS at 0x0000000000000000`.
    public var exceptionSubtype: String?
    /// Why the process was ended, such as `Namespace SIGNAL, Code 5, Trace/BPT trap: 5`.
    public var terminationReason: String?
    /// Messages the app or a library left for the crash report, such as an uncaught exception's reason.
    public var messages: [String]?
    /// The number of the thread that crashed.
    public var crashedThread: Int?
    /// The crashed thread's name or queue, or `Last exception backtrace` when the frames are where an uncaught
    /// exception was thrown.
    public var threadName: String?
    /// The crashed thread's stack, innermost first.
    public var frames: [Frame]
    /// The crash report. Nil when none appeared.
    public var reportPath: String?
    /// How the app's process ended, such as `signal 11 (SIGSEGV)`, when lazyxcode knows.
    public var exitStatus: String?

    public init(
        exceptionType: String? = nil, exceptionSubtype: String? = nil, terminationReason: String? = nil,
        messages: [String]? = nil, crashedThread: Int? = nil, threadName: String? = nil, frames: [Frame] = [],
        reportPath: String? = nil, exitStatus: String? = nil
    ) {
        self.exceptionType = exceptionType
        self.exceptionSubtype = exceptionSubtype
        self.terminationReason = terminationReason
        self.messages = messages
        self.crashedThread = crashedThread
        self.threadName = threadName
        self.frames = frames
        self.reportPath = reportPath
        self.exitStatus = exitStatus
    }

    /// The deepest frame in the app's own code, where a crash usually starts to be the app's fault.
    public var appFrame: Frame? { frames.first(where: \.inApp) }

    /// One line for the Activity pane and the run's error, such as `EXC_BREAKPOINT (SIGTRAP) at ContentView.swift:9`.
    public var headline: String {
        let reason = exceptionType ?? exitStatus ?? "Unknown crash"
        guard let frame = appFrame, let file = frame.file, let line = frame.line, line > 0 else {
            return appFrame?.symbol.map { "\(reason) in \($0)" } ?? reason
        }
        return "\(reason) at \(URL(fileURLWithPath: file).lastPathComponent):\(line)"
    }

    /// The most frames shown. A crash in the app's code shows a few frames past its outermost app frame.
    static let shownFrames = 40

    /// The crash as `lazyxcode run` and `last` print it and as it's recorded in the activity log: what happened,
    /// the crashed thread's stack with the app's frames marked `▸`, and where the report is.
    public var detailLines: [String] {
        var lines: [String] = []
        if let exceptionSubtype { lines.append("Exception: " + exceptionSubtype) }
        if let terminationReason { lines.append("Termination: " + terminationReason) }
        if exceptionType != nil, let exitStatus { lines.append("Exit status: " + exitStatus) }
        for message in messages ?? [] {
            lines += message.split(whereSeparator: \.isNewline).prefix(8).map { "Message: " + $0 }
        }
        if !frames.isEmpty {
            let thread = crashedThread.map { "Thread \($0) crashed" } ?? "Crashed thread"
            lines.append(
                threadName == Self.exceptionBacktrace
                    ? Self.exceptionBacktrace + ":" : thread + (threadName.map { " (\($0))" } ?? "") + ":")
            let lastApp = frames.lastIndex(where: \.inApp)
            let count = min(frames.count, Self.shownFrames, max(lastApp.map { $0 + 4 } ?? 16, 12))
            let shown = frames.prefix(count)
            let width = min(32, shown.map(\.image.count).max() ?? 0)
            let numbers = String(shown.last?.index ?? 0).count
            for frame in shown {
                let number = String(frame.index)
                var line =
                    (frame.inApp ? "▸ " : "  ") + String(repeating: " ", count: max(0, numbers - number.count))
                    + number + "  "
                    + frame.image.padding(toLength: max(width, frame.image.count), withPad: " ", startingAt: 0)
                    + "  " + (frame.symbol ?? "???")
                if let location = frame.location { line += " at " + location }
                lines.append(line)
            }
            if frames.count > count { lines.append("  … \(frames.count - count) more frames in the report") }
        }
        if let reportPath {
            lines.append("Crash report: " + reportPath)
        } else {
            lines.append("No crash report found.")
        }
        return lines
    }

    /// What the activity log records after the app's console output. `BuildOutput` reads it back as the CRASH
    /// section of the Output pane.
    public var logText: String {
        ([Self.logMarker + " " + (exceptionType ?? exitStatus ?? "unknown")] + detailLines).joined(separator: "\n")
            + "\n"
    }

    /// Starts the crash section in an activity log.
    static let logMarker = "[lazyxcode] App crashed:"
    static let exceptionBacktrace = "Last exception backtrace"
}

/// How a run's app process ended, as far as lazyxcode can tell.
public enum AppEnding: Hashable, Sendable {
    /// lazyxcode started the process and saw its exit status.
    case exited(Int32)
    /// A signal stopped the process lazyxcode started.
    case signaled(Int32)
    /// The app ran outside lazyxcode's process tree, as on a simulator or a Mac app opened through Launch Services,
    /// so only a crash report can tell whether it crashed.
    case unknown

    /// Whether the exit status alone shows a crash: a signal other than the ones that quit apps, such as SIGTERM
    /// from `kill` or another run replacing the app, and SIGKILL from Force Quit.
    var crashed: Bool {
        guard case .signaled(let signal) = self else { return false }
        return ![SIGTERM, SIGKILL, SIGINT, SIGHUP].contains(signal)
    }

    var exitStatus: String? {
        switch self {
        case .exited(let status): "exit \(status)"
        case .signaled(let signal): CommandSignaled.describe(signal)
        case .unknown: nil
        }
    }
}

/// Where lazyxcode looks for crash reports, and how long it waits for one after a run's app exits.
public struct CrashReportSettings: Sendable {
    /// The folder macOS writes crash reports to. Nil turns crash detection off.
    public var directory: URL?
    /// How long to wait for a report when a signal stopped the app.
    public var signaledWait: Duration
    /// How long to wait for a report when the app's exit status is unknown, as on a simulator. Each run that ends
    /// on its own waits this long, so it's shorter.
    public var unknownWait: Duration
    public var pollInterval: Duration

    public init(
        directory: URL?, signaledWait: Duration = .seconds(10), unknownWait: Duration = .seconds(5),
        pollInterval: Duration = .milliseconds(250)
    ) {
        self.directory = directory
        self.signaledWait = signaledWait
        self.unknownWait = unknownWait
        self.pollInterval = pollInterval
    }

    /// `~/Library/Logs/DiagnosticReports`, where both Mac and simulator apps' reports land.
    public static let standard = CrashReportSettings(
        directory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Logs/DiagnosticReports"))
    public static let disabled = CrashReportSettings(directory: nil)
}

/// A crash report (`.ips`): a line of JSON about the report, then the crash as one JSON document.
struct CrashReport {
    struct Image {
        var name: String
        var path: String
        var uuid: String
        var arch: String
    }
    struct RawFrame {
        var imageIndex: Int?
        var imageOffset: UInt64
        var symbol: String?
        var symbolLocation: Int?
        var sourceFile: String?
        var sourceLine: Int?
    }

    var path: String
    var bundleID: String
    var processName: String
    /// The crashed process's executable. macOS replaces parts of it with `*`, and a home folder with `/Users/USER`.
    var processPath: String
    var pid: Int32?
    var launched: Date?
    var captured: Date?
    var exceptionType: String?
    var exceptionSubtype: String?
    var terminationReason: String?
    var messages: [String]
    var crashedThread: Int?
    var threadName: String?
    var frames: [RawFrame]
    var images: [Image]

    /// Nil for a report of something other than a crash, such as a hang or a resource report.
    init?(data: Data, path: String) {
        guard let newline = data.firstIndex(of: UInt8(ascii: "\n")),
            let header = try? JSONValue.decode(Data(data[..<newline])),
            header["bug_type"].string == "309",
            let body = try? JSONValue.decode(Data(data[data.index(after: newline)...]))
        else { return nil }
        self.path = path
        let bundle = body["bundleInfo"]["CFBundleIdentifier"].string
        bundleID = bundle.isEmpty ? header["bundleID"].string : bundle
        processName = body["procName"].string.isEmpty ? header["name"].string : body["procName"].string
        processPath = body["procPath"].string
        pid = body["pid"].int.map(Int32.init)
        launched = Self.date(body["procLaunch"].string)
        captured = Self.date(body["captureTime"].string)

        let exception = body["exception"]
        if !exception["type"].string.isEmpty {
            exceptionType =
                exception["type"].string
                + (exception["signal"].string.isEmpty ? "" : " (\(exception["signal"].string))")
        }
        exceptionSubtype = exception["subtype"].string.isEmpty ? nil : exception["subtype"].string
        let termination = body["termination"]
        if !termination["namespace"].string.isEmpty {
            var parts = ["Namespace " + termination["namespace"].string]
            if let code = termination["code"].int { parts.append("Code \(code)") }
            if !termination["indicator"].string.isEmpty { parts.append(termination["indicator"].string) }
            terminationReason = parts.joined(separator: ", ")
            let reasons = termination["reasons"].array.map(\.string).filter { !$0.isEmpty }
            if !reasons.isEmpty { terminationReason! += " · " + reasons.joined(separator: " · ") }
        }
        // An uncaught exception's name and reason, then messages by library, such as `abort() called`.
        let reason = body["exceptionReason"]
        let composed = reason["composed_message"].string
        messages =
            (composed.isEmpty ? [] : [(reason["name"].string.isEmpty ? "" : reason["name"].string + ": ") + composed])
            + body["asi"].object.keys.sorted().flatMap { body["asi"][$0].array.map(\.string) }.filter { !$0.isEmpty }

        images = body["usedImages"].array.map {
            Image(name: $0["name"].string, path: $0["path"].string, uuid: $0["uuid"].string, arch: $0["arch"].string)
        }
        func frames(_ value: JSONValue) -> [RawFrame] {
            value.array.map { frame in
                RawFrame(
                    imageIndex: frame["imageIndex"].int, imageOffset: UInt64(max(0, frame["imageOffset"].int ?? 0)),
                    symbol: frame["symbol"].string.isEmpty ? nil : frame["symbol"].string,
                    symbolLocation: frame["symbolLocation"].int,
                    sourceFile: frame["sourceFile"].string.isEmpty ? nil : frame["sourceFile"].string,
                    sourceLine: frame["sourceLine"].int)
            }
        }
        crashedThread = body["faultingThread"].int
        // An uncaught exception crashes in abort(). Where it was thrown is more use.
        let exceptionFrames = frames(body["lastExceptionBacktrace"])
        if !exceptionFrames.isEmpty {
            self.frames = exceptionFrames
            threadName = CrashSummary.exceptionBacktrace
        } else if let index = crashedThread, body["threads"].array.indices.contains(index) {
            let thread = body["threads"].array[index]
            self.frames = frames(thread["frames"])
            let name = thread["name"].string.isEmpty ? thread["queue"].string : thread["name"].string
            threadName = name.isEmpty ? nil : name
        } else {
            self.frames = []
        }
    }

    /// `2026-12-19 02:59:31.7265 -0600`.
    static func date(_ text: String) -> Date? {
        let parts = text.split(separator: " ")
        guard parts.count == 3 else { return nil }
        let time = parts[1].split(separator: ".", maxSplits: 1)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        guard let whole = formatter.date(from: "\(parts[0]) \(time[0]) \(parts[2])") else { return nil }
        let fraction = time.count == 2 ? Double("0." + time[1]) ?? 0 : 0
        return whole.addingTimeInterval(fraction)
    }

    /// Whether this report is of the app a run launched at `launchedAt`: the same bundle ID, a process started
    /// between the launch and `endedAt`, when the run saw the app end, and the app's executable on that
    /// destination. Other copies of an app, such as one built in another checkout, run on another simulator, or
    /// launched by a later run that replaced this run's copy, crash in other places or later.
    func matches(_ product: Product, on destination: Destination, launchedAt: Date, endedAt: Date = .distantFuture)
        -> Bool
    {
        guard bundleID == product.bundleID,
            let started = launched ?? captured, started >= launchedAt.addingTimeInterval(-2)
        else { return false }
        // The capture time is later than the launch, so only the launch time can rule out a later copy. A copy that
        // crashed before this launch, such as a previous run's that crashed on launch, is an earlier run's.
        if let launched, launched > endedAt { return false }
        if let captured, captured < launchedAt { return false }
        let bundle = URL(fileURLWithPath: product.appPath).lastPathComponent
        if destination.isSimulator {
            return processPath.contains("/Devices/\(destination.id)/") && processPath.contains("/\(bundle)/")
        }
        guard destination.isMac else { return false }
        // An iOS app on a Mac runs from a copy of its bundle that macOS makes, and has no Contents folder.
        let iOSApp =
            FileManager.default.fileExists(atPath: product.appPath)
            && !FileManager.default.fileExists(atPath: product.appPath + "/Contents")
        return Self.path(processPath, matches: product.appPath) || iOSApp && processPath.contains("/\(bundle)/")
    }

    /// Whether a redacted executable path from a report is inside the app bundle at `appPath`.
    static func path(_ reported: String, matches appPath: String) -> Bool {
        let bundle = URL(fileURLWithPath: appPath).lastPathComponent
        guard let range = reported.range(of: "/" + bundle + "/", options: .backwards) else { return false }
        let reportedBundle = String(reported[..<range.lowerBound]) + "/" + bundle
        // A process's path has symlinks resolved, such as /private/tmp for /tmp, when Launch Services opened it.
        // `resolvingSymlinksInPath()` would drop /private again.
        var resolved = appPath
        if let real = realpath(appPath, nil) {
            resolved = String(cString: real)
            free(real)
        }
        // Each `*` stands for any part of the path, and `USER` for the home folder's name.
        let pattern =
            "^"
            + reportedBundle.replacingOccurrences(of: "/Users/USER/", with: "/Users/\u{0}/")
            .components(separatedBy: "*").map(NSRegularExpression.escapedPattern(for:)).joined(separator: ".*")
            .replacingOccurrences(of: "\u{0}", with: "[^/]+") + "$"
        return [appPath, resolved].contains { $0.range(of: pattern, options: .regularExpression) != nil }
    }

    /// The frames, with images inside the app bundle marked as the app's own.
    func summaryFrames(appBundle: String) -> [CrashSummary.Frame] {
        frames.prefix(256).enumerated().map { index, frame in
            let image = frame.imageIndex.flatMap { images.indices.contains($0) ? images[$0] : nil }
            var symbol = frame.symbol
            if let value = symbol, let offset = frame.symbolLocation, offset > 0, frame.sourceLine == nil {
                symbol = "\(value) + \(offset)"
            }
            let file = frame.sourceFile.flatMap { $0.hasPrefix("/<") ? nil : $0 }
            return CrashSummary.Frame(
                index: index, image: image?.name ?? "???", symbol: symbol, file: file,
                line: file == nil ? nil : frame.sourceLine,
                inApp: image.map { $0.path.contains("/\(appBundle)/") } ?? false)
        }
    }
}

extension XcodeClient {
    /// Looks for the crash report of a run's app after the app exited, and symbolicates the app's frames in it.
    ///
    /// Returns nil when the app exited normally, or when no report appeared and its exit status is unknown or a
    /// signal that quits apps, such as Force Quit's SIGKILL. When another signal stopped the app and no report
    /// appeared, the summary has only the exit status.
    ///
    /// - Parameter endedAt: When the run saw the app end. A copy of the app launched after that is another run's.
    public func crash(
        of product: Product, on destination: Destination, launchedAt: Date, endedAt: Date, ending: AppEnding
    ) async throws -> CrashSummary? {
        guard Self.mightHaveCrashed(on: destination, ending: ending), let directory = crashReports.directory else {
            return nil
        }
        let wait = ending.crashed ? crashReports.signaledWait : crashReports.unknownWait
        let clock = ContinuousClock()
        let deadline = clock.now + wait
        var examined = Set<String>()
        while true {
            if let report = Self.findCrashReport(
                in: directory, of: product, on: destination, launchedAt: launchedAt, endedAt: endedAt,
                examined: &examined)
            {
                return await summary(of: report, product: product, ending: ending)
            }
            guard clock.now < deadline else { break }
            try await Task.sleep(for: crashReports.pollInterval)
        }
        return ending.crashed ? CrashSummary(exitStatus: ending.exitStatus) : nil
    }

    /// Whether lazyxcode should look for a crash report. A physical device keeps its reports until it syncs.
    public static func mightHaveCrashed(on destination: Destination, ending: AppEnding) -> Bool {
        guard destination.isSimulator || destination.isMac else { return false }
        if case .exited = ending { return false }
        return true
    }

    /// The newest report in `directory` of the app a run launched.
    static func findCrashReport(
        in directory: URL, of product: Product, on destination: Destination, launchedAt: Date,
        endedAt: Date = .distantFuture, examined: inout Set<String>
    ) -> CrashReport? {
        let since = launchedAt.addingTimeInterval(-2)
        guard
            let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles)
        else { return nil }
        let candidates = files.filter { url in
            guard url.pathExtension == "ips", !examined.contains(url.path),
                let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            else { return false }
            return modified >= since
        }
        var found: CrashReport?
        for url in candidates {
            // A report still being written doesn't parse yet, so it's read again next time.
            guard let data = try? Data(contentsOf: url) else { continue }
            let path = directory.appendingPathComponent(url.lastPathComponent).path
            guard let report = CrashReport(data: data, path: path) else {
                if data.last == UInt8(ascii: "}") { examined.insert(url.path) }
                continue
            }
            examined.insert(url.path)
            guard report.matches(product, on: destination, launchedAt: launchedAt, endedAt: endedAt) else { continue }
            if found == nil || (report.captured ?? .distantPast) > (found?.captured ?? .distantPast) { found = report }
        }
        return found
    }

    /// The report as a summary, with the frames in the app's binaries symbolicated against the local build.
    func summary(of report: CrashReport, product: Product, ending: AppEnding) async -> CrashSummary {
        let bundle = URL(fileURLWithPath: product.appPath).lastPathComponent
        var frames = report.summaryFrames(appBundle: bundle)
        let symbolicated = await symbolicate(report, product: product)
        for index in frames.indices {
            guard let symbol = symbolicated[index] else { continue }
            frames[index].symbol = symbol.symbol
            if let file = symbol.file {
                frames[index].file = file
                frames[index].line = symbol.line
            }
        }
        return CrashSummary(
            exceptionType: report.exceptionType, exceptionSubtype: report.exceptionSubtype,
            terminationReason: report.terminationReason, messages: report.messages.isEmpty ? nil : report.messages,
            crashedThread: report.crashedThread, threadName: report.threadName, frames: frames,
            reportPath: report.path, exitStatus: ending.exitStatus)
    }

    struct Symbol: Equatable {
        var symbol: String
        var file: String?
        var line: Int?
    }

    /// Runs `atos` on the app's own binaries for the frames in them, by frame index. Debug builds keep their debug
    /// information in DerivedData, which a dSYM or the binary itself points to, so `atos` finds full source paths
    /// that the report doesn't have.
    func symbolicate(_ report: CrashReport, product: Product) async -> [Int: Symbol] {
        let bundle = URL(fileURLWithPath: product.appPath).lastPathComponent
        var byImage: [Int: [Int]] = [:]
        for (index, frame) in report.frames.prefix(256).enumerated() {
            guard let image = frame.imageIndex, report.images.indices.contains(image),
                report.images[image].path.contains("/\(bundle)/")
            else { continue }
            byImage[image, default: []].append(index)
        }
        var result: [Int: Symbol] = [:]
        for (imageIndex, frameIndexes) in byImage.sorted(by: { $0.key < $1.key }) {
            let image = report.images[imageIndex]
            guard let binary = await localBinary(for: image, product: product) else { continue }
            // A return address is just past its call, which can be on the next line.
            let offsets = frameIndexes.map { index in
                let offset = report.frames[index].imageOffset
                return "0x" + String(index == 0 || offset == 0 ? offset : offset - 1, radix: 16)
            }
            var arguments = ["atos", "--fullPath", "-o", binary]
            if !image.arch.isEmpty { arguments += ["-arch", image.arch] }
            guard let data = try? await runner.run("xcrun", arguments + ["--offset"] + offsets) else { continue }
            let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
            for (index, line) in zip(frameIndexes, lines) {
                if let symbol = Self.parseAtos(line) { result[index] = symbol }
            }
        }
        return result
    }

    /// The local copy of an app binary in a report whose UUID matches, preferring its dSYM.
    private func localBinary(for image: CrashReport.Image, product: Product) async -> String? {
        let bundle = URL(fileURLWithPath: product.appPath).lastPathComponent
        guard let range = image.path.range(of: "/\(bundle)/", options: .backwards) else { return nil }
        let inBundle = String(image.path[range.upperBound...])
        let binary = URL(fileURLWithPath: product.appPath).appendingPathComponent(inBundle).path
        let products = URL(fileURLWithPath: product.appPath).deletingLastPathComponent()
        let dSYMs =
            (try? FileManager.default.contentsOfDirectory(atPath: products.path))?.filter {
                $0.hasSuffix(".dSYM")
            }.sorted() ?? []
        let candidates =
            dSYMs.map { products.appendingPathComponent("\($0)/Contents/Resources/DWARF/\(image.name)").path }
            + [binary]
        for candidate in candidates where FileManager.default.fileExists(atPath: candidate) {
            // A binary rebuilt since the crash would give the wrong lines.
            guard !image.uuid.isEmpty else { return candidate }
            if let data = try? await runner.run("xcrun", ["dwarfdump", "--uuid", candidate]),
                String(decoding: data, as: UTF8.self).uppercased().contains("UUID: " + image.uuid.uppercased())
            {
                return candidate
            }
        }
        return nil
    }

    /// `closure #1 in crashSoon() (in App.debug.dylib) (/path/App.swift:9)`, or without a location when `atos`
    /// found only the symbol. Nil when it found nothing.
    static func parseAtos(_ line: String) -> Symbol? {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard let marker = line.range(of: " (in ") else { return nil }
        let symbol = String(line[..<marker.lowerBound])
        guard !symbol.isEmpty, !symbol.hasPrefix("0x") else { return nil }
        let rest = line[marker.upperBound...]
        guard let close = rest.range(of: ") ") ?? rest.range(of: ")", options: .backwards) else {
            return Symbol(symbol: symbol)
        }
        let tail = rest[close.upperBound...].trimmingCharacters(in: .whitespaces)
        guard tail.hasPrefix("("), tail.hasSuffix(")") else { return Symbol(symbol: symbol) }
        let location = tail.dropFirst().dropLast()
        guard let colon = location.lastIndex(of: ":"), let number = Int(location[location.index(after: colon)...]),
            number > 0
        else { return Symbol(symbol: symbol) }
        let file = String(location[..<colon])
        guard file.hasPrefix("/"), !file.hasPrefix("/<") else { return Symbol(symbol: symbol) }
        return Symbol(symbol: symbol, file: file, line: number)
    }
}

extension JSONValue {
    /// A whole number, such as a pid or an offset.
    fileprivate var int: Int? {
        guard case .number(let value) = self, value.rounded() == value, abs(value) < 9e15 else { return nil }
        return Int(value)
    }
}
