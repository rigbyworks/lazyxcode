import Darwin
import Foundation

/// A line in a source file, such as a compiler diagnostic, a test failure, or a stack frame.
public struct CodeLocation: Hashable, Sendable {
    /// An absolute path, or the bare file name Swift Testing prints until ``findFile(_:under:limit:)`` resolves it.
    public var file: String
    public var line: Int
    public var column: Int?

    public init(file: String, line: Int, column: Int? = nil) {
        self.file = file
        self.line = max(1, line)
        self.column = column.map { max(1, $0) }
    }

    /// The `file://` URL of the file, the target of its OSC 8 hyperlink.
    public var url: String { URL(fileURLWithPath: file).absoluteString }

    /// `File.swift:12:5`, for status messages.
    public var label: String {
        ([URL(fileURLWithPath: file).lastPathComponent, String(line)] + (column.map { [String($0)] } ?? []))
            .joined(separator: ":")
    }

    public static func isFile(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue
    }

    /// Finds the first existing file named by an absolute path followed by `:line` or `:line:column`, as compilers,
    /// XCTest, test results, and crash logs print them. Requiring the file to exist lets a path contain spaces and
    /// keeps text that only looks like a path from becoming a link.
    public static func find(in text: String, fileExists: (String) -> Bool = isFile) -> CodeLocation? {
        let slash = UInt8(ascii: "/")
        let colon = UInt8(ascii: ":")
        var text = text
        text.makeContiguousUTF8()
        return text.utf8.withContiguousStorageIfAvailable { bytes -> CodeLocation? in
            guard bytes.contains(slash), bytes.contains(colon) else { return nil }
            func number(at start: Int) -> (value: Int, end: Int)? {
                var end = start
                var value = 0
                while end < bytes.count, end - start < 9, (48...57).contains(bytes[end]) {
                    value = value * 10 + Int(bytes[end] - 48)
                    end += 1
                }
                guard end > start, end == bytes.count || !(48...57).contains(bytes[end]) else { return nil }
                return (value, end)
            }
            // A path starts the line or follows a separator, never the middle of a word or URL.
            let separators = Set(" \t([{<'\"=,".utf8)
            var starts = 0
            for start in bytes.indices where bytes[start] == slash {
                guard start == 0 || separators.contains(bytes[start - 1]) else { continue }
                starts += 1
                if starts > 8 { break }
                var candidates = 0
                for index in (start + 1)..<bytes.count where bytes[index] == colon {
                    guard let line = number(at: index + 1), line.value > 0 else { continue }
                    candidates += 1
                    if candidates > 8 { break }
                    let path = String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<index]), as: UTF8.self)
                    guard fileExists(path) else { continue }
                    var column: Int?
                    if line.end < bytes.count, bytes[line.end] == colon, let value = number(at: line.end + 1) {
                        column = value.value > 0 ? value.value : nil
                    }
                    return CodeLocation(file: path, line: line.value, column: column)
                }
            }
            return nil
        } ?? nil
    }

    /// Finds a source file that Swift Testing names only by file name, such as `AppTests.swift` or
    /// `AppTests/AppTests.swift`, in the project directory. Build products, dependencies, and hidden directories
    /// are skipped. Returns nil when no file or more than one file matches, or when the project has more than
    /// `limit` entries, so the search can't rule out another match. A location never opens the wrong file.
    public static func findFile(_ name: String, under root: URL, limit: Int = 50_000) -> String? {
        let fileName = URL(fileURLWithPath: name).lastPathComponent
        guard !fileName.isEmpty, root.path != "/",
            let entries = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return nil }
        let skipped: Set = ["build", "Build", "DerivedData", "Pods", "Carthage", "node_modules"]
        var matches: [String] = []
        var exact: [String] = []
        var count = 0
        for case let url as URL in entries {
            count += 1
            if count > limit { return nil }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                if skipped.contains(url.lastPathComponent) || url.pathExtension == "xcodeproj" {
                    entries.skipDescendants()
                }
                continue
            }
            guard url.lastPathComponent == fileName else { continue }
            matches.append(url.path)
            // `Module/File.swift` prefers the file in a directory of that name.
            if name != fileName && url.path.hasSuffix("/" + name) { exact.append(url.path) }
        }
        if exact.count == 1 { return exact[0] }
        return matches.count == 1 ? matches[0] : nil
    }
}

extension Diagnostic {
    /// Where the diagnostic points, at line 1 when it names a file without a line.
    public var location: CodeLocation? {
        guard let file, !file.isEmpty else { return nil }
        return CodeLocation(file: file, line: line ?? 1, column: column)
    }
}

/// The command that opens a source location in the person's editor: `$VISUAL`, then `$EDITOR`, then Xcode through
/// `xed`.
public struct EditorCommand: Equatable, Sendable {
    /// The editor as configured, in shell syntax, such as `code -w` or `nvim`. It runs through `/bin/sh` the way Git
    /// runs it, so arguments and quoting in the variable keep working.
    public var editor: String
    /// The program name, such as `nvim`, which picks the line syntax and names the editor in status messages.
    public var name: String
    /// Arguments that open the location, after any the editor variable already has.
    public var arguments: [String]
    /// Whether the editor runs in the terminal. lazyxcode hands the terminal to it and waits. A GUI editor opens its
    /// own window, and lazyxcode stays interactive.
    public var terminal: Bool

    /// How each editor takes a line and column. Editors not listed take `+line`, which most terminal editors accept.
    enum Syntax {
        /// `+line file`: vi, vim, nvim.
        case plusLine
        /// `+line,column file`: nano.
        case nano
        /// `+line:column file`: emacs, emacsclient.
        case emacs
        /// `file:line:column`: hx, zed, subl.
        case position
        /// `-g file:line:column`: VS Code and its forks.
        case goto
        /// `-l line file`: Xcode's xed.
        case xed
        /// `-l line:column file`: TextMate's mate.
        case mate
        /// `file`: editors that can't take a line, such as `open -t`.
        case fileOnly
    }
    static let syntaxes: [String: Syntax] = [
        "vi": .plusLine, "vim": .plusLine, "nvim": .plusLine, "nano": .nano, "emacs": .emacs, "emacsclient": .emacs,
        "hx": .position, "helix": .position, "zed": .position, "zeditor": .position, "subl": .position,
        "code": .goto, "code-insiders": .goto, "codium": .goto, "cursor": .goto, "windsurf": .goto, "xed": .xed,
        "mate": .mate, "open": .fileOnly,
    ]
    /// Editors that open a window of their own. Any other editor is treated as a terminal editor, which is the safe
    /// default: lazyxcode waits for it instead of drawing over it.
    static let windowed: Set = [
        "code", "code-insiders", "codium", "cursor", "windsurf", "zed", "zeditor", "subl", "xed", "gvim", "mvim",
        "bbedit", "mate", "open",
    ]

    public init(
        file: String, line: Int, column: Int? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let configured = [environment["VISUAL"], environment["EDITOR"]].lazy.compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        editor = configured ?? "/usr/bin/xed"
        name = configured.map(Self.programName) ?? "xed"
        terminal = !Self.windowed.contains(name)
        let line = max(1, line)
        let column = column.map { max(1, $0) }
        let position = "\(file):\(line)" + (column.map { ":\($0)" } ?? "")
        switch Self.syntaxes[name] ?? .plusLine {
        case .plusLine: arguments = ["+\(line)", file]
        case .nano: arguments = ["+\(line)" + (column.map { ",\($0)" } ?? ""), file]
        case .emacs: arguments = ["+\(line)" + (column.map { ":\($0)" } ?? ""), file]
        case .position: arguments = [position]
        case .goto:
            let words = Self.words(editor)
            arguments = (words.contains("-g") || words.contains("--goto") ? [] : ["-g"]) + [position]
        case .xed: arguments = ["-l", String(line), file]
        case .mate: arguments = ["-l", "\(line)" + (column.map { ":\($0)" } ?? ""), file]
        case .fileOnly: arguments = [file]
        }
    }

    /// The process to start: `/bin/sh -c '<editor> "$@"' <name> <arguments>`.
    public var argv: [String] { ["/bin/sh", "-c", editor + " \"$@\"", name] + arguments }

    /// The program an editor variable runs, without its directory, arguments, `env`, or variable assignments.
    static func programName(_ editor: String) -> String {
        var words = words(editor)[...]
        while let first = words.first, first == "env" || first.hasSuffix("/env") || first.contains("=") {
            words = words.dropFirst()
        }
        return words.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? editor
    }

    /// Splits shell words, honoring quotes and backslashes. Enough to find the program and its flags.
    static func words(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        var inWord = false
        for character in text {
            if escaped {
                current.append(character)
                escaped = false
            } else if character == "\\" && quote != "'" {
                escaped = true
                inWord = true
            } else if let open = quote {
                if character == open { quote = nil } else { current.append(character) }
            } else if character == "'" || character == "\"" {
                quote = character
                inWord = true
            } else if character.isWhitespace {
                if inWord { words.append(current) }
                current = ""
                inWord = false
            } else {
                current.append(character)
                inWord = true
            }
        }
        if inWord { words.append(current) }
        return words
    }
}

public enum EditorLauncher {
    /// Starts the editor and returns its process ID. A terminal editor shares lazyxcode's terminal and process group,
    /// so it can read the keyboard. A GUI editor reads and writes `/dev/null` in a process group of its own, so its
    /// output never lands on lazyxcode's screen. Neither inherits lazyxcode's other file descriptors.
    public static func spawn(
        _ command: EditorCommand, environment: [String: String] = CommandRunner.childEnvironment()
    ) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var flags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        if !command.terminal {
            flags |= POSIX_SPAWN_SETPGROUP
            posix_spawnattr_setpgroup(&attributes, 0)
        }
        posix_spawnattr_setflags(&attributes, Int16(flags))
        var defaults = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for descriptor in Int32(0)...2 {
            if command.terminal {
                posix_spawn_file_actions_addinherit_np(&actions, descriptor)
            } else {
                posix_spawn_file_actions_addopen(
                    &actions, descriptor, "/dev/null", descriptor == 0 ? O_RDONLY : O_WRONLY, 0)
            }
        }

        let arguments = command.argv.map { strdup($0) } + [nil]
        let variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for pointer in arguments + variables { free(pointer) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, "/bin/sh", &actions, &attributes, arguments, variables)
        guard result == 0 else {
            throw AppError("Could not start \(command.name): \(String(cString: strerror(result)))")
        }
        return pid
    }

    /// Waits for the process to exit without holding a thread, since a GUI editor such as `code -w` can stay open
    /// for hours. Returns its exit status, or 128 plus the signal that ended it.
    public static func wait(_ pid: pid_t) async -> Int32 {
        final class Watch: @unchecked Sendable {
            // Touched only on `queue`.
            var source: (any DispatchSourceProcess)?
            var continuation: CheckedContinuation<Int32, Never>?
        }
        let queue = DispatchQueue(label: "lazyxcode.editor-exit")
        let watch = Watch()
        return await withCheckedContinuation { continuation in
            queue.async {
                watch.continuation = continuation
                // Reaps the process once it has exited. The source covers an exit after this point, and the first
                // call covers one before the source was watching.
                func reap() {
                    guard let continuation = watch.continuation else { return }
                    var status: Int32 = 0
                    var result = waitpid(pid, &status, WNOHANG)
                    while result < 0 && errno == EINTR { result = waitpid(pid, &status, WNOHANG) }
                    guard result != 0 else { return }
                    watch.continuation = nil
                    watch.source?.cancel()
                    watch.source = nil
                    let signal = status & 0x7F
                    continuation.resume(returning: result < 0 ? -1 : signal == 0 ? (status >> 8) & 0xFF : 128 + signal)
                }
                let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
                source.setEventHandler(handler: reap)
                watch.source = source
                source.activate()
                reap()
            }
        }
    }
}
