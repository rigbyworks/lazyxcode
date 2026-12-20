import Foundation
import LazyXcodeCore

/// Watch mode: build, run, or test again when a file in the project changes.
extension WorkspaceModel {
    var watchMode: WatchMode { preferences.watch[container.path].flatMap(WatchMode.init(rawValue:)) ?? .off }

    func watchLabel(_ mode: WatchMode) -> String {
        switch mode {
        case .off: "Off"
        case .build: "Build"
        case .run: "Run"
        case .test: "Test"
        }
    }

    func watchMenu() {
        guard !cloudMode else { return }
        let set = lastTestSet
        let items = WatchMode.allCases.map { mode in
            let detail =
                switch mode {
                case .off: "Off"
                case .build: "Build"
                case .run: "Build and run"
                case .test: "Test: \(set.scope)" + (set.repetition.map { " · " + $0.mode.label } ?? "")
                }
            return MenuItem(detail, id: mode.rawValue) {
                self.closeMenu()
                self.setWatchMode(mode)
            }
        }
        showMenu("Watch files", items, selectedID: watchMode.rawValue)
        menu?.searchable = false
    }

    func setWatchMode(_ mode: WatchMode) {
        preferences.watch[container.path] = mode == .off ? nil : mode.rawValue
        savePreferences()
        startWatching()
        status =
            mode == .off
            ? "Watch off" : "Watching for changes: \(watchLabel(mode).lowercased()) after each save"
    }

    /// The tests watch mode runs: those of the project's latest test run of this scheme, repeated the same way, or
    /// all of them once.
    var lastTestSet: (targets: [String], scope: String, repetition: TestRepetition?) {
        guard
            let record = records.first(where: {
                $0.operation == .test && $0.container.path == container.path && $0.scheme == scheme
            })
        else { return ([], "All tests", nil) }
        return (record.testTargets ?? [], record.testScope ?? "All tests", record.repetition)
    }

    /// Watches the project directory when its watch mode is on, replacing an earlier watch.
    func startWatching() {
        stopWatching()
        guard watchMode != .off, !shuttingDown else { return }
        let watcher = ProjectWatcher(
            root: URL(fileURLWithPath: container.path).deletingLastPathComponent(), runner: client.runner,
            debounce: watchDebounce, events: fileEvents)
        let token = generation
        watchTask = Task {
            for await paths in watcher.changes() {
                guard token == generation else { return }
                runWatchedAction(changed: paths)
            }
        }
    }

    func stopWatching() {
        watchTask?.cancel()
        watchTask = nil
        watchRestart?.cancel()
        watchRestart = nil
        watchRestartID = UUID()
        // Keeps watchRecordID, so that a change after switching from Build to Test still cancels the build.
        watchChanges = []
    }

    /// Starts the watch mode's action for `paths`. If the activity that watch mode started before still runs, it's
    /// cancelled first, and the next one starts once it has ended. Changes that land meanwhile join that start.
    func runWatchedAction(changed paths: [String]) {
        guard watchMode != .off, !shuttingDown, !cloudMode else { return }
        for path in paths where !watchChanges.contains(path) { watchChanges.append(path) }
        guard watchRestart == nil else { return }
        let token = generation
        let restartID = UUID()
        watchRestartID = restartID
        watchRestart = Task {
            defer {
                if watchRestartID == restartID { watchRestart = nil }
            }
            // Changes that land while an activity stops or starts are taken up on the next pass.
            while !watchChanges.isEmpty {
                if let id = watchRecordID, let manager,
                    let record = manager.records.first(where: { $0.id == id }), record.phase.active
                {
                    status = "Stopping the previous \(record.operation?.rawValue ?? "activity") for new changes..."
                    manager.cancel(id)
                    // BuildManager refuses to start over an activity that is still building or testing.
                    await manager.wait(id)
                }
                // The project, watch mode, or Cloud mode may have changed while the activity stopped.
                guard !Task.isCancelled, watchRestartID == restartID else { return }
                guard token == generation, !shuttingDown, !cloudMode, let operation = watchMode.operation else {
                    watchChanges = []
                    return
                }
                // BuildManager refuses to build during a package action, which would drop the changes. Wait for it
                // instead, never cancelling it, and look again.
                if let manager,
                    let action = manager.records.first(where: {
                        $0.phase.active && $0.operation?.packageTitle != nil && manager.log($0.id) != nil
                    })
                {
                    status =
                        "Waiting for \(action.operation?.packageTitle ?? "packages") before the \(operation.rawValue)..."
                    await manager.wait(action.id)
                    continue
                }
                let changed = watchChanges
                watchChanges = []
                let what = changed.count == 1 ? changed[0] : "\(changed.count) files"
                let set = operation == .test ? lastTestSet : (targets: [], scope: "All tests", repetition: nil)
                let request = queue(
                    operation, targets: set.targets, scope: set.scope, repetition: set.repetition
                ) { id in
                    self.watchRecordID = id
                    self.status = "\(what) changed · started \(operation.rawValue)"
                }
                // Until the activity has started, a change couldn't cancel it, so changes wait for the next pass.
                // Starting can wait for another activity on the same scheme and destination to stop, such as a run's
                // app. Stopping watch mode meanwhile cancels the request, so nothing starts after all.
                await withTaskCancellationHandler {
                    await request?.value
                } onCancel: {
                    request?.cancel()
                }
            }
        }
    }
}
