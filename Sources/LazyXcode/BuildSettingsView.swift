import LazyXcodeCore
import SwiftTUI

struct BuildSettingsState {
    let title: String
    let query: String
    let lines: [BuildSettingsLine]
    /// The highlighted setting, counting only setting lines.
    let selected: Int
    let count: Int
    let loading: Bool
    let message: String?
    let comparing: Bool
    let labelWidth: Int

    @MainActor init(model: WorkspaceModel) {
        let browser = model.settingsBrowser ?? BuildSettingsBrowser()
        lines = model.buildSettingsLines
        count = lines.count { $0.kind == .setting }
        selected = max(0, min(count - 1, browser.index))
        query = browser.query
        loading = model.buildSettingsLoading
        message = model.buildSettingsMessage
        comparing = browser.comparison != nil
        let labels = model.buildSettingsLabels
        labelWidth = min(24, max(labels?.left.count ?? 0, labels?.right.count ?? 0))
        let configuration = model.shownConfiguration ?? "Scheme configuration"
        let destination = model.destination?.label ?? "No destination"
        let parts: [String] =
            switch browser.comparison {
            case .configuration(let other): [model.scheme, "\(configuration) ↔ \(other)", destination]
            case .destination(let other): [model.scheme, configuration, "\(destination) ↔ \(other.label)"]
            case nil: [model.scheme, configuration, destination]
            }
        title = (["Build settings"] + parts.filter { !$0.isEmpty }).joined(separator: " · ")
    }

    /// What to show above the settings: progress, a problem, or how many settings match.
    var note: String {
        if loading { return comparing ? "Comparing build settings..." : "Loading build settings..." }
        if let message { return message }
        if count == 0 {
            return !query.isEmpty ? "No settings match. Delete to clear the filter." : comparing ? "No differences" : ""
        }
        let noun = comparing ? (count / 2 == 1 ? "difference" : "differences") : (count == 1 ? "setting" : "settings")
        return "\(comparing ? count / 2 : count) \(noun) · Enter copies NAME = value"
    }
}

struct BuildSettingsView: View {
    let state: BuildSettingsState
    let width: Int
    let height: Int

    var body: some View {
        let rows = max(1, height - 4)
        let settings = state.lines.indices.filter { state.lines[$0].kind == .setting }
        let highlighted = settings.indices.contains(state.selected) ? settings[state.selected] : -1
        // Comparing, keep the setting's name in view above its values.
        let anchor = max(0, highlighted - (state.comparing ? 2 : 0))
        let start = max(0, min(anchor - rows / 2, state.lines.count - rows))
        Pane(
            title: state.title, caption: state.count == 0 ? "" : "\(state.selected + 1)/\(state.count)",
            focused: true, width: width, height: height
        ) {
            Text(state.query.isEmpty ? "Type to filter by name or value" : "/ " + state.query + "▏")
                .foregroundStyle(.info).lineLimit(1)
            HStack(spacing: 1) {
                if state.loading { DiscoverySpinner() }
                Text(OutputFormatter.sanitize(state.note).replacingOccurrences(of: "\n", with: " "))
                    .foregroundStyle(state.message != nil && !state.loading ? .danger : .muted).lineLimit(1)
            }
            ForEach(Array(state.lines.enumerated().dropFirst(start).prefix(rows)), id: \.offset) { index, line in
                row(line, selected: index == highlighted)
            }
        }
    }

    private func row(_ line: BuildSettingsLine, selected: Bool) -> some View {
        let text: String
        switch line.kind {
        case .target: text = line.text
        case .name: text = "  " + line.text
        case .setting:
            let marker = selected ? "› " : "  "
            text =
                line.label.map {
                    "  " + marker
                        + OutputFormatter.truncate($0, width: state.labelWidth).padding(
                            toLength: state.labelWidth, withPad: " ", startingAt: 0) + "  " + line.text
                } ?? marker + line.text
        }
        let style: SemanticShapeStyle =
            switch line.kind {
            case .target: .info
            case .name: .foreground
            case .setting: selected ? .info : line.value == nil ? .muted : .foreground
            }
        return Text(OutputFormatter.truncate(OutputFormatter.sanitize(text), width: max(1, width - 4)))
            .bold(line.kind != .setting)
            .foregroundStyle(style)
            .lineLimit(1)
            .frame(width: max(1, width - 4), alignment: .leading)
            .background(selected ? SemanticShapeStyle.selection : SemanticShapeStyle.background)
    }
}
