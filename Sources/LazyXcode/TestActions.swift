import Foundation
import LazyXcodeCore

extension WorkspaceModel {
    func testMenu(repetition: TestRepetition? = nil) {
        guard !cloudMode else { return }
        guard !waitingForBuildChoices else {
            status = "Wait for project discovery to finish"
            return
        }
        // Live discovery may replace either choice while the menu or a target lookup is open.
        let scheme = scheme
        let target = destination?.id
        func selectionIsCurrent() -> Bool {
            if self.scheme == scheme, destination?.id == target { return true }
            closeMenu()
            status = "Scheme or destination changed. Choose tests again."
            return false
        }
        func run(_ operation: LazyXcodeCore.Operation, targets: [String] = [], scope: String = "All tests") {
            guard selectionIsCurrent() else { return }
            closeMenu()
            queue(operation, targets: targets, scope: scope, repetition: repetition)
        }
        func runKind(ui: Bool) {
            guard selectionIsCurrent() else { return }
            runTestKind(ui: ui) { targets in
                run(.test, targets: targets, scope: ui ? "UI tests" : "Unit tests")
            }
        }
        var items = [
            MenuItem("All tests") { run(.test) },
            MenuItem("Unit tests") { runKind(ui: false) },
            MenuItem("UI tests") { runKind(ui: true) },
            MenuItem("Individual test...") { run(.discoverTests, scope: "Discover tests") },
            MenuItem("Coverage: \(coverage ? "on" : "off")") {
                self.toggleCoverage()
                self.testMenu(repetition: repetition)
            },
            MenuItem("Mode: " + (repetition?.mode.label ?? "Run once")) {
                guard selectionIsCurrent() else { return }
                self.repetitionMenu { mode in
                    guard selectionIsCurrent() else { return }
                    self.testMenu(repetition: mode.map { TestRepetition($0, relaunch: repetition?.relaunch ?? false) })
                }
            },
        ]
        if let repetition {
            items.append(
                MenuItem("Relaunch app between repetitions: " + (repetition.relaunch ? "on" : "off")) {
                    guard selectionIsCurrent() else { return }
                    self.testMenu(repetition: TestRepetition(repetition.mode, relaunch: !repetition.relaunch))
                })
        }
        items += sanitizerItems {
            if selectionIsCurrent() { self.testMenu(repetition: repetition) }
        }
        showMenu("Run tests", items)
    }

    private func repetitionMenu(choose: @escaping @MainActor (TestRepetition.Mode?) -> Void) {
        func count(_ prompt: String, mode: @escaping (Int) -> TestRepetition.Mode) {
            showMenu(
                "Repeat tests",
                [
                    MenuItem("Enter a positive whole number") {
                        guard let count = Int(self.menu?.query ?? ""), count > 0, count < Int.max else {
                            self.status = "Enter a positive whole number"
                            return
                        }
                        choose(mode(count))
                    }
                ], nested: true)
            menu?.numberPrompt = prompt
        }
        showMenu(
            "Test mode",
            [
                MenuItem("Run once") { choose(nil) },
                MenuItem("Retry failures up to N times...") {
                    count("Maximum retries:", mode: TestRepetition.Mode.retry)
                },
                MenuItem("Run N times...") { count("Iterations:", mode: TestRepetition.Mode.fixed) },
                MenuItem("Run until failure") { choose(.untilFailure) },
            ], nested: true)
    }
    private func runTestKind(ui: Bool, run: @escaping @MainActor ([String]) -> Void) {
        let client = client
        let container = container
        let scheme = scheme
        load("Finding \(ui ? "UI" : "unit") test targets...") {
            let lookup = Task.detached(priority: .userInitiated) {
                try client.testTargets(container, scheme: scheme)
            }
            let available = try await withTaskCancellationHandler {
                try await lookup.value
            } onCancel: {
                lookup.cancel()
            }
            try Task.checkCancellation()
            let targets = available.filter { $0.isUI == ui }.map(\.name)
            guard !targets.isEmpty else {
                throw AppError("No enabled \(ui ? "UI" : "unit") test targets in this scheme")
            }
            run(targets)
        }
    }
    func openDiscoveredTests(_ record: BuildRecord, prompting: Bool = false) {
        do {
            guard let path = record.enumerationPath else { throw AppError("No retained test enumeration") }
            let tests = try XcodeClient.enumeratedTests(Data(contentsOf: URL(fileURLWithPath: path)))
            guard !tests.isEmpty else { throw AppError("The scheme has no enabled tests") }
            showMenu(
                "Individual test",
                tests.map { identifier in
                    MenuItem(identifier) {
                        self.closeMenu()
                        self.queue(
                            .test, targets: [identifier], scope: identifier, original: record,
                            repetition: record.repetition)
                    }
                },
                promptKind: prompting ? .question : nil,
                promptMessage: prompting ? "Choose a test to run" : nil)
        } catch { status = error.localizedDescription }
    }
    func openTestActivity(_ record: BuildRecord) {
        guard !record.phase.active else {
            status = "This activity is still running"
            return
        }
        if record.operation == .discoverTests {
            openDiscoveredTests(record)
            return
        }
        guard let path = record.resultBundlePath, FileManager.default.fileExists(atPath: path) else {
            status = "This activity has no retained result bundle"
            return
        }
        guard record.operation != .analyze else {
            showMenu(
                "Analysis",
                [
                    MenuItem("Open result bundle in Xcode") {
                        self.closeMenu()
                        self.load("Opening result bundle...") { try await self.client.runner.run("open", [path]) }
                    }
                ])
            return
        }
        resultMenu(path: path, record: record)
    }
    func resultMenu(path: String, record: BuildRecord?) {
        var items = [
            MenuItem("Browse test results") { self.browseTests(path: path, record: record) },
            MenuItem("Browse coverage") { self.browseCoverage(path: path) },
            MenuItem("Open result bundle in Xcode") {
                self.closeMenu()
                self.load("Opening result bundle...") { try await self.client.runner.run("open", [path]) }
            },
        ]
        if let record, !cloudMode {
            items += [
                MenuItem("Rerun failed tests") { self.rerunFailed(path: path, record: record) },
                MenuItem("Compare coverage with an earlier run") { self.coverageBaselines(record) },
            ]
        }
        showMenu("Test activity", items)
    }
    func browseTests(path: String, record: BuildRecord?) {
        load("Reading test results...") {
            let tests = try await self.client.testResults(path)
            try Task.checkCancellation()
            guard !tests.isEmpty else { throw AppError("No tests recorded in this bundle") }
            self.showMenu(
                "Test results",
                tests.map { test in
                    let label = test.flaky ? "Flaky · " + test.result : test.result
                    return MenuItem("\(label) · \(test.name) · \(test.duration)", id: test.id) {
                        if test.iterations.isEmpty {
                            self.showTest(test, path: path, record: record)
                        } else {
                            self.showIterations(test, path: path, record: record)
                        }
                    }
                }, nested: true)
        }
    }
    private func showIterations(_ test: TestCase, path: String, record: BuildRecord?) {
        let items = test.iterations.enumerated().map { index, iteration in
            MenuItem("Iteration \(iteration.number) · \(iteration.result) · \(iteration.duration)", id: String(index)) {
                let header = "\(test.name)\nIteration \(iteration.number) · \(iteration.result) · \(iteration.duration)"
                let text = ([header] + iteration.failures.map(\.compilerStyle)).joined(separator: "\n")
                self.closeMenu()
                self.showDetail(
                    text, actions: self.testActions(test, path: path, record: record, iteration: iteration.number))
            }
        }
        let failed = test.iterations.firstIndex(where: \.failed)
        showMenu((test.flaky ? "Flaky · " : "") + test.name, items, nested: true, selectedID: failed.map(String.init))
    }

    func showTest(_ test: TestCase, path: String, record: BuildRecord?) {
        load("Reading test details...") {
            let text = try await self.client.testDetails(path, id: test.id)
            try Task.checkCancellation()
            self.closeMenu()
            self.showDetail(text, actions: self.testActions(test, path: path, record: record))
        }
    }
    func testActions(_ test: TestCase, path: String, record: BuildRecord?, iteration: Int? = nil) -> [MenuItem] {
        var items = [
            MenuItem(iteration == nil ? "Test details" : "Full test details") {
                self.showTest(test, path: path, record: record)
            },
            MenuItem("Activities") {
                self.load("Reading test activities...") {
                    let text = try await self.client.testDetails(path, id: test.id, activities: true)
                    try Task.checkCancellation()
                    self.closeMenu()
                    self.showDetail(text, actions: self.testActions(test, path: path, record: record))
                }
            },
            MenuItem("Export attachments") {
                self.load("Exporting attachments...") {
                    let directory = try await self.client.exportAttachments(path, id: test.id)
                    try Task.checkCancellation()
                    let numbers = XcodeClient.attachmentIterations(in: directory)
                    let files =
                        FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey])?
                        .allObjects.compactMap { $0 as? URL }.filter {
                            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                                && $0.lastPathComponent != "manifest.json"
                        } ?? []
                    self.showMenu(
                        "Attachments",
                        files.map { file in
                            let prefix = numbers[file.lastPathComponent].map { "Iteration \($0) · " } ?? ""
                            return MenuItem(prefix + file.lastPathComponent, id: file.path) {
                                self.closeMenu()
                                self.load("Opening attachment...") {
                                    try await self.client.runner.run("open", [file.path])
                                }
                            }
                        }, nested: true,
                        selectedID: iteration.flatMap { number in
                            files.first { numbers[$0.lastPathComponent] == number }?.path
                        })
                    self.status =
                        files.isEmpty
                        ? "No attachments recorded. Export directory: \(directory.path)"
                        : "Attachments: \(directory.path)"
                }
            },
            MenuItem("Back to test results") { self.browseTests(path: path, record: record) },
        ]
        if let record, !cloudMode, !test.identifier.isEmpty {
            items.append(
                MenuItem("Run this test") {
                    self.closeMenu()
                    self.queue(.test, targets: [test.identifier], scope: test.identifier, original: record)
                })
        }
        return items
    }
    func rerunFailed(path: String, record: BuildRecord) {
        load("Finding failed tests...") {
            let tests = try await self.client.testResults(path).filter(\.failed)
            try Task.checkCancellation()
            let identifiers = tests.map(\.identifier).filter { !$0.isEmpty }
            guard !identifiers.isEmpty else {
                throw AppError("No failed tests with runnable identifiers. No tests were started.")
            }
            self.closeMenu()
            self.queue(.test, targets: identifiers, scope: "Failed tests", original: record)
        }
    }
    func browseCoverage(path: String) {
        load("Reading coverage...") {
            let report = try await self.client.coverage(path)
            try Task.checkCancellation()
            self.coverageMenu(report, title: "Coverage")
        }
    }
    func coverageMenu(_ report: JSONValue, title: String) {
        var items = [
            MenuItem("Show complete report") {
                self.closeMenu()
                self.showDetail(
                    XcodeClient.coverageText(report),
                    actions: [MenuItem("Back to coverage") { self.coverageMenu(report, title: title) }])
            }
        ]
        let children = ["targets", "files", "functions"].flatMap { report[$0].array }
        items += children.enumerated().map { index, child in
            let label = child["path"].string.isEmpty ? child["name"].string : child["path"].string
            return MenuItem(String(format: "%.2f%% · %@", child["lineCoverage"].number * 100, label), id: "\(index)") {
                if child["files"].array.isEmpty && child["functions"].array.isEmpty {
                    self.closeMenu()
                    self.showDetail(
                        XcodeClient.coverageText(child),
                        actions: [MenuItem("Back to " + title) { self.coverageMenu(report, title: title) }])
                } else {
                    self.coverageMenu(child, title: label)
                }
            }
        }
        showMenu(title, items, nested: true)
    }
    func coverageBaselines(_ record: BuildRecord) {
        let baselines = records.filter {
            $0.id != record.id && $0.container == record.container && $0.scheme == record.scheme
                && $0.simulator.id == record.simulator.id
                && $0.startedAt < record.startedAt && $0.coverage == true && $0.resultBundlePath != nil
                && !$0.phase.active
        }
        guard !baselines.isEmpty else {
            status = "No earlier coverage run for this scheme and destination"
            return
        }
        showMenu(
            "Coverage baseline",
            baselines.map { baseline in
                MenuItem("\(baseline.startedAt.formatted()) · \(baseline.testScope ?? "All tests")", id: baseline.id) {
                    self.load("Comparing coverage...") {
                        let change = try await self.client.compareCoverage(
                            record.resultBundlePath!, baseline: baseline.resultBundlePath!)
                        try Task.checkCancellation()
                        self.closeMenu()
                        self.showDetail(
                            "Coverage change from \(baseline.startedAt.formatted()) · \(baseline.testScope ?? "All tests")\n\n"
                                + XcodeClient.coverageDifferenceText(change))
                    }
                }
            }, nested: true)
    }
}
