import Foundation
import LazyXcodeCore
import SwiftTUI

struct WorkspaceView: View {
    let model: WorkspaceModel
    var live = true

    var body: some View {
        Group {
            // Nothing here may change, or SwiftTUI keeps drawing instead of ending.
            if model.ending { Text("Stopping...").foregroundStyle(.muted) } else { workspace }
        }
        .onTerminationRequest { request in
            // The foreground child receives Ctrl-C too. Let it handle the interrupt.
            request == .signal("SIGINT") && model.debugging ? .cancel : .allow
        }
        .task {
            guard live else { return }
            while !Task.isCancelled {
                model.tick()
                do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
            }
        }
    }

    private var workspace: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            let layout = WorkspaceLayout(width: width, height: height, pane: model.pane)
            VStack(alignment: .leading, spacing: 0) {
                HeaderView(model: model, width: width)
                if layout.compact { PaneTabs(pane: model.pane, width: width) }
                ZStack {
                    if width < 44 || height < 10 {
                        Text("Terminal is too small. Current: \(width)×\(height). Required: 44×10.")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        WorkspacePanes(model: model, build: BuildPaneState(model: model), layout: layout)
                    }
                    if let editor = model.launchForm {
                        LaunchEditorView(
                            editor: editor, scheme: model.scheme, width: min(76, width - 2),
                            height: min(16, layout.contentHeight)
                        ).background(.background)
                    }
                    if model.showingDevices {
                        DevicesView(
                            state: DevicesState(model: model), width: min(76, width - 2),
                            height: min(16, layout.contentHeight)
                        )
                        .background(.background)
                    }
                    if model.settingsBrowser != nil {
                        BuildSettingsView(
                            // Full width, since values such as paths are long.
                            state: BuildSettingsState(model: model), width: width, height: layout.contentHeight
                        )
                        .background(.background)
                    }
                    // The quit confirmation can open over the name form.
                    if let draft = model.simulatorDraft {
                        SimulatorNameView(
                            draft: draft, creating: model.simulatorCreation != nil, width: min(76, width - 2),
                            height: min(8, layout.contentHeight)
                        )
                        .background(.background)
                    }
                    if let prompt = model.textPrompt {
                        TextPromptView(
                            prompt: prompt, width: min(76, width - 2), height: min(8, layout.contentHeight)
                        )
                        .background(.background)
                    }
                    if let menu = model.menu {
                        MenuView(
                            menu: menu, discoveryStatus: model.menuDiscoveryStatus, width: min(76, width - 2),
                            height: min(16, layout.contentHeight)
                        )
                        .background(.background)
                    }
                }.frame(width: width, height: layout.contentHeight)
                StatusView(model: model, width: width)
                Text(model.footer(width: width)).foregroundStyle(.info).lineLimit(1)
                    .frame(width: width, alignment: .leading)
            }
            .focusable()
            .onKeyPress { key in
                model.outputWidth = layout.outputWidth
                model.outputHeight = layout.outputHeight
                return handle(key)
            }
        }
    }

    func handle(_ press: KeyPress) -> KeyPressResult {
        let result = handleKey(press)
        if result == .handled { model.acknowledgeTerminalStatus() }
        return result
    }

    private func handleKey(_ press: KeyPress) -> KeyPressResult {
        if press.modifiers.contains(.ctrl) {
            if press.modifiers == .ctrl && press.key == .character("c") {
                return model.requestQuit() ? .ignored : .handled
            }
            if press.modifiers == .ctrl && press.key == .character("u"), model.menu == nil,
                model.launchForm?.draft != nil
            {
                model.launchForm?.draft?.text = ""
                return .handled
            }
            if press.modifiers == .ctrl && press.key == .character("u"), model.simulatorDraft != nil,
                model.simulatorCreation == nil
            {
                model.simulatorDraft?.name = ""
                return .handled
            }
            if press.modifiers == .ctrl && press.key == .character("u"), model.textPrompt != nil, model.menu == nil {
                model.textPrompt?.text = ""
                return .handled
            }
            // A URL or payload prompt opened over the view keeps its own Ctrl-U.
            if press.modifiers == .ctrl, model.settingsBrowser != nil, model.textPrompt == nil, model.menu == nil {
                switch press.key {
                case .character("r"): model.reloadBuildSettings()
                case .character("u"): model.editBuildSettingsFilter { $0 = "" }
                default: return .ignored
                }
                return .handled
            }
            return .ignored
        }
        if model.launchForm != nil && model.menu == nil {
            model.handleLaunchKey(press)
            return .handled
        }
        if model.textPrompt != nil && model.menu == nil {
            switch press.key {
            case .escape: model.back()
            case .return: model.submitTextPrompt()
            case .backspace: if model.textPrompt?.text.isEmpty == false { model.textPrompt?.text.removeLast() }
            case .character(let character): model.textPrompt?.text.append(character)
            case .space: model.textPrompt?.text.append(" ")
            default: break
            }
            return .handled
        }
        if model.simulatorDraft != nil && model.menu == nil {
            guard model.simulatorCreation == nil else {
                if press.key == .escape { model.back() }
                return .handled
            }
            switch press.key {
            case .escape: model.back()
            case .return: model.submitSimulator()
            case .backspace:
                if model.simulatorDraft?.name.isEmpty == false { model.simulatorDraft?.name.removeLast() }
            case .character(let character): model.simulatorDraft?.name.append(character)
            case .space: model.simulatorDraft?.name.append(" ")
            default: return .handled
            }
            return .handled
        }
        // Typing filters the settings, so workspace keys wait until the view closes.
        if model.settingsBrowser != nil && model.menu == nil {
            switch press.key {
            case .escape:
                if model.settingsBrowser?.query.isEmpty == false {
                    model.editBuildSettingsFilter { $0 = "" }
                } else {
                    model.closeBuildSettings()
                }
            case .return: if press.modifiers.isEmpty { model.copyBuildSetting() }
            case .tab: model.openBuildSettingsOptions()
            case .arrowUp: model.moveBuildSetting(-1)
            case .arrowDown: model.moveBuildSetting(1)
            case .pageUp: model.moveBuildSetting(-10)
            case .pageDown: model.moveBuildSetting(10)
            case .home: model.moveBuildSetting(-Int.max / 2)
            case .end: model.moveBuildSetting(Int.max / 2)
            case .backspace: model.editBuildSettingsFilter { if !$0.isEmpty { $0.removeLast() } }
            case .character(let character): model.editBuildSettingsFilter { $0.append(character) }
            case .space: model.editBuildSettingsFilter { $0.append(" ") }
            default: break
            }
            return .handled
        }
        if model.loading && (press.key == .escape || press.key == .character("x")) {
            model.cancelPending()
            return .handled
        }
        if model.menu != nil {
            switch press.key {
            case .escape: model.back()
            case .arrowUp: model.menu!.index = max(0, model.menu!.index - 1)
            case .arrowDown: model.menu!.index = min(max(0, model.menu!.filtered.count - 1), model.menu!.index + 1)
            case .pageUp: model.menu!.index = max(0, model.menu!.index - 10)
            case .pageDown: model.menu!.index = min(max(0, model.menu!.filtered.count - 1), model.menu!.index + 10)
            case .return:
                if !press.modifiers.isEmpty { return .handled }
                if !model.loading { model.activateMenu() }
                if model.quitRequested { return .ignored }
            case .backspace:
                if !model.menu!.query.isEmpty {
                    model.menu!.query.removeLast()
                    model.menu!.index = 0
                }
            case .character(let character):
                if model.menu?.searchable == false {
                    if character == "q" { model.back() }
                    return .handled
                }
                model.menu!.query.append(character)
                model.menu!.index = 0
            case .space:
                model.menu!.query.append(" ")
                model.menu!.index = 0
            default: return .ignored
            }
            return .handled
        }
        if model.showingDevices && model.filteringDevices {
            switch press.key {
            case .escape: model.clearDeviceFilter()
            case .return:
                model.filteringDevices = false
                // Opening the action menu would cancel the pending device action.
                if !model.loading { model.activate() }
            case .arrowUp: model.move(-1)
            case .arrowDown: model.move(1)
            case .pageUp: model.move(-10)
            case .pageDown: model.move(10)
            case .backspace: if !model.deviceQuery.isEmpty { model.deviceQuery.removeLast() }
            case .character(let character): model.deviceQuery.append(character)
            case .space: model.deviceQuery.append(" ")
            default: break
            }
            return .handled
        }
        if model.showingDevices {
            switch press.key {
            case .arrowUp, .character("k"): model.move(-1)
            case .arrowDown, .character("j"): model.move(1)
            case .pageUp: model.move(-10)
            case .pageDown: model.move(10)
            case .home, .character("g"): model.jump(last: false)
            case .end, .character("G"): model.jump(last: true)
            case .return: if !model.loading { model.activate() }
            case .escape: model.back()
            case .character("d"): model.showingDevices = false
            case .character("/"): model.filteringDevices = true
            case .character("n"): if !model.loading { model.newSimulator() }
            case .character("p"): if let device = model.selectedDevice { model.toggleDevicePin(device) }
            case .character("R"): model.refreshDevices(force: true)
            case .character("i"): model.information()
            case .character("q") where press.modifiers.isEmpty: return model.requestQuit() ? .ignored : .handled
            default: break
            }
            return .handled
        }
        switch press.key {
        case .tab: model.pane = (model.pane + (press.modifiers.contains(.shift) ? 2 : 1)) % 3
        case .character("1"): model.pane = 0
        case .character("2"): model.pane = 1
        case .character("3"): model.pane = 2
        case .character("d"): model.showDevices()
        case .character("s"): model.showBuildSettings()
        case .arrowUp, .character("k"): model.move(-1)
        case .arrowDown, .character("j"): model.move(1)
        case .pageUp: if model.pane >= 2 { model.move(-10) }
        case .pageDown: if model.pane >= 2 { model.move(10) }
        case .home, .character("g"): model.jump(last: false)
        case .end, .character("G"): model.jump(last: true)
        case .return: model.activate()
        case .escape: model.back()
        case .character("n"): model.highlightLocation(1)
        case .character("N"): model.highlightLocation(-1)
        case .character("e"): if !model.cloudMode { model.openLaunchEditor() }
        case .character("p"): if !model.cloudMode { model.showPackages() }
        case .character("b"): model.queue(.build)
        case .character("r"): if model.cloudMode { model.refreshCloud(offerSetup: true) } else { model.queue(.run) }
        case .character("t"): model.testMenu()
        case .character("w"): model.watchMenu()
        case .character("z"): if !model.cloudMode { model.queue(.analyze) }
        case .character("x"): model.cancelSelected()
        case .character("c"): if !model.cloudMode { model.requestClearCache() }
        case .character("R"): if !model.cloudMode { model.reload() }
        case .character("L"): if model.cloudMode && !model.cloudPage.next.isEmpty { model.refreshCloud(older: true) }
        case .character("a"): if model.cloudMode { model.openArtifacts() } else { model.openAppActions() }
        case .character("o"): model.openProject()
        case .character("m"): model.toggleMode()
        case .character("v"): if model.showingUnifiedLog { model.toggleUnifiedLog() } else { model.toggleOutput() }
        case .character("u"): model.toggleUnifiedLog()
        case .character("f"):
            guard model.showingUnifiedLog else { return .ignored }
            model.openUnifiedLogFilters()
        case .character("y"): model.copyOutput()
        case .character("Y"): if !model.cloudMode { model.copyActivityPath() }
        case .character("A"): if !model.cloudMode { model.archiveMenu() }
        case .character("["), .character("]"):
            // Raw log pages show the run's output, not its unified log.
            if model.showingUnifiedLog { model.toggleUnifiedLog() }
            model.logPage(older: press.key == .character("["))
        case .character("i"): model.information()
        case .character("?"): model.showDetail(Self.help)
        case .character("q") where press.modifiers.isEmpty:
            if model.detailText == Self.help {
                model.back()
                return .handled
            }
            return model.requestQuit() ? .ignored : .handled
        case .character(":"): model.actionMenu()
        default: return .ignored
        }
        return .handled
    }

    static let help = """
        Navigation
          1 / 2 / 3       Build / Activity / Output
          d               Simulators and devices
          s               Build settings of the scheme and destination
          Tab / Shift-Tab Cycle panes
          j / k / arrows  Select or scroll
          g / G           First / last, top / follow output
          Enter           Choose a value or inspect results
          Esc             Back, cancel result loading
          :               Search actions
          i               Full status and paths
          q / Ctrl-C      Quit and cancel active commands

        Local
          p               Packages and dependency actions
          :               Screenshot, Record, Clean status bar
          Esc             Stop and save a recording
          b               Build
          r               Build and run
          :debug          Debug the selected run or run with debugger
          a               Relaunch, reinstall, or uninstall the app, show
                          its data folder, or erase the simulator
          e               Edit launch arguments and environment variables
          t               Tests, repetition, coverage, and sanitizers
          A               Archive for a device or the Mac, or export
                          an archive
          w               Watch files: build, run, or test after each change
          z               Analyze with Xcode's static analyzer
          x               Cancel the selected activity
          c               Clear managed DerivedData
          R               Reload schemes and destinations
          [ / ]           Older / newer raw log page

        Devices
          /               Filter by name, OS, kind, or state
          n               New simulator, in Local mode
          p               Pin or unpin the highlighted device
          R               Refresh simulators and devices
          Enter           Device actions, including Screenshot and Record
          Esc             Clear the filter, then close
          d               Close
          Ctrl-U          Clear the new simulator name

        Build settings
          Type            Filter by setting name or value
          Enter           Copy NAME = value
          Tab             Show another configuration, or compare
                          with a configuration or destination
          Ctrl-R          Ask Xcode again
          Ctrl-U          Clear the filter
          Esc             Clear the filter, then close

        Cloud, read-only
          m               Switch Local / Cloud
          r               Refresh runs
          L               Load older runs
          a               Download artifacts
          Enter           Inspect a test-result artifact
          x               Cancel a download or result load

        Output
          n / N           Highlight the next / previous file location
          Enter           Open the highlighted location in $VISUAL,
                          $EDITOR, or Xcode
          Esc             Clear the highlight
          v               Concise / raw output
          u               Unified log (os_log and Logger) of the selected run
          f               Unified log filters: level, subsystem, category
          y               Copy displayed output
          Y               Copy the crash report path of a crashed run,
                          or the path of an archive or exported file
          o               Open the project in Xcode

        Pickers
          Type            Filter the list
          Up / Down       Select a row
          Enter           Choose
          Esc             Back
        """
}

private struct HeaderView: View {
    let model: WorkspaceModel
    let width: Int
    var body: some View {
        let flags = model.cloudMode ? "" : model.sanitizerLabel
        HStack(spacing: 1) {
            Text(" lazyxcode").bold().foregroundStyle(.info)
            let available = width - (width >= 80 ? 43 : 30) - (flags.isEmpty ? 0 : flags.count + 1)
            if available > 0 { Text(OutputFormatter.truncate(model.container.name, width: available)).bold() }
            if !flags.isEmpty { Text(flags).bold().foregroundStyle(.warning) }
            Spacer(minLength: 0)
            if width >= 80 { Text("[d] Devices").foregroundStyle(.info) }
            Text(model.cloudMode ? "Cloud  [m] Local " : "Local  [m] Cloud ").foregroundStyle(.muted)
        }.frame(width: width, height: 1, alignment: .leading)
    }
}

private struct PaneTabs: View {
    let pane: Int
    let width: Int
    var body: some View {
        HStack(spacing: 1) {
            ForEach(Array(["[1] Build", "[2] Activity", "[3] Output"].enumerated()), id: \.offset) {
                index, title in
                Text(title).bold()
                    .foregroundStyle(index == pane ? SemanticShapeStyle.info : SemanticShapeStyle.muted)
                    .background(index == pane ? SemanticShapeStyle.selection : SemanticShapeStyle.background)
            }
            Spacer(minLength: 0)
            if width >= 50 { Text("[d] Devices ").foregroundStyle(.info) }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 1)
    }
}

private struct StatusView: View {
    let model: WorkspaceModel
    let width: Int
    var body: some View {
        let status = OutputFormatter.sanitize(
            model.showingDevices && !model.loading
                ? model.deviceStatus
                : model.cloudMode && !model.loading ? model.cloudNotice?.text ?? model.cloudStatus : model.status
        )
        .replacingOccurrences(of: "\n", with: " · ")
        HStack(spacing: 1) {
            let discovering =
                model.showingDevices
                ? model.deviceRefresh != nil || model.simulatorCreation != nil
                : !model.cloudMode && model.discoveryStatus != nil
            if discovering { DiscoverySpinner().padding(.leading, 1) }
            Text(
                OutputFormatter.truncate(
                    discovering ? status : " " + status, width: max(1, width - (discovering ? 16 : 13)))
            )
            .foregroundStyle(.muted)
            Spacer(minLength: 0)
            Text(model.recording?.phase == .recording ? "REC  [i] " : "[i] Details ").foregroundStyle(.info)
        }.frame(width: width, height: 1, alignment: .leading)
    }
}

private struct WorkspacePanes: View {
    let model: WorkspaceModel
    let build: BuildPaneState
    let layout: WorkspaceLayout
    var body: some View {
        if layout.compact {
            if model.pane == 0 {
                BuildPane(state: build, width: layout.width, height: layout.contentHeight)
            } else if model.pane == 1 {
                ActivityPane(model: model, width: layout.width, height: layout.contentHeight)
            } else {
                OutputPane(model: model, width: layout.width, height: layout.contentHeight)
            }
        } else {
            HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 0) {
                    BuildPane(state: build, width: layout.sidebar, height: layout.buildHeight)
                    ActivityPane(model: model, width: layout.sidebar, height: layout.contentHeight - layout.buildHeight)
                }.frame(width: layout.sidebar, height: layout.contentHeight)
                OutputPane(model: model, width: layout.width - layout.sidebar, height: layout.contentHeight)
            }.frame(width: layout.width, height: layout.contentHeight)
        }
    }
}

struct Pane<Content: View>: View {
    let title: String
    var caption = ""
    let focused: Bool
    let width: Int
    let height: Int
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if height > 2 { content }
            Spacer(minLength: 0)
        }
        .frame(width: max(0, width - 4), height: max(0, height - 2), alignment: .topLeading)
        .padding(.horizontal, 2).padding(.vertical, 1)
        .frame(width: width, height: max(2, height), alignment: .topLeading)
        .border(focused ? SemanticShapeStyle.info : SemanticShapeStyle.muted)
        .overlay(alignment: .topLeading) {
            Text(" " + OutputFormatter.truncate(title, width: width - 6) + " ")
                .bold().foregroundStyle(focused ? SemanticShapeStyle.info : SemanticShapeStyle.muted)
                .background(.background).padding(.leading, 2)
        }
        .overlay(alignment: .bottomTrailing) {
            if !caption.isEmpty {
                Text(" " + OutputFormatter.truncate(caption, width: width - 6) + " ")
                    .foregroundStyle(.muted).background(.background).padding(.trailing, 2)
            }
        }
    }
}

private struct BuildPane: View {
    let state: BuildPaneState
    let width: Int
    let height: Int
    var expanded: Bool { height >= (state.cloudMode ? 10 : 8) }
    var body: some View {
        Pane(
            title: state.cloudMode
                ? "[1] Build · read only" : "[1] Build" + (state.watch.map { " · Watch: \($0)" } ?? ""),
            caption: state.cloudMode ? "" : state.hasLaunchOverrides ? "[e] Launch · Overrides" : "[e] Launch settings",
            focused: state.focused, width: width, height: height
        ) {
            ForEach(Array(state.settings.enumerated()), id: \.offset) { index, setting in
                if index < 2 || height >= 5 {
                    settingRow(setting, selected: state.focused && state.selectedRow == index)
                }
                // The destination's platform and OS, under its row.
                if index == 1, !state.cloudMode, height >= 9 {
                    Text("  " + state.destinationDetail).foregroundStyle(.muted).lineLimit(1)
                }
            }
            if state.cloudMode {
                if height >= 10 { Text("Read only · [r] Refresh").foregroundStyle(.muted).lineLimit(1) }
            } else {
                if height >= 12 {
                    Text("")
                    Text("[b] Build  [r] Run  [t] Test").foregroundStyle(.info).lineLimit(1)
                }
                if height >= 10 {
                    Text(state.cacheDetail).foregroundStyle(state.cacheWarning ? .warning : .muted).lineLimit(1)
                }
            }
        }
    }
    private func settingRow(_ setting: BuildPaneState.Setting, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if expanded {
                Text(setting.label).foregroundStyle(.muted).lineLimit(1)
            }
            HStack(spacing: 0) {
                Text(selected ? "› " : "  ")
                if setting.busy { DiscoverySpinner().padding(.trailing, 1) }
                Text((expanded ? "" : setting.label + ": ") + setting.value).lineLimit(1)
            }
            .foregroundStyle(selected ? SemanticShapeStyle.info : SemanticShapeStyle.foreground)
            .frame(width: max(1, width - 4), alignment: .leading)
            .background(selected ? SemanticShapeStyle.selection : SemanticShapeStyle.background)
            .lineLimit(1)
        }
    }
}

private struct ActivityPane: View {
    let model: WorkspaceModel
    let width: Int
    let height: Int
    private struct Row: Identifiable {
        let id: String
        let status: String
        let title: String
        let detail: String
        let duration: String
    }
    private var rows: [Row] {
        if model.cloudMode {
            return model.cloudPage.items.map { run in
                Row(
                    id: run.id, status: run.statusLabel,
                    title:
                        "#\(Int(run.attributes["number"].number)) \(model.cloudPage.related(run, "workflow")?.name ?? "Cloud build")",
                    detail: model.cloudPage.related(run, "sourceBranchOrTag")?.name ?? "",
                    duration: BuildOutput.duration(run.duration(now: model.clock)))
            }
        }
        return model.records.map { record in
            let flags = record.sanitizers.map { $0.label + " " } ?? ""
            let requester = record.requester.map { "[\($0)] " } ?? ""
            let operation =
                record.repetitionLabel.map { $0 + " · " + requester }
                ?? (requester + record.operationLabel + (record.scheme.isEmpty ? "" : " · "))
            return Row(
                id: record.id, status: record.statusLabel, title: flags + operation + record.scheme,
                detail: ([record.simulator.name] + [record.configuration].compactMap { $0 }).joined(separator: " · "),
                duration: record.duration)
        }
    }
    var body: some View {
        let rows = rows
        let selected = model.cloudMode ? model.selectedCloud?.id : model.selectedRecord?.id
        let index = rows.firstIndex { $0.id == selected } ?? 0
        let expanded = height >= 10
        let count = max(1, (height - 2) / (expanded ? 2 : 1))
        let start = max(0, min(index - count / 2, rows.count - count))
        Pane(
            title: "[2] Activity", caption: rows.isEmpty ? "" : "\(index + 1)/\(rows.count)",
            focused: model.pane == 1, width: width, height: height
        ) {
            if rows.isEmpty {
                Text(model.cloudMode ? "No Cloud runs" : "No activities yet").foregroundStyle(.muted).lineLimit(1)
                if height >= 6 {
                    Text(model.cloudMode ? "[r] Refresh runs" : "[b] Start a build").foregroundStyle(.info).lineLimit(1)
                }
            }
            ForEach(Array(rows.dropFirst(start).prefix(count))) { row in
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 1) {
                        Text(row.id == selected ? "›" : " ")
                        Text(row.status).foregroundStyle(activityStyle(row.status))
                        Text(
                            OutputFormatter.truncate(
                                row.title, width: max(1, width - row.status.count - row.duration.count - 9)))
                        Spacer(minLength: 0)
                        Text(row.duration).foregroundStyle(.muted)
                    }
                    if expanded {
                        Text("  " + row.detail).foregroundStyle(.muted).lineLimit(1)
                    }
                }.frame(width: max(1, width - 4), alignment: .leading)
                    .background(row.id == selected ? SemanticShapeStyle.selection : SemanticShapeStyle.background)
            }
        }
    }
}

private func activityStyle(_ status: String) -> SemanticShapeStyle {
    switch status {
    case "OK", "PASS", "TESTS": .success
    case "FAIL", "CRASH": .danger
    case "STOP", "SKIP": .muted
    default: .info
    }
}

private struct OutputPane: View {
    let model: WorkspaceModel
    let width: Int
    let height: Int
    var body: some View {
        let lines = model.outputLines(width: max(1, width - 4))
        let count = max(1, height - 2)
        let end = max(0, lines.count - count)
        let empty =
            !model.cloudMode && model.selectedRecord == nil && model.detailText == nil && model.pausedOutput == nil
        let offset = empty ? 0 : model.follow ? end : min(end, model.outputOffset)
        let unified = model.showingUnifiedLog
        let active =
            model.cloudMode
            ? model.selectedCloud?.active == true
            : model.selectedRecord?.phase.active == true || unified && model.unifiedLogStreaming
        let label =
            model.detailText != nil
            ? "Details"
            : unified ? "Unified log" : (model.cloudMode ? model.cloudRaw : model.raw) ? "Raw" : "Summary"
        let position = "\(min(lines.count, offset + 1))-\(min(lines.count, offset + count))/\(lines.count)"
        let state =
            model.detailText != nil
            ? (model.recording?.message == model.detailText ? "Capture" : "Esc back")
            : empty
                ? "Ready"
                : model.pageEnd != nil && !model.cloudMode
                    ? "[ / ] pages · G live"
                    : !model.follow && !model.showingCloudSummary ? "Paused · G follow" : active ? "Live" : "End"
        Pane(
            title: "[3] Output · " + label, caption: state + " · " + position,
            focused: model.pane == 2, width: width, height: height
        ) {
            let highlight = model.highlightIndex(in: lines)
            let locations = model.outputLocations(in: lines)
            ForEach(Array(lines.enumerated().dropFirst(offset).prefix(count)), id: \.offset) { index, line in
                outputRow(line, location: locations[line.line])
                    .foregroundStyle(unified ? unifiedLogStyle(at: index, in: lines) : outputStyle(line.source))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        line.line == highlight ? SemanticShapeStyle.selection : SemanticShapeStyle.background)
            }
        }
        .linkStyle(.plain)
    }

    /// A row naming a file location links to the file. SwiftTUI writes the OSC 8 hyperlink only in terminals that
    /// support one, and plain text elsewhere.
    private func outputRow(_ line: OutputLine, location: CodeLocation?) -> Text {
        let text = line.text.isEmpty ? " " : line.text
        guard let location else { return Text(text) }
        return Text("\(Link(Text(text), destination: LinkDestination(location.url)))")
    }
}

func outputStyle(_ line: String) -> SemanticShapeStyle {
    if line.contains("error:") || line.contains("✗") || line.contains("FAILED") || line.hasPrefix("[FAIL]") {
        return .danger
    }
    if line.contains("AddressSanitizer:") || line.contains("UndefinedBehaviorSanitizer:") { return .danger }
    if line.contains("ThreadSanitizer:") { return .warning }
    if line == "CRASH" || line.hasPrefix("[CRASH]") || line.hasPrefix("[lazyxcode] App crashed:") {
        return .danger
    }
    // The crashed app's own stack frames.
    if line.hasPrefix("▸ ") || line.hasPrefix("  ▸ ") { return .warning }
    // Analyzer issues that the previous analysis of the scheme didn't find, and ones it found that are gone.
    if line.hasPrefix("  new ") { return .warning }
    if line.hasPrefix("  resolved ") { return .muted }
    if line.contains("warning:") { return .warning }
    if line.contains("✓") || line.contains("SUCCEEDED") { return .success }
    if line.hasPrefix("BUILD ") || line.hasPrefix("DIAGNOSTICS") || line.hasPrefix("TEST SUITES")
        || line.hasPrefix("ANALYZER ISSUES")
        || line == "APP CONSOLE" || line == "DEPLOYMENT" || line == "ARCHIVE" || line == "EXPORT" || line.contains("●")
    {
        return .info
    }
    return .foreground
}

private struct MenuView: View {
    let menu: MenuState
    let discoveryStatus: String?
    let width: Int
    let height: Int
    var body: some View {
        let items = menu.filtered
        let count = max(1, height - (menu.searchable ? 4 : 3))
        let start = max(0, min(menu.index - count / 2, items.count - count))
        Pane(
            title: menu.title, caption: "\(items.isEmpty ? 0 : menu.index + 1)/\(items.count)", focused: true,
            width: width, height: height
        ) {
            if let prompt = menu.numberPrompt {
                Text(prompt + " " + menu.query + "▏").foregroundStyle(.info).lineLimit(1)
            } else if menu.searchable {
                Text("/ " + (menu.query.isEmpty ? "Type to filter…" : menu.query) + "▏").foregroundStyle(.info)
                    .lineLimit(1)
            }
            if let discoveryStatus {
                HStack(spacing: 1) {
                    DiscoverySpinner()
                    Text(discoveryStatus).foregroundStyle(.muted).lineLimit(1)
                }
            } else {
                Text(menu.numberPrompt == nil ? "↑↓ Select · Enter Choose · Esc Back" : "Enter Apply · Esc Back")
                    .foregroundStyle(.muted).lineLimit(1)
            }
            if items.isEmpty && discoveryStatus == nil {
                Text(menu.query.isEmpty ? "No items available." : "No matches. Delete to clear filter.")
                    .foregroundStyle(.muted).lineLimit(1)
            }
            ForEach(Array(items.enumerated().dropFirst(start).prefix(count)), id: \.element.id) { index, item in
                Text((menu.index == index ? "› " : "  ") + item.displayTitle(width: width - 6))
                    .foregroundStyle(menu.index == index ? SemanticShapeStyle.info : SemanticShapeStyle.foreground)
                    .frame(width: max(1, width - 4), alignment: .leading)
                    .background(menu.index == index ? SemanticShapeStyle.selection : SemanticShapeStyle.background)
                    .lineLimit(1)
            }
        }
    }
}

/// One wrapped row of output. Continuation rows share their source line's style.
struct OutputLine: Equatable {
    var text: String
    var source: String
    /// The index of the source line in the output.
    var line = 0
}

extension OutputFormatter {
    static func cellWidth(_ character: Character) -> Int {
        let scalars = character.unicodeScalars
        if scalars.contains(where: { $0.properties.isEmojiPresentation || $0.value == 0xFE0F }) { return 2 }
        if scalars.contains(where: { scalar in
            [
                0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF,
                0xFE10...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD,
            ].contains { $0.contains(Int(scalar.value)) }
        }) {
            return 2
        }
        return 1
    }
    static func wrappedLines(_ text: String, width: Int, limit: Int? = 2000) -> [OutputLine] {
        let width = max(1, width)
        return lines(text, limit: limit).enumerated().flatMap { index, line -> [OutputLine] in
            guard !line.isEmpty else { return [OutputLine(text: "", source: "", line: index)] }
            // Each printable ASCII byte occupies exactly one terminal cell.
            if line.utf8.allSatisfy({ $0 >= 32 && $0 < 127 }) {
                let bytes = line.utf8
                if bytes.count <= width { return [OutputLine(text: line, source: line, line: index)] }
                return stride(from: 0, to: bytes.count, by: width).map { start in
                    let row = bytes.dropFirst(start).prefix(width)
                    return OutputLine(text: String(decoding: row, as: UTF8.self), source: line, line: index)
                }
            }
            var current = ""
            var cells = 0
            var result: [OutputLine] = []
            for character in line.replacingOccurrences(of: "\t", with: "    ") {
                let next = cellWidth(character)
                if cells + next > width && !current.isEmpty {
                    result.append(OutputLine(text: current, source: line, line: index))
                    current = ""
                    cells = 0
                }
                current.append(character)
                cells += next
            }
            if !current.isEmpty { result.append(OutputLine(text: current, source: line, line: index)) }
            return result
        }
    }
}

extension WorkspaceModel {
    func actionMenu() {
        var items: [MenuItem] = [
            MenuItem("Manage simulators and devices") {
                self.closeMenu()
                self.showDevices()
            },
            MenuItem("Open project in Xcode") {
                self.closeMenu()
                self.openProject()
            },
            MenuItem("Switch to \(cloudMode ? "Local" : "Cloud")") { self.toggleMode() },
            MenuItem("Toggle concise / raw output") {
                self.closeMenu()
                self.toggleOutput()
            },
            MenuItem(showingUnifiedLog ? "Show output" : "Show unified log (os_log and Logger)") {
                self.closeMenu()
                self.toggleUnifiedLog()
            },
            MenuItem("Unified log filters") {
                if !self.showingUnifiedLog { self.toggleUnifiedLog() }
                // Cloud mode has no unified log.
                if self.showingUnifiedLog { self.openUnifiedLogFilters() } else { self.closeMenu() }
            },
            MenuItem("Copy displayed output") {
                self.closeMenu()
                self.copyOutput()
            },
            MenuItem("Copy crash report path") {
                self.closeMenu()
                self.copyCrashReportPath()
            },
            MenuItem("Show full status and paths") {
                self.closeMenu()
                self.information()
            },
            MenuItem("Keyboard help") {
                self.closeMenu()
                self.showDetail(WorkspaceView.help)
            },
        ]
        if cloudMode {
            items += [
                MenuItem("Refresh Cloud builds") {
                    self.closeMenu()
                    self.refreshCloud()
                },
                MenuItem("Choose product") { self.openCloudProducts() },
                MenuItem("Choose workflow") {
                    self.buildRow = 1
                    self.openCloudSetting()
                },
                MenuItem("Download artifact") { self.openArtifacts() },
                MenuItem("Inspect test results") { self.openArtifacts(resultsOnly: true) },
            ]
            items += cloudAccountItems()
        } else {
            items += [
                MenuItem("Packages") { self.showPackages() },
                MenuItem("Create simulator") {
                    self.closeMenu()
                    self.newSimulator()
                },
            ]
            items += targetSimulatorItems()
            items += captureActions()
            items += [
                MenuItem("Build") {
                    self.closeMenu()
                    self.queue(.build)
                },
                MenuItem("Build and run") {
                    self.closeMenu()
                    self.queue(.run)
                },
            ]
            if let run = selectedRecord, canDebug(run) {
                items.append(debuggerAction("Debug", on: run.simulator) { self.debug(run) })
            }
            items += [
                debuggerAction("Run with debugger", on: destination) {
                    self.queue(.run, debugger: self.attachDebugger)
                },
                MenuItem("Launch arguments and environment variables") {
                    self.closeMenu()
                    self.openLaunchEditor()
                },
                MenuItem("Relaunch, reinstall, or uninstall the app without building") { self.openAppActions() },
                MenuItem("Run tests...") { self.testMenu() },
                MenuItem("Watch files...") { self.watchMenu() },
                MenuItem("Analyze") {
                    self.closeMenu()
                    self.queue(.analyze)
                },
                MenuItem("Archive for distribution") { self.startArchive() },
                MenuItem("Export an archive...") { self.exportArchiveMenu() },
                MenuItem("Copy archive or exported file path") {
                    self.closeMenu()
                    self.copyActivityPath()
                },
                MenuItem("Inspect test activity") {
                    if let record = self.selectedRecord { self.openTestActivity(record) }
                },
                MenuItem("Cancel selected activity") {
                    self.closeMenu()
                    self.cancelSelected()
                },
                MenuItem("Clear managed DerivedData") {
                    self.closeMenu()
                    self.requestClearCache()
                },
                MenuItem("Set up editor completion (buildServer.json)") {
                    self.closeMenu()
                    self.setUpEditor()
                },
                MenuItem("Search and compare build settings") {
                    self.closeMenu()
                    self.showBuildSettings()
                },
                MenuItem("Reload schemes and destinations") {
                    self.closeMenu()
                    self.reload()
                },
                MenuItem("Choose scheme") { self.openBuildSetting(0) },
                MenuItem("Choose target") { self.openBuildSetting(1) },
                MenuItem("Choose configuration") { self.openBuildSetting(2) },
                MenuItem("Choose project or workspace") { self.openContainers() },
            ]
            items += sanitizerItems(refresh: actionMenu)
        }
        showMenu("Actions", items)
    }
}

struct TerminalApplication: SwiftTUIRuntime.App {
    var model: WorkspaceModel?
    nonisolated init() { model = nil }
    init(model: WorkspaceModel) {
        self.model = model
        model.start()
    }
    var body: some Scene {
        WindowGroup("lazyxcode") {
            if let model { WorkspaceView(model: model) }
        }.exitOnKeys([KeyPress(.character("q")), KeyPress(.character("c"), modifiers: .ctrl), KeyPress(.return)])
    }
}
