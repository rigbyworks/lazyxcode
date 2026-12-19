import Darwin
import Dispatch
import Foundation
import LazyXcodeCore

/// `lazyxcode lsp setup` writes `buildServer.json`, and `lazyxcode bsp` is the build server it starts, so
/// SourceKit-LSP in a terminal editor gets the selected scheme's compiler arguments.
enum EditorCommand {
    static let help = """
        Usage: lazyxcode lsp setup [--force] [--directory <path>]

        Set up sourcekit-lsp so editors such as Neovim, Helix, Zed, and VS Code get completion, go to definition,
        and diagnostics for the scheme and destination selected in lazyxcode.

        setup writes buildServer.json in the project's directory. sourcekit-lsp reads it and starts lazyxcode bsp,
        a Build Server Protocol server that gives each file the compiler arguments of lazyxcode's builds. Build the
        scheme once for imports to resolve. After that, the editor follows each build and each change of scheme or
        destination in lazyxcode.

          --force              Replace a buildServer.json that starts another build server
          --directory <path>   Set up the project in this directory instead of the current one

        buildServer.json holds this Mac's path to lazyxcode, so add it to .gitignore.
        lazyxcode bsp [--directory <path>] is the server itself. sourcekit-lsp runs it.
        """

    static let serverHelp = """
        Usage: lazyxcode bsp [--directory <path>]

        The Build Server Protocol server that sourcekit-lsp starts from buildServer.json. It reads JSON-RPC on stdin
        and writes it on stdout. Run lazyxcode lsp setup to write buildServer.json.

          --directory <path>   Serve the project in this directory until the editor names its root
        """

    struct Options: Equatable {
        var directory: String?
        var force = false
        var help = false
    }

    typealias UsageError = ActivityCommand.UsageError

    static func parse(_ arguments: [String], allowForce: Bool) throws(UsageError) -> Options {
        var options = Options()
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            index += 1
            if argument == "--help" || argument == "-h" {
                options.help = true
            } else if argument == "--force" && allowForce {
                options.force = true
            } else if argument == "--directory" || argument.hasPrefix("--directory=") {
                let value: String
                if argument.hasPrefix("--directory=") {
                    value = String(argument.dropFirst("--directory=".count))
                } else if index < arguments.endIndex, !arguments[index].hasPrefix("--") {
                    value = arguments[index]
                    index += 1
                } else {
                    throw UsageError("--directory needs a value")
                }
                guard !value.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw UsageError("--directory needs a value")
                }
                options.directory = value
            } else {
                throw UsageError("unknown option \(argument)")
            }
        }
        return options
    }

    /// Runs `lazyxcode lsp …` or `lazyxcode bsp …` and returns the exit status.
    @MainActor
    static func run(
        _ command: String, _ arguments: [String], currentDirectory: URL, stateRoot: URL = Store.stateRoot,
        cacheRoot: URL = Store.cacheRoot, executable: String = executablePath(),
        output: @escaping (String) -> Void = { print($0) },
        errorOutput: @escaping (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    ) async -> Int32 {
        var arguments = arguments
        let name = command == "bsp" ? "bsp" : "lsp setup"
        let help = command == "bsp" ? serverHelp : help
        if command == "lsp" {
            if arguments.first == "--help" || arguments.first == "-h" {
                output(help)
                return 0
            }
            guard arguments.first == "setup" else {
                errorOutput(
                    "lazyxcode lsp: " + (arguments.first.map { "unknown command \($0)" } ?? "missing command setup"))
                errorOutput("\n" + help)
                return 2
            }
            arguments.removeFirst()
        }
        let options: Options
        do { options = try parse(arguments, allowForce: command == "lsp") } catch {
            errorOutput("lazyxcode \(name): \(error.message)\n\n\(help)")
            return 2
        }
        if options.help {
            output(help)
            return 0
        }
        let directory =
            options.directory.map { URL(fileURLWithPath: $0, relativeTo: currentDirectory) }?.standardizedFileURL
            ?? currentDirectory
        if command == "bsp" {
            return await serve(directory: directory, stateRoot: stateRoot, cacheRoot: cacheRoot)
        }
        let settings = await Task.detached {
            EditorBuildSettings.load(directory: directory, stateRoot: stateRoot, cacheRoot: cacheRoot)
        }.value
        guard settings.container != nil else {
            errorOutput("lazyxcode lsp setup: no .xcworkspace or .xcodeproj in \(directory.path)")
            return 2
        }
        do {
            let result = try EditorSetup.write(
                in: directory, executable: executable, version: CLI.version, force: options.force)
            output(EditorSetup.summary(result, settings: settings))
            return 0
        } catch {
            errorOutput("lazyxcode lsp setup: \(error.localizedDescription)")
            return 1
        }
    }

    /// The absolute path that started this process, keeping a symlink such as Homebrew's `bin/lazyxcode` so the path
    /// survives upgrades. Found on `PATH` when started by name.
    static func executablePath(
        _ argument0: String? = CommandLine.arguments.first,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let fallback = Bundle.main.executablePath ?? "lazyxcode"
        let resolved = ProgramResume.resolvedExecutable(
            argument0, currentDirectory: FileManager.default.currentDirectoryPath, fallback: fallback)
        if resolved.hasPrefix("/") { return resolved }
        for directory in (environment["PATH"] ?? "").split(separator: ":") where directory.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(resolved).path
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return fallback
    }

    /// Serves BSP on stdin and stdout until SourceKit-LSP sends `build/exit` or closes stdin.
    @MainActor
    static func serve(directory: URL, stateRoot: URL, cacheRoot: URL) async -> Int32 {
        fflush(stdout)
        let protocolOutput = FileHandle(fileDescriptor: dup(STDOUT_FILENO), closeOnDealloc: true)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        signal(SIGPIPE, SIG_IGN)
        let writer = DispatchQueue(label: "lazyxcode.bsp.output")
        let cache = CompileCommandCache()
        let server = BuildServer(
            directory: directory, version: CLI.version,
            load: { EditorBuildSettings.load(directory: $0, stateRoot: stateRoot, cacheRoot: cacheRoot, cache: cache) },
            signature: BuildServer.signature(stateRoot: stateRoot, cacheRoot: cacheRoot),
            send: { body in writer.async { try? protocolOutput.write(contentsOf: MessageFramer.frame(body)) } })
        let (bodies, input) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
        server.onExit = { input.finish() }
        let thread = Thread {
            var framer = MessageFramer()
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = chunk.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                for body in framer.append(Data(chunk[0..<count])) { input.yield(body) }
            }
            input.finish()
        }
        thread.name = "lazyxcode.bsp.input"
        thread.start()
        for await body in bodies { server.receive(body) }
        writer.sync {}
        return 0
    }
}

extension WorkspaceModel {
    /// The `:` menu's way to run `lazyxcode lsp setup` for the open project.
    func setUpEditor(
        stateRoot: URL = Store.stateRoot, cacheRoot: URL = Store.cacheRoot,
        executable: String = EditorCommand.executablePath()
    ) {
        let directory = URL(fileURLWithPath: container.path).deletingLastPathComponent()
        load("Setting up editor completion...") {
            let settings = await Task.detached {
                EditorBuildSettings.load(directory: directory, stateRoot: stateRoot, cacheRoot: cacheRoot)
            }.value
            let result = try EditorSetup.write(in: directory, executable: executable, version: CLI.version)
            self.showDetail(EditorSetup.summary(result, settings: settings))
            self.status = "Wrote \(EditorSetup.fileName)"
        }
    }
}
