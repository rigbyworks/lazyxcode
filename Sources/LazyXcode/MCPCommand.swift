import Darwin
import Dispatch
import Foundation
import LazyXcodeCore

/// `lazyxcode mcp`: an MCP server over stdio, so agents can build, run, and test the project through typed tools.
/// `MCPServer` speaks the protocol and `MCPTools` runs the commands.
enum MCPCommand {
    static let help = """
        Usage: lazyxcode mcp [--directory <path>]

        Start a Model Context Protocol server over stdin and stdout for the Xcode project in this directory,
        for coding agents. Its tools are build, run, test, last, activities, schemes, and destinations.
        Each returns the JSON document that the matching lazyxcode <command> --json prints.

          --directory <path>   Serve the project in this directory instead of the current one

        Add it to Claude Code from the project's directory:
          claude mcp add lazyxcode -- lazyxcode mcp

        stdout carries only protocol messages. Diagnostics go to stderr.
        The server stops when stdin closes, after stopping any build, run, or test it started.
        """

    struct Options: Equatable {
        var directory: String?
        var help = false
    }

    typealias UsageError = ActivityCommand.UsageError

    static func parse(_ arguments: [String]) throws(UsageError) -> Options {
        var options = Options()
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            index += 1
            if argument == "--help" || argument == "-h" {
                options.help = true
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

    /// Serves on stdin and stdout until stdin closes or a signal arrives, and returns the exit status.
    @MainActor
    static func run(_ arguments: [String], currentDirectory: URL) async -> Int32 {
        let options: Options
        do { options = try parse(arguments) } catch {
            FileHandle.standardError.write(Data("lazyxcode mcp: \(error.message)\n\n\(help)\n".utf8))
            return 2
        }
        if options.help {
            print(help)
            return 0
        }
        let directory =
            options.directory.map { URL(fileURLWithPath: $0, relativeTo: currentDirectory) }?
            .standardizedFileURL ?? currentDirectory
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue
        else {
            FileHandle.standardError.write(Data("lazyxcode mcp: no directory at \(directory.path)\n".utf8))
            return 2
        }
        if (try? Container.discover(in: directory))?.isEmpty != false {
            FileHandle.standardError.write(
                Data(
                    ("lazyxcode mcp: no .xcworkspace or .xcodeproj in \(directory.path). "
                        + "Tools will report this until one exists.\n").utf8))
        }

        // Only protocol messages may reach stdout. Point file descriptor 1 at stderr, so nothing else that prints
        // can corrupt the stream, and write messages through a copy of the original.
        fflush(stdout)
        let protocolOutput = FileHandle(fileDescriptor: dup(STDOUT_FILENO), closeOnDealloc: true)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        // A client that closes our stdout must not kill us before running activities stop.
        signal(SIGPIPE, SIG_IGN)
        let writer = DispatchQueue(label: "lazyxcode.mcp.output")
        let server = MCPServer(
            name: "lazyxcode", version: CLI.version, instructions: MCPTools.instructions,
            tools: MCPTools.all(MCPTools.Context(directory: directory)),
            send: { data in writer.async { try? protocolOutput.write(contentsOf: data) } })

        let (lines, input) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
        readLines(from: STDIN_FILENO, into: input)
        let signals = stopOnSignals { input.finish() }
        for await line in lines { server.receive(line) }
        await server.finish()
        for source in signals { source.cancel() }
        writer.sync {}
        return 0
    }

    /// Reads lines on a thread of their own, since a read from stdin blocks. Finishes the stream at end of input.
    private static func readLines(from descriptor: Int32, into input: AsyncStream<Data>.Continuation) {
        let thread = Thread {
            var buffer = LineBuffer()
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = chunk.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    // A non-blocking stdin inherited from the client. Wait until there's more.
                    var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                    _ = poll(&request, 1, -1)
                    continue
                }
                if count < 0 {
                    let message = String(cString: strerror(errno))
                    FileHandle.standardError.write(Data("lazyxcode mcp: can't read stdin: \(message)\n".utf8))
                }
                guard count > 0 else { break }
                for line in buffer.append(Data(chunk[0..<count])) { input.yield(line) }
            }
            if let rest = buffer.finish() { input.yield(rest) }
            input.finish()
        }
        thread.name = "lazyxcode.mcp.input"
        thread.start()
    }

    /// Shuts down cleanly on the first SIGINT or SIGTERM, like end of input. A third one exits at once, like
    /// `lazyxcode build` does.
    @MainActor
    private static func stopOnSignals(_ stop: @escaping @Sendable () -> Void) -> [any DispatchSourceSignal] {
        var received = 0
        return [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                received += 1
                switch received {
                case 1: stop()
                case 2:
                    // Exiting before builds stop would leave xcodebuild writing into DerivedData that another
                    // build could then lease.
                    FileHandle.standardError.write(
                        Data("lazyxcode mcp: still stopping. Send the signal again to exit now.\n".utf8))
                default: exit(130)
                }
            }
            source.resume()
            return source
        }
    }
}
