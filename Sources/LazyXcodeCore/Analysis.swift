import Foundation

/// An issue that Xcode's static analyzer found, such as a dead store or a garbage value.
public struct AnalyzerIssue: Codable, Hashable, Sendable {
    /// How an issue compares with the scheme's previous analysis.
    public enum Change: String, Codable, Sendable {
        case new, unchanged, resolved
    }

    /// The path as Xcode reported it, usually absolute.
    public var file: String?
    public var line: Int?
    public var column: Int?
    /// The analyzer checker that found the issue, such as `core.DivideZero`, from the build log.
    public var checker: String?
    /// The issue's category in the result bundle, such as `Logic error`.
    public var category: String?
    public var message: String
    /// Nil when there is no previous analysis of the scheme to compare with.
    public var change: Change?

    public init(
        file: String? = nil, line: Int? = nil, column: Int? = nil, checker: String? = nil, category: String? = nil,
        message: String, change: Change? = nil
    ) {
        self.file = file
        self.line = line
        self.column = column
        self.checker = checker
        self.category = category
        self.message = message
        self.change = change
    }

    /// Where the issue points, at line 1 when it names a file without a line.
    public var location: CodeLocation? {
        guard let file, !file.isEmpty else { return nil }
        return CodeLocation(file: file, line: line ?? 1, column: column)
    }

    /// The checker, or the category when the log didn't name one.
    public var kind: String? { checker ?? category }

    /// `path:line:col: warning: message [checker]`, the format compilers and editors use.
    public var compilerStyle: String {
        let message = "warning: " + message + (kind.map { " [\($0)]" } ?? "")
        guard let file else { return message }
        return [file, line.map(String.init), column.map(String.init)].compactMap { $0 }.joined(separator: ":")
            + ": " + message
    }

    /// The short form in the TUI's Output pane, which names only the file.
    public var summary: String {
        let location =
            file.map { file in
                [URL(fileURLWithPath: file).lastPathComponent, line.map(String.init), column.map(String.init)]
                    .compactMap { $0 }.joined(separator: ":")
            } ?? "Analyzer"
        return location + (kind.map { " · " + $0 } ?? "") + " — " + message
    }

    /// Identifies an issue across analyses. Lines are left out, so an edit above an issue doesn't make it new.
    var key: String { (file.map { URL(fileURLWithPath: $0).standardizedFileURL.path } ?? "") + "\0" + message }

    /// Splits `message [checker]`, as clang prints an analyzer warning, into its message and checker. Compiler
    /// warnings end in a flag such as `[-Wunused-variable]` instead.
    static func checker(in message: String) -> (message: String, checker: String)? {
        guard message.hasSuffix("]"), let open = message.range(of: " [", options: .backwards) else { return nil }
        let name = message[open.upperBound..<message.index(before: message.endIndex)]
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count > 1, let first = parts[0].first, first.isLowercase, first.isASCII,
            parts.allSatisfy({
                !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
            })
        else { return nil }
        return (String(message[..<open.lowerBound]), String(name))
    }
}

/// An analysis's issues, each marked against the scheme's previous analysis when there is one.
public struct AnalyzerResults: Codable, Sendable {
    /// The previous analysis of the scheme that this one is compared with.
    public struct Baseline: Codable, Hashable, Sendable {
        public var id: String
        public var startedAt: Date
        public init(id: String, startedAt: Date) {
            self.id = id
            self.startedAt = startedAt
        }
    }
    public struct Counts: Codable, Hashable, Sendable {
        public var total = 0
        public var new = 0
        public var unchanged = 0
        public var resolved = 0
    }

    public var baseline: Baseline?
    public var counts: Counts
    /// The issues this analysis found, new ones first.
    public var issues: [AnalyzerIssue]
    /// The baseline's issues that this analysis no longer finds.
    public var resolved: [AnalyzerIssue]

    /// Compares `issues` with the baseline's. An issue is the same in both when its file and message match, so one
    /// that moved to another line is unchanged. Issues that repeat are matched one for one.
    public init(issues: [AnalyzerIssue], baseline: (Baseline, [AnalyzerIssue])? = nil) {
        self.baseline = baseline?.0
        guard let (_, earlier) = baseline else {
            self.issues = issues.map { issue in
                var issue = issue
                issue.change = nil
                return issue
            }
            resolved = []
            counts = Counts(total: issues.count)
            return
        }
        var remaining: [String: Int] = [:]
        for issue in earlier { remaining[issue.key, default: 0] += 1 }
        var new: [AnalyzerIssue] = []
        var unchanged: [AnalyzerIssue] = []
        for var issue in issues {
            if let count = remaining[issue.key], count > 0 {
                remaining[issue.key] = count - 1
                issue.change = .unchanged
                unchanged.append(issue)
            } else {
                issue.change = .new
                new.append(issue)
            }
        }
        var resolved: [AnalyzerIssue] = []
        for var issue in earlier {
            guard let count = remaining[issue.key], count > 0 else { continue }
            remaining[issue.key] = count - 1
            issue.change = .resolved
            resolved.append(issue)
        }
        self.issues = new + unchanged
        self.resolved = resolved
        counts = Counts(total: issues.count, new: new.count, unchanged: unchanged.count, resolved: resolved.count)
    }

    /// How this analysis compares with the baseline, such as `1 new, 2 unchanged, 1 resolved`.
    public var comparison: String? {
        guard baseline != nil else { return nil }
        return "\(counts.new) new, \(counts.unchanged) unchanged, \(counts.resolved) resolved"
    }

    /// Every issue of the comparison, the resolved ones last.
    public var all: [AnalyzerIssue] { issues + resolved }

    /// The Output pane's section: a heading, then one row per issue in `AnalyzerIssue.summary` form, marked with its
    /// change when there is a baseline.
    ///
    /// - Parameter active: Whether the analysis is still running, so finding no issues yet means nothing.
    public func lines(active: Bool = false) -> [String] {
        var heading = "ANALYZER ISSUES (\(counts.total))"
        if let comparison { heading += " · " + comparison }
        var lines = [heading]
        if all.isEmpty {
            lines.append(active ? "  ● Analyzing..." : "  No analyzer issues")
        }
        lines += all.map(Self.row)
        return lines
    }

    /// An issue's row in the Output pane.
    public static func row(_ issue: AnalyzerIssue) -> String {
        "  " + (issue.change.map { $0.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0) } ?? "")
            + issue.summary
    }

    /// The command line's section: a heading, then each issue in compiler style, marked with its change when there is
    /// a baseline.
    public var text: String {
        var heading = "Analyzer issues (\(counts.total))"
        if let baseline, let comparison {
            heading += ": " + comparison + " since analysis " + String(baseline.id.prefix(8))
        } else {
            heading += ". No earlier analysis of this scheme to compare with."
        }
        return
            ([heading]
            + all.map { issue in
                "  " + (issue.change.map { $0.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0) } ?? "")
                    + issue.compilerStyle
            }).joined(separator: "\n")
    }
}

extension XcodeClient {
    /// Removes the analyzer's saved results from DerivedData, so that `xcodebuild analyze` analyzes every file again
    /// without recompiling. Xcode skips files whose results are up to date and leaves their issues out of the result
    /// bundle, which would make them look resolved.
    public static func removeAnalyzerResults(in derivedData: String) {
        let files = FileManager.default
        func children(_ url: URL) -> [URL] {
            (try? files.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        }
        // Build/Intermediates.noindex/<project>.build/<configuration>/<target>.build/StaticAnalyzer
        let intermediates = URL(fileURLWithPath: derivedData).appendingPathComponent("Build/Intermediates.noindex")
        for project in children(intermediates) where project.pathExtension == "build" {
            for configuration in children(project) {
                for target in children(configuration) where target.pathExtension == "build" {
                    try? files.removeItem(at: target.appendingPathComponent("StaticAnalyzer"))
                }
            }
        }
    }

    /// The analyzer issues in a result bundle, from `xcresulttool get build-results`.
    public func analyzerIssues(_ path: String) async throws -> [AnalyzerIssue] {
        try Self.parseAnalyzerIssues(
            await runner.run("xcrun", ["xcresulttool", "get", "build-results", "--path", path, "--compact"]))
    }

    /// Reads `analyzerWarnings` from `xcresulttool get build-results`. Each issue's `sourceURL` is a file URL whose
    /// fragment holds zero-based line and column numbers.
    public static func parseAnalyzerIssues(_ data: Data) throws -> [AnalyzerIssue] {
        let document = try JSONValue.decode(data)
        guard document["analyzerWarnings"] != .null || document["warnings"] != .null else {
            throw AppError("The result bundle has no build results")
        }
        return document["analyzerWarnings"].array.map { warning in
            var issue = AnalyzerIssue(
                category: warning["issueType"].string.isEmpty ? nil : warning["issueType"].string,
                message: warning["message"].string)
            if let components = URLComponents(string: warning["sourceURL"].string), components.scheme == "file" {
                let path = components.percentEncodedPath.removingPercentEncoding ?? components.path
                issue.file = path.isEmpty ? nil : path
                var fields: [String: Int] = [:]
                for pair in (components.fragment ?? "").split(separator: "&") {
                    let parts = pair.split(separator: "=", maxSplits: 1)
                    if parts.count == 2, let value = Int(parts[1]) { fields[String(parts[0])] = value }
                }
                issue.line = fields["StartingLineNumber"].map { $0 + 1 }
                issue.column = issue.line == nil ? nil : fields["StartingColumnNumber"].map { $0 + 1 }
            }
            return issue
        }
    }
}

extension AnalyzerIssue {
    /// Adds the checker and column that the build log printed to each issue from the result bundle, which has neither
    /// the checker nor always the same column.
    static func merging(_ issues: [AnalyzerIssue], log: [AnalyzerIssue]) -> [AnalyzerIssue] {
        var unused = log
        func take(_ matches: (AnalyzerIssue) -> Bool) -> AnalyzerIssue? {
            unused.firstIndex(where: matches).map { unused.remove(at: $0) }
        }
        return issues.map { issue in
            guard
                let printed = take({ $0.key == issue.key && $0.line == issue.line })
                    ?? take({ $0.key == issue.key })
            else { return issue }
            var issue = issue
            issue.checker = printed.checker
            if printed.line == issue.line, printed.column != nil { issue.column = printed.column }
            return issue
        }
    }
}

extension ActivityHistory {
    /// The issues of an analysis that succeeded, marked against the scheme's previous analysis that succeeded.
    ///
    /// - Parameter summary: The analysis's log, when the caller has already read it.
    public func analysis(of record: BuildRecord, summary: BuildOutput? = nil) async -> AnalyzerResults? {
        guard record.operation == .analyze, record.phase == .succeeded,
            let issues = await analyzerIssues(of: record, summary: summary)
        else { return nil }
        // The history is newest first. It saves times to the second, so two analyses can start at the same time.
        let history = (try? activities()) ?? []
        let older =
            history.firstIndex { $0.id == record.id }.map { history[($0 + 1)...] }
            ?? history.filter { $0.startedAt < record.startedAt }[...]
        let earlier = older.filter {
            $0.operation == .analyze && $0.phase == .succeeded && $0.scheme == record.scheme
        }
        for previous in earlier {
            guard let baseline = await analyzerIssues(of: previous) else { continue }
            return AnalyzerResults(
                issues: issues, baseline: (.init(id: previous.id, startedAt: previous.startedAt), baseline))
        }
        return AnalyzerResults(issues: issues)
    }

    /// The issues in an analysis's result bundle, with the checkers its log names. Without a readable bundle, the
    /// issues in its log. Nil when neither is left, or the log has more issues than it keeps, since an incomplete list
    /// would make the rest look resolved.
    func analyzerIssues(of record: BuildRecord, summary: BuildOutput? = nil) async -> [AnalyzerIssue]? {
        let log = summary ?? (try? self.summary(of: record))
        if let path = record.resultBundlePath, FileManager.default.fileExists(atPath: path),
            let issues = try? await client.analyzerIssues(path)
        {
            return AnalyzerIssue.merging(issues, log: log?.analyzerIssues ?? [])
        }
        guard let log, !log.analyzerIssuesLimited else { return nil }
        return log.analyzerIssues
    }
}
