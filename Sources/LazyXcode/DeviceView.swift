import LazyXcodeCore
import SwiftTUI

struct DevicesState {
    let devices: [Destination]
    let selectedID: String?
    let refreshing: Bool
    let query: String
    let filtering: Bool
    let shortcuts: [String]
    /// Only pinned devices in `devices`, so pins for missing devices add no marker column.
    let pinnedIDs: Set<String>

    @MainActor init(model: WorkspaceModel) {
        devices = model.visibleDevices
        pinnedIDs = model.pinnedDeviceIDs.intersection(devices.map(\.id))
        selectedID = model.selectedDevice(in: devices)?.id
        refreshing = model.deviceRefresh != nil
        query = model.deviceQuery
        filtering = model.filteringDevices
        shortcuts = model.deviceShortcuts
    }
}

struct DevicesView: View {
    let state: DevicesState
    let width: Int
    let height: Int

    var body: some View {
        let index = state.devices.firstIndex { $0.id == state.selectedID } ?? 0
        let expanded = height >= 10
        let count = max(1, (height - 3) / (expanded ? 2 : 1))
        let start = max(0, min(index - count / 2, state.devices.count - count))
        Pane(
            title: "Devices", caption: state.devices.isEmpty ? "" : "\(index + 1)/\(state.devices.count)",
            focused: true, width: width, height: height
        ) {
            Text(hint).foregroundStyle(.info).lineLimit(1)
            if state.devices.isEmpty {
                Text(
                    !state.query.isEmpty
                        ? "No matches" : state.refreshing ? "Loading devices..." : "No simulators or devices found"
                ).foregroundStyle(.muted).lineLimit(1)
            }
            ForEach(Array(state.devices.dropFirst(start).prefix(count))) { device in
                let marker = state.pinnedIDs.isEmpty ? "" : state.pinnedIDs.contains(device.id) ? "★ " : "  "
                VStack(alignment: .leading, spacing: 0) {
                    Text((device.id == state.selectedID ? "› " : "  ") + marker + device.name + " · " + device.os)
                        .foregroundStyle(
                            device.id == state.selectedID ? SemanticShapeStyle.info : SemanticShapeStyle.foreground
                        )
                        .lineLimit(1)
                    if expanded {
                        Text(
                            "  \(marker.isEmpty ? "" : "  ")\(device.kindLabel) · \(device.platform) · \(device.state)"
                        )
                        .foregroundStyle(.muted).lineLimit(1)
                    }
                }
                .frame(width: max(1, width - 4), alignment: .leading)
                .background(
                    device.id == state.selectedID ? SemanticShapeStyle.selection : SemanticShapeStyle.background)
            }
        }
    }

    private var hint: String {
        if state.filtering { return "/ " + state.query + "▏" }
        if !state.query.isEmpty { return "/ " + state.query + "  [/] Edit  [Esc] Clear" }
        return state.shortcuts.joined(separator: "  ")
    }
}

struct SimulatorNameView: View {
    let draft: SimulatorDraft
    let creating: Bool
    let width: Int
    let height: Int

    var body: some View {
        Pane(title: "New simulator · Name", focused: true, width: width, height: height) {
            Text(draft.runtime.name + " · " + draft.deviceType.name).foregroundStyle(.muted).lineLimit(1)
            Text("Name: " + String(draft.name.suffix(max(1, width - 12))) + "▏").foregroundStyle(.info).lineLimit(1)
            if let error = draft.error {
                Text(OutputFormatter.sanitize(error).replacingOccurrences(of: "\n", with: " ")).foregroundStyle(.danger)
                    .lineLimit(1)
            } else {
                Text(creating ? "Creating simulator... · Esc Cancel" : "Enter Create · Esc Cancel · Ctrl-U Clear")
                    .foregroundStyle(
                        .muted
                    ).lineLimit(1)
            }
        }
    }
}

struct TextPromptView: View {
    let prompt: TextPrompt
    let width: Int
    let height: Int

    var body: some View {
        Pane(title: prompt.title, focused: true, width: width, height: height) {
            Text(OutputFormatter.sanitize(prompt.detail)).foregroundStyle(.muted).lineLimit(1)
            Text(prompt.label + ": " + String(prompt.text.suffix(max(1, width - prompt.label.count - 8))) + "▏")
                .foregroundStyle(.info).lineLimit(1)
            if let error = prompt.error {
                Text(OutputFormatter.sanitize(error).replacingOccurrences(of: "\n", with: " ")).foregroundStyle(.danger)
                    .lineLimit(1)
            } else {
                Text("Enter Send · Esc Cancel · Ctrl-U Clear").foregroundStyle(.muted).lineLimit(1)
            }
        }
    }
}
