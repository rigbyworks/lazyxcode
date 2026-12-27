import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI

enum CLI {
    static var version: String { BuildVersion.value }
    static let help = """
        Usage: lazyxcode [--help | --version | --snapshot]
               lazyxcode build | run | test | analyze [--scheme <name>] [--destination <udid|name>]
                    [--configuration <name>] [--json] [--standalone]
               lazyxcode build | test --watch
               lazyxcode last [--kind build|run|test|analyze|archive|export] [--id <id>] [--json]
               lazyxcode activities [--limit <n>] [--json]
               lazyxcode logs [--lines <n>] [--follow [--unified]]
               lazyxcode screenshot [--clean]
               lazyxcode schemes [--json]
               lazyxcode destinations [--scheme <name>] [--json]
               lazyxcode settings [--target <name>] [--filter <text>] [--json]
               lazyxcode mcp [--directory <path>]
               lazyxcode lsp setup [--force]
               lazyxcode cache [status | prune | clear [--all]]

        Run from a directory containing an Xcode project or workspace.
        Requires macOS 15+ and full Xcode 16.3+.

          --help, -h  Show this help
          --version   Show the installed version
          --snapshot  Render a sample workspace without Xcode or a terminal
          build       Build without the TUI, using the saved scheme, destination, and configuration.
                      See lazyxcode build --help.
          run         Build, run, and stream the app's output. See lazyxcode run --help.
          test        Build and run tests. Add --only <test> for some. See lazyxcode test --help.
                      Add --watch to build or test again after each change to the project's files.
          analyze     Run the static analyzer and mark its issues new, unchanged, or resolved since the
                      previous analysis. See lazyxcode analyze --help.
          last        Show the latest build, run, or test result. See lazyxcode last --help.
          activities  List recent builds, runs, and tests with their IDs.
          logs        Print or follow the app's console output, or with --follow --unified its
                      os_log and Logger messages. See lazyxcode logs --help.
          screenshot  Save a PNG of the saved simulator or device and print the path.
          schemes     List the project's schemes.
          destinations
                      List the destinations Xcode offers for a scheme, with their UDIDs.
          settings    Print the resolved build settings of the scheme and destination. See
                      lazyxcode settings --help.
          mcp         Serve build, run, test, and results to coding agents over MCP. See lazyxcode mcp --help.
          lsp setup   Give sourcekit-lsp in your editor the selected scheme's compiler arguments. See lazyxcode lsp --help.
          cache       Show or clean up lazyxcode's DerivedData. See lazyxcode cache --help.

        When lazyxcode is open in this directory, build, run, test, and analyze run in it and show live in its
        Activity pane. Add --standalone to run them on their own.

        Keys: b build, r run, t tests, z analyze, s build settings, u unified log, m cloud, : actions, ? help,
        q quit.
        """
}

@main
enum EntryPoint {
    @MainActor static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--help"] || arguments == ["-h"] {
            print(CLI.help)
            return
        }
        if arguments == ["--version"] {
            print("lazyxcode \(CLI.version)")
            return
        }
        if arguments.first == "screenshot" {
            let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let command = Task {
                await ScreenshotCommand.run(Array(arguments.dropFirst()), directory: directory)
            }
            let signals = ActivityCommand.cancelOnSignals(command)
            let status = await command.value
            for source in signals { source.cancel() }
            exit(status)
        }
        if arguments.first == "cache" {
            let status = CacheCommand.run(
                Array(arguments.dropFirst()), cache: BuildCache(),
                directory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            ) { print($0) }
            exit(status)
        }
        if let name = arguments.first.flatMap(HistoryCommand.Name.init(rawValue:)) {
            let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let command = Task { @MainActor in
                await HistoryCommand.run(name, Array(arguments.dropFirst()), directory: directory)
            }
            // Ctrl-C stops a followed log, including the log stream process behind --unified.
            let signals = name == .logs ? ActivityCommand.cancelOnSignals(command) : []
            let status = await command.value
            for source in signals { source.cancel() }
            exit(status)
        }
        if let name = arguments.first.flatMap(DiscoveryCommand.Name.init(rawValue:)) {
            exit(
                await DiscoveryCommand.run(
                    name, Array(arguments.dropFirst()),
                    directory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)))
        }
        if arguments.first == "settings" {
            exit(
                await SettingsCommand.run(
                    Array(arguments.dropFirst()),
                    directory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)))
        }
        if arguments.first == "mcp" {
            exit(
                await MCPCommand.run(
                    Array(arguments.dropFirst()),
                    currentDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)))
        }
        if let name = arguments.first, name == "lsp" || name == "bsp" {
            exit(
                await LSPCommand.run(
                    name, Array(arguments.dropFirst()),
                    currentDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)))
        }
        if let name = arguments.first, let operation = ActivityCommand.operations[name] {
            let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let command = Task { @MainActor in
                await ActivityCommand.run(operation, Array(arguments.dropFirst()), directory: directory)
            }
            let signals = ActivityCommand.cancelOnSignals(command)
            let status = await command.value
            for source in signals { source.cancel() }
            exit(status)
        }
        if !arguments.isEmpty && arguments != ["--snapshot"] {
            FileHandle.standardError.write(Data("lazyxcode: unknown argument \(arguments[0]); use --help\n".utf8))
            exit(2)
        }
        if arguments == ["--snapshot"] {
            let model = WorkspaceModel(containers: [
                Container(kind: .workspace, name: "Example.xcworkspace", path: "/Example.xcworkspace")
            ])
            model.scheme = "Example"
            model.schemes = ["Example"]
            model.destinations = [
                Destination(id: "example", name: "iPhone Simulator", os: "18.4", platform: "iOS Simulator")
            ]
            model.destinationID = "example"
            model.schemeConfigurations = SchemeConfigurations(run: "Debug", test: "Debug")
            model.status = "Ready"
            RenderOnce.print(WorkspaceView(model: model, live: false).frame(width: 110, height: 28), width: 110)
            return
        }
        let resumeToken = TerminalSession.consumeResumeToken()
        do {
            let currentDirectory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).standardizedFileURL
                .path
            let containers = try Container.discover(in: URL(fileURLWithPath: currentDirectory))
            guard !containers.isEmpty else {
                throw AppError("no .xcworkspace or .xcodeproj found in the current directory")
            }
            try await XcodeClient().checkEnvironment()
            let executable = ProgramResume.resolvedExecutable(
                CommandLine.arguments.first, currentDirectory: currentDirectory)
            let terminalSession = TerminalSession.live(
                resumeToken: resumeToken, argv: [executable], cwd: currentDirectory)
            let model = WorkspaceModel(
                containers: containers, preferences: try Preferences.load(), buildCache: BuildCache(),
                devicePins: DevicePins(), terminalSession: terminalSession)
            // Lets `lazyxcode build | run | test` from other terminals and agents run here, in view.
            let control = ControlService(model: model)
            do { try await control.start(directory: URL(fileURLWithPath: currentDirectory)) } catch {
                model.startupNotice = "Commands from other shells won't run here: \(error.localizedDescription)"
            }
            terminalSession.reportResume()
            terminalSession.startObservingContinueSignal { [weak model] in model?.syncTerminalStatus(force: true) }
            terminalSession.beginPresenting()
            let signals = stopOnTermination(model)
            defer { for source in signals { source.cancel() } }
            do { try await SwiftTUILauncher.run(TerminalApplication(model: model)) } catch {
                terminalSession.stopObservingContinueSignal()
                terminalSession.endPresenting()
                await control.stop()
                await model.shutdown()
                terminalSession.finish(userInitiatedQuit: false)
                throw error
            }
            terminalSession.stopObservingContinueSignal()
            terminalSession.endPresenting()
            await control.stop()
            await model.shutdown()
            terminalSession.finish(userInitiatedQuit: model.quitRequested)
        } catch {
            FileHandle.standardError.write(Data("lazyxcode: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}

/// Stops xcodebuild at once when lazyxcode is told to end, since a busy Mac can take long to shut down the interface.
///
/// SwiftTUI handles SIGTERM. SIGHUP, from closing the terminal, would end lazyxcode immediately and leave xcodebuild
/// running without it, so shut down as for SIGTERM, and exit anyway if that takes too long without a terminal.
@MainActor private func stopOnTermination(_ model: WorkspaceModel) -> [any DispatchSourceSignal] {
    // Unlike SIG_IGN, a handler isn't inherited by the commands we start.
    signal(SIGHUP) { _ in }
    return [SIGHUP, SIGTERM].map { number in
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInitiated))
        source.setEventHandler { @Sendable in
            CommandRunner.stopXcodebuild()
            Task { @MainActor in model.stopUpdating() }
            guard number == SIGHUP else { return }
            kill(getpid(), SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) { _exit(128 + SIGHUP) }
        }
        source.resume()
        return source
    }
}
