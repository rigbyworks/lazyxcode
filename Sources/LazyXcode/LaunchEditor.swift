import Foundation
import LazyXcodeCore
import SwiftTUI

struct LaunchEditor {
    struct Draft {
        var variable: Bool
        var editing = false
        var text = ""
    }
    var settings: LaunchSettings
    var index = 0
    var draft: Draft?
    var error: String?

    mutating func submit(_ draft: Draft) throws {
        var row = LaunchSettings.Row(value: draft.text)
        if draft.variable {
            guard let variable = LaunchSettings.Row.variable(draft.text) else { throw AppError("Enter KEY=VALUE") }
            guard
                !settings.rows.enumerated().contains(where: {
                    $0.element.key == variable.key && (!draft.editing || $0.offset != index)
                })
            else { throw AppError("That variable already exists") }
            row = variable
        } else if draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AppError("Enter a launch argument")
        }
        if draft.editing {
            settings.rows[index].key = row.key
            settings.rows[index].value = row.value
        } else {
            index = settings.rows.count
            settings.rows.append(row)
        }
        self.draft = nil
    }
}

extension WorkspaceModel {
    func openLaunchEditor() {
        guard let store = manager?.store, !scheme.isEmpty else {
            status = "Choose a scheme first"
            return
        }
        do {
            let settings = try store.launchSettings(for: scheme, client: client)
            hasLaunchOverrides = settings.hasOverrides
            launchForm = LaunchEditor(settings: settings)
        } catch { status = error.localizedDescription }
    }

    func handleLaunchKey(_ press: KeyPress) {
        guard var editor = launchForm, let store = manager?.store else { return }
        editor.error = nil
        do {
            let rows = editor.settings.rows
            if var draft = editor.draft {
                switch press.key {
                case .escape: editor.draft = nil
                case .return: try editor.submit(draft)
                case .backspace: if !draft.text.isEmpty { draft.text.removeLast() }
                case .character(let character): draft.text.append(character)
                case .space: draft.text.append(" ")
                default: return
                }
                if editor.draft != nil { editor.draft = draft }
            } else {
                switch press.key {
                case .escape:
                    launchForm = nil
                    return
                case .arrowUp, .character("k"): editor.index = max(0, editor.index - 1)
                case .arrowDown, .character("j"): editor.index = max(0, min(rows.count - 1, editor.index + 1))
                case .character("a"): editor.draft = .init(variable: false)
                case .character("e"): editor.draft = .init(variable: true)
                case .character("R"):
                    editor.settings.reset()
                    editor.index = 0
                case .return where !rows.isEmpty:
                    let row = rows[editor.index]
                    editor.draft = .init(variable: row.key != nil, editing: true, text: row.text)
                case .space where !rows.isEmpty: editor.settings.rows[editor.index].enabled.toggle()
                case .character("x") where !rows.isEmpty:
                    editor.settings.rows.remove(at: editor.index)
                    editor.index = max(0, min(editor.index, rows.count - 2))
                default: return
                }
            }
            if editor.settings.rows != rows || (launchForm?.draft == nil && press.key == .character("R")) {
                try store.saveLaunchSettings(&editor.settings, for: scheme)
                hasLaunchOverrides = editor.settings.hasOverrides
            }
            launchForm = editor
        } catch { launchForm?.error = error.localizedDescription }
    }
}

struct LaunchEditorView: View {
    let editor: LaunchEditor
    let scheme: String
    let width: Int
    let height: Int

    var body: some View {
        let rows = editor.settings.rows
        let count = max(1, height - (editor.error == nil ? 4 : 5))
        let start = max(0, min(editor.index - count / 2, rows.count - count))
        Pane(title: "Launch · " + scheme, focused: true, width: width, height: height) {
            if let draft = editor.draft {
                Text(draft.variable ? "Environment variable (KEY=VALUE)" : "Launch argument").foregroundStyle(.muted)
                Text(String(OutputFormatter.sanitize(draft.text).suffix(max(1, width - 6))) + "▏")
                    .foregroundStyle(.info).lineLimit(1)
            } else {
                Text("[a] Add argument  [e] Add variable").foregroundStyle(.info).lineLimit(1)
                Text("[Enter] Edit  [Space] Toggle  [x] Remove").foregroundStyle(.muted).lineLimit(1)
                if rows.isEmpty { Text("No launch settings").foregroundStyle(.muted) }
                ForEach(Array(rows.enumerated().dropFirst(start).prefix(count)), id: \.offset) { index, row in
                    let label = (row.enabled ? "[x] " : "[ ] ") + (row.key == nil ? "Arg  " : "Env  ")
                    Text((editor.index == index ? "› " : "  ") + label + OutputFormatter.sanitize(row.text))
                        .foregroundStyle(
                            editor.index == index ? SemanticShapeStyle.info : SemanticShapeStyle.foreground
                        )
                        .frame(width: max(1, width - 4), alignment: .leading)
                        .background(
                            editor.index == index ? SemanticShapeStyle.selection : SemanticShapeStyle.background
                        )
                        .lineLimit(1)
                }
            }
            if let error = editor.error { Text(OutputFormatter.sanitize(error)).foregroundStyle(.danger).lineLimit(1) }
        }
    }
}
