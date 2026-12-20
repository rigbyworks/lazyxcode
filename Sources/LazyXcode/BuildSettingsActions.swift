import AppKit
import Foundation
import LazyXcodeCore

/// The settings of a scheme for one configuration and destination. A nil configuration is the one the scheme builds
/// with.
struct BuildSettingsKey: Hashable, Sendable {
    var container: String
    var scheme: String
    var configuration: String?
    var destination: String
}

enum BuildSettingsResult: Equatable {
    case loaded([TargetBuildSettings])
    case failed(String)
}

/// What the Build settings view shows: a filter, the highlighted setting, and what to compare with.
struct BuildSettingsBrowser: Equatable {
    enum Comparison: Equatable {
        case configuration(String)
        case destination(Destination)
    }
    var query = ""
    /// The highlighted setting, counting only setting lines.
    var index = 0
    /// Nil shows the configuration the scheme builds with.
    var configuration: String?
    var comparison: Comparison?
}

/// One line of the Build settings view: a target, the name of a setting that differs, or a setting's value.
struct BuildSettingsLine: Equatable {
    enum Kind: Equatable { case target, name, setting }
    var kind: Kind
    var text: String
    /// The setting a `.setting` line shows. A nil value is one only the other side of a comparison has.
    var name = ""
    var value: String?
    /// The side of a comparison the value comes from.
    var label: String?
}

extension WorkspaceModel {
    nonisolated static func copyToPasteboard(_ text: String) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }

    func showBuildSettings() {
        guard !cloudMode else {
            status = "Build settings are for local builds. Press m to switch to Local."
            return
        }
        settingsBrowser = BuildSettingsBrowser()
        let client = client
        let container = container
        configurationsLoad?.cancel()
        configurationsLoad = Task {
            let names = await Task.detached(priority: .utility) { client.configurations(container) }.value
            if !Task.isCancelled && self.container == container { buildConfigurations = names }
        }
        ensureBuildSettings()
    }

    /// Settings still loading go on loading into the cache.
    func closeBuildSettings() { settingsBrowser = nil }

    /// Settings of `configuration`, with the scheme's own configuration as nil so that it loads once.
    func buildSettingsKey(configuration: String?, destination: Destination?) -> BuildSettingsKey? {
        guard !scheme.isEmpty, let destination else { return nil }
        var key = BuildSettingsKey(
            container: container.path, scheme: scheme, configuration: nil, destination: destination.id)
        if let configuration, configuration != resolvedConfiguration(key) { key.configuration = configuration }
        return key
    }

    private func resolvedConfiguration(_ key: BuildSettingsKey) -> String? {
        guard case .loaded(let targets) = buildSettingsResults[key] else { return key.configuration }
        return targets.lazy.compactMap(\.configuration).first ?? key.configuration
    }

    /// The settings shown, and those compared with them.
    var buildSettingsKeys: (left: BuildSettingsKey, right: BuildSettingsKey?)? {
        guard let browser = settingsBrowser,
            let left = buildSettingsKey(configuration: browser.configuration, destination: destination)
        else { return nil }
        switch browser.comparison {
        case nil: return (left, nil)
        case .configuration(let other): return (left, buildSettingsKey(configuration: other, destination: destination))
        case .destination(let other):
            return (left, buildSettingsKey(configuration: browser.configuration, destination: other))
        }
    }

    /// The configuration shown, once Xcode has said which one the scheme builds with.
    var shownConfiguration: String? { buildSettingsKeys.flatMap { resolvedConfiguration($0.left) } }

    /// Asks Xcode for the settings the view needs and has neither loaded nor started loading.
    func ensureBuildSettings() {
        guard let keys = buildSettingsKeys else { return }
        for key in [keys.left, keys.right].compactMap({ $0 }) { loadBuildSettings(key) }
    }

    /// Loads in the background. Nothing waits for it, so other actions go on while Xcode resolves the settings.
    func loadBuildSettings(_ key: BuildSettingsKey, force: Bool = false) {
        guard !shuttingDown, let container = containers.first(where: { $0.path == key.container }) else { return }
        if force {
            buildSettingsLoads.removeValue(forKey: key)?.cancel()
            buildSettingsResults[key] = nil
        }
        guard buildSettingsResults[key] == nil, buildSettingsLoads[key] == nil else { return }
        let client = client
        let derivedData = container == self.container ? manager?.store.derivedData(slot: 0).path : nil
        buildSettingsLoads[key] = Task {
            let result: BuildSettingsResult
            do {
                result = .loaded(
                    try await client.buildSettings(
                        container, scheme: key.scheme, configuration: key.configuration,
                        destination: key.destination, derivedData: derivedData))
            } catch {
                result = .failed(error.localizedDescription)
            }
            guard !Task.isCancelled else { return }
            buildSettingsResults[key] = result
            buildSettingsLoads[key] = nil
        }
    }

    /// Asks Xcode again for the settings shown, as after editing the project.
    func reloadBuildSettings() {
        guard let keys = buildSettingsKeys else {
            status = "Choose a scheme and destination first"
            return
        }
        // The view shows the progress.
        for key in [keys.left, keys.right].compactMap({ $0 }) { loadBuildSettings(key, force: true) }
    }

    func forgetBuildSettings() {
        for task in buildSettingsLoads.values { task.cancel() }
        buildSettingsLoads = [:]
        buildSettingsResults = [:]
    }

    /// The names of the two sides of a comparison.
    var buildSettingsLabels: (left: String, right: String)? {
        switch settingsBrowser?.comparison {
        case .configuration(let other): (shownConfiguration ?? "Scheme default", other)
        case .destination(let other): (destination?.label ?? "", other.label)
        case nil: nil
        }
    }

    /// The lines the view shows: each target, then its settings that match the filter. Comparing, only the settings
    /// that differ, each with both values.
    var buildSettingsLines: [BuildSettingsLine] {
        guard let browser = settingsBrowser, let keys = buildSettingsKeys,
            case .loaded(let left) = buildSettingsResults[keys.left]
        else { return [] }
        let query = browser.query
        guard browser.comparison != nil else {
            return left.flatMap { target -> [BuildSettingsLine] in
                let names = target.settings.filter {
                    BuildSettingDifference.matches(query, name: $0.key, values: [$0.value])
                }.keys.sorted()
                guard !names.isEmpty else { return [] }
                return [BuildSettingsLine(kind: .target, text: target.target)]
                    + names.map { name in
                        let value = target.settings[name] ?? ""
                        return BuildSettingsLine(
                            kind: .setting, text: TargetBuildSettings.line(name, value), name: name, value: value)
                    }
            }
        }
        guard let right = keys.right, case .loaded(let other) = buildSettingsResults[right],
            let labels = buildSettingsLabels
        else { return [] }
        var lines: [BuildSettingsLine] = []
        var target: String?
        for difference in BuildSettingDifference.compare(left, other)
        where BuildSettingDifference.matches(query, name: difference.name, values: [difference.left, difference.right])
        {
            if difference.target != target {
                target = difference.target
                lines.append(BuildSettingsLine(kind: .target, text: difference.target))
            }
            lines.append(BuildSettingsLine(kind: .name, text: difference.name))
            for (label, value) in [(labels.left, difference.left), (labels.right, difference.right)] {
                lines.append(
                    BuildSettingsLine(
                        kind: .setting, text: value ?? "(not set)", name: difference.name, value: value, label: label))
            }
        }
        return lines
    }

    /// Why the view has no settings to show yet, if it has none.
    var buildSettingsMessage: String? {
        guard let keys = buildSettingsKeys else {
            return waitingForBuildChoices
                ? "Waiting for schemes and destinations..." : "Choose a scheme and destination first."
        }
        for key in [keys.left, keys.right].compactMap({ $0 }) {
            if case .failed(let error) = buildSettingsResults[key] { return error }
        }
        if settingsBrowser?.comparison != nil && keys.right == nil {
            return "Choose a scheme and destination first."
        }
        return nil
    }

    var buildSettingsLoading: Bool {
        guard let keys = buildSettingsKeys else { return false }
        return [keys.left, keys.right].compactMap { $0 }.contains { buildSettingsLoads[$0] != nil }
    }

    func editBuildSettingsFilter(_ edit: (inout String) -> Void) {
        guard var browser = settingsBrowser else { return }
        edit(&browser.query)
        browser.index = 0
        settingsBrowser = browser
    }

    func moveBuildSetting(_ amount: Int) {
        guard let browser = settingsBrowser else { return }
        let count = buildSettingsLines.count { $0.kind == .setting }
        let current = min(browser.index, max(0, count - 1))
        settingsBrowser?.index = max(0, min(count - 1, current + amount))
    }

    /// Copies the highlighted setting as `NAME = value`.
    func copyBuildSetting() {
        let settings = buildSettingsLines.filter { $0.kind == .setting }
        // The list may have shrunk since the highlight moved, as the view shows.
        guard let index = settingsBrowser?.index, !settings.isEmpty else {
            status = "No setting to copy"
            return
        }
        let line = settings[min(index, settings.count - 1)]
        guard let value = line.value else {
            status = "\(line.name) isn't set for \(line.label ?? "this side")"
            return
        }
        let text = TargetBuildSettings.line(line.name, value)
        status = copyText(text) ? "Copied \(text)" : "Copy failed"
    }

    /// Choices of configuration, and of a configuration or destination to compare with.
    func openBuildSettingsOptions() {
        guard let browser = settingsBrowser else { return }
        let shown = shownConfiguration
        var configurations = buildConfigurations
        if let shown, !configurations.contains(shown) { configurations.insert(shown, at: 0) }
        func choose(_ change: @escaping @MainActor (inout BuildSettingsBrowser) -> Void) -> @MainActor () -> Void {
            {
                self.closeMenu()
                guard var browser = self.settingsBrowser else { return }
                change(&browser)
                browser.index = 0
                self.settingsBrowser = browser
                self.ensureBuildSettings()
            }
        }
        var items = configurations.map { name in
            MenuItem(
                "Show \(name)", id: "show:" + name,
                action: choose {
                    $0.configuration = name
                    $0.comparison = nil
                })
        }
        if let shown {
            items += configurations.filter { $0 != shown }.map { name in
                MenuItem(
                    "Compare \(shown) with \(name)", id: "configuration:" + name,
                    action: choose { $0.comparison = .configuration(name) })
            }
        }
        if let current = destination {
            items += destinations.filter { $0.id != current.id }.map { other in
                MenuItem(
                    "Compare \(current.label) with \(other.label) · \(other.kindLabel)", id: "destination:" + other.id,
                    action: choose { $0.comparison = .destination(other) })
            }
        }
        if browser.comparison != nil {
            items.append(MenuItem("Stop comparing", id: "stop", action: choose { $0.comparison = nil }))
        }
        let selected: String? =
            switch browser.comparison {
            case .configuration(let name): "configuration:" + name
            case .destination(let other): "destination:" + other.id
            case nil: shown.map { "show:" + $0 }
            }
        showMenu("Build settings", items, nested: false, selectedID: selected)
    }
}
