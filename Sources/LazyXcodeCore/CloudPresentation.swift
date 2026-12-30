import Foundation

extension CloudResource {
    public var statusLabel: String {
        switch status.uppercased() {
        case "PENDING", "NOT_STARTED": "WAIT"
        case "RUNNING": "RUN"
        case "SUCCEEDED", "PASSED": "OK"
        case "FAILED", "ERRORED": "FAIL"
        case "CANCELED", "CANCELLED": "STOP"
        case "SKIPPED": "SKIP"
        default: status.isEmpty ? "WAIT" : status
        }
    }
    public var isLog: Bool {
        attributes["fileType"].string.localizedCaseInsensitiveContains("log")
            || ["log", "txt"].contains(URL(fileURLWithPath: name).pathExtension.lowercased())
    }
    public var isResultBundle: Bool {
        attributes["fileType"].string == "RESULT_BUNDLE" || name.localizedCaseInsensitiveContains("xcresult")
    }
    public var logFingerprint: String { id + ":" + String(Int64(attributes["fileSize"].number)) }
    func date(_ key: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: attributes[key].string)
            ?? ISO8601DateFormatter().date(from: attributes[key].string)
    }
    public func duration(now: Date = Date()) -> TimeInterval {
        guard let start = date("startedDate") ?? date("createdDate") else { return 0 }
        return max(0, (date("finishedDate") ?? (active ? now : start)).timeIntervalSince(start))
    }
}

extension CloudPage {
    /// Polling refreshes the first page without losing already loaded history.
    public mutating func merge(_ page: CloudPage, older: Bool) {
        if older {
            let existing = Set(items.map(\.id))
            items += page.items.filter { !existing.contains($0.id) }
            next = page.next
            hasOlderPages = true
        } else {
            let fresh = Set(page.items.map(\.id))
            items = page.items + items.filter { !fresh.contains($0.id) }
            if !hasOlderPages { next = page.next }
        }
        include(page)
    }
    /// Replaces runs already in the list, leaving its order and paging alone.
    public mutating func update(_ page: CloudPage) {
        for run in page.items {
            if let index = items.firstIndex(where: { $0.id == run.id }) { items[index] = run }
        }
        include(page)
    }
    private mutating func include(_ page: CloudPage) {
        let newReferences = Set(page.included.map { $0.value["type"].string + ":" + $0.id })
        included = page.included + included.filter { !newReferences.contains($0.value["type"].string + ":" + $0.id) }
    }
}

public struct ExpiredArtifactURL: Error, Sendable {}

extension CloudDetails {
    public static func summary(run: CloudResource, page: CloudPage, now: Date = Date()) -> String {
        var lines = ["XCODE CLOUD BUILD #\(Int(run.attributes["number"].number))"]
        lines.append("Workflow       " + (page.related(run, "workflow")?.name ?? "-"))
        for (label, relationship, commitKey) in [
            ("Source", "sourceBranchOrTag", "sourceCommit"), ("Destination", "destinationBranch", "destinationCommit"),
        ] {
            let branch = page.related(run, relationship)?.name ?? ""
            let sha = String(run.attributes[commitKey]["commitSha"].string.prefix(7))
            if !branch.isEmpty || !sha.isEmpty {
                lines.append(
                    label.padding(toLength: 15, withPad: " ", startingAt: 0)
                        + [branch, sha].filter { !$0.isEmpty }.joined(separator: " · "))
            }
        }
        let message = run.attributes["sourceCommit"]["message"].string.components(separatedBy: .newlines).first ?? ""
        if !message.isEmpty { lines.append("Commit         " + message) }
        let reason = run.attributes["startReason"].string.replacingOccurrences(of: "_", with: " ").lowercased()
        if !reason.isEmpty {
            lines.append(
                "Reason         " + reason + (run.attributes["isPullRequestBuild"].bool ? " (pull request)" : ""))
        }
        let started =
            run.attributes["startedDate"].string.isEmpty
            ? run.attributes["createdDate"].string : run.attributes["startedDate"].string
        if !started.isEmpty { lines.append("Started        " + started) }
        lines.append("Status         \(run.statusLabel) · \(BuildOutput.duration(run.duration(now: now)))")
        return lines.joined(separator: "\n")
    }
    /// Whether nothing here can still change, so refreshes needn't load it again. Results can arrive shortly after a
    /// build finishes, so it stays open for a few minutes.
    public func settled(for run: CloudResource) -> Bool {
        guard complete, run == self.run, !run.active,
            !actions.contains(where: { $0.action.active || !$0.problems.isEmpty })
        else { return false }
        guard let finished = run.date("finishedDate") else { return true }
        return loadedAt.timeIntervalSince(finished) >= 300
    }
    /// The build summary. The run comes from the latest refresh, which can be newer than these details.
    public func text(run: CloudResource, page: CloudPage, now: Date = Date()) -> String {
        var lines = [Self.summary(run: run, page: page, now: now), "", "ACTIONS (\(actions.count))"]
        var diagnostics: [String] = []
        var seen = Set<String>()
        for details in actions {
            let action = details.action
            let marker = ["OK": "✓", "FAIL": "✗", "RUN": "●"][action.statusLabel] ?? "○"
            lines.append(
                "  \(marker) \(action.name)  \(action.statusLabel)  \(BuildOutput.duration(action.duration(now: now)))")
            lines += details.problems.map { "    \($0)" }
            for issue in details.issues {
                let attr = issue.attributes
                let source = attr["fileSource"]
                let path = source["path"].string
                let location =
                    path.isEmpty
                    ? "Build" : "\(URL(fileURLWithPath: path).lastPathComponent):\(Int(source["lineNumber"].number))"
                let text = "  \(attr["issueType"].string.lowercased()): \(location) — \(attr["message"].string)"
                if seen.insert(text).inserted { diagnostics.append(text) }
            }
        }
        if !diagnostics.isEmpty {
            let more = actions.contains(where: \.moreIssues) ? "+" : ""
            lines += ["", "DIAGNOSTICS (\(diagnostics.count)\(more))"] + diagnostics
        }
        lines += testLines
        guard complete else { return lines.joined(separator: "\n") }
        let artifacts = artifacts
        lines += ["", "ARTIFACTS (\(artifacts.count))"]
        lines += artifacts.map {
            "  \($0.name)  \(ByteCountFormatter.string(fromByteCount: Int64($0.attributes["fileSize"].number), countStyle: .file))"
        }
        if artifacts.isEmpty {
            lines.append(run.active ? "  Artifacts appear when actions finish" : "  No artifacts available")
        }
        lines += ["", "[a] Download artifact  [v] Raw logs  [Enter] Test results"]
        return lines.joined(separator: "\n")
    }
    private var testLines: [String] {
        let actions = actions.filter { $0.isTest && $0.loaded }
        guard !actions.isEmpty else { return [] }
        let results = actions.flatMap(\.tests)
        guard !results.isEmpty else {
            if actions.contains(where: { !$0.problems.isEmpty }) { return [] }
            let waiting = actions.contains { $0.action.active }
            return ["", "TESTS", waiting ? "  Waiting for test results..." : "  No test results"]
        }
        func count(_ statuses: Set<String>) -> Int {
            results.count { statuses.contains($0.attributes["status"].string) }
        }
        let passing: Set = ["PASSED", "SUCCESS", "SUCCEEDED"]
        let failures = results.filter {
            !passing.union(["SKIPPED", "EXPECTED_FAILURE"]).contains($0.attributes["status"].string)
        }
        let expected = count(["EXPECTED_FAILURE"])
        var lines = [
            "", "TESTS",
            "  \(count(passing)) passed, \(failures.count) failed, \(count(["SKIPPED"])) skipped"
                + (expected > 0 ? ", \(expected) failed as expected" : "")
                + (actions.contains(where: \.moreTests) ? " (first \(results.count) tests)" : ""),
        ]
        lines += failures.map { test in
            // Each destination ran the test at the same time as the others.
            let duration = test.attributes["destinationTestResults"].array.map { $0["duration"].number }.max() ?? 0
            return "  ✗ \(test.attributes["className"].string).\(test.name)  \(BuildOutput.duration(duration))"
        }
        return lines
    }
}
