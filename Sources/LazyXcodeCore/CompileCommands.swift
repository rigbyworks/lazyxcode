import Foundation

/// A compiler invocation that a build ran, read back from the build's log so an editor can use the same arguments.
public struct CompileCommand: Codable, Hashable, Sendable {
    public enum Language: String, Codable, Sendable { case swift, clang }
    public var language: Language
    /// The Xcode target and project that the build compiled it for.
    public var target: String
    public var project: String
    public var architecture: String
    /// The compiler, such as `…/XcodeDefault.xctoolchain/usr/bin/swiftc`.
    public var compiler: String
    public var directory: String
    /// The compiler's arguments as the build passed them, with Swift's source file list expanded.
    public var arguments: [String]
    /// Every source file of a Swift module, or the one file a clang command compiles.
    public var files: [String]

    public init(
        language: Language, target: String, project: String, architecture: String, compiler: String,
        directory: String, arguments: [String], files: [String]
    ) {
        self.language = language
        self.target = target
        self.project = project
        self.architecture = architecture
        self.compiler = compiler
        self.directory = directory
        self.arguments = arguments
        self.files = files
    }

    /// The arguments SourceKit needs to type-check `files`, without the ones that only write build products. Xcode
    /// removes the same arguments when it gives SourceKit a file's arguments.
    public var editorArguments: [String] {
        guard language == .swift else { return arguments }
        var result: [String] = []
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            index += 1
            // `-Xfrontend -flag` passes one argument on. Its value, if any, follows with the prefix again.
            if Self.passThrough.contains(argument), index < arguments.endIndex {
                let passed = arguments[index]
                index += 1
                if Self.buildOnlyOptions.contains(passed) {
                    if index < arguments.endIndex, arguments[index] == argument { index += 1 }
                    index += 1
                } else if !Self.buildOnlyFlags.contains(passed) {
                    result += [argument, passed]
                }
                continue
            }
            if Self.buildOnlyFlags.contains(argument) { continue }
            if Self.buildOnlyOptions.contains(argument) {
                index += 1
                continue
            }
            result.append(argument)
        }
        return result
    }

    static let passThrough: Set<String> = ["-Xfrontend", "-Xcc", "-Xllvm", "-Xclang-linker", "-Xlinker"]

    static let buildOnlyFlags: Set<String> = [
        "-c", "-disable-cmo", "-emit-dependencies", "-emit-module", "-emit-objc-header", "-enable-batch-mode",
        "-experimental-emit-module-separately", "-explicit-module-build", "-incremental", "-no-color-diagnostics",
        "-parseable-output", "-save-temps", "-serialize-diagnostics", "-use-frontend-parseable-output",
        "-validate-clang-modules-once", "-whole-module-optimization", "-emit-module-interface",
    ]
    static let buildOnlyOptions: Set<String> = [
        "-clang-build-session-file", "-const-gather-protocols-list", "-dependency-scan-serialize-diagnostics-path",
        "-emit-module-interface-path", "-emit-module-path", "-emit-module-source-info-path", "-emit-objc-header-path",
        "-emit-package-module-interface-path", "-emit-private-module-interface-path", "-o", "-output-file-map",
    ]
}

/// Reads the compiler invocations from the output of `xcodebuild build` or `test`, as lazyxcode saves it.
///
/// Xcode prints each task as a header line, then indented `cd` and command lines. A Swift module's task is
/// `SwiftDriver <module> normal <arch> …`, and its command names the module's sources in a `.SwiftFileList`, which
/// this reads from DerivedData. A C or Objective-C file's task is `CompileC <object> <source> normal <arch> …`.
/// An incremental build prints only the tasks it ran, so one log may hold some of a scheme's targets.
public enum BuildLogCommands {
    /// The `<project>/<target>` IDs in the build's target dependency graph, which every log prints, even one that
    /// compiled nothing. `nil` when the log has no graph.
    public static func targets(_ text: String) -> [String]? {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)[...]
        while let line = lines.popFirst(), !line.contains("Target dependency graph (") {}
        guard !lines.isEmpty else { return nil }
        var targets: [String] = []
        // `    Target 'App' in project 'Demo'`, then its dependencies, indented further.
        while let line = lines.popFirst(), line.hasPrefix("    ") {
            guard line.hasPrefix("    Target '"), let separator = line.range(of: "' in project '") else { continue }
            let name = line[line.index(line.startIndex, offsetBy: "    Target '".count)..<separator.lowerBound]
            let rest = line[separator.upperBound...]
            guard let end = rest.firstIndex(of: "'") else { continue }
            targets.append(rest[..<end] + "/" + name)
        }
        return targets
    }

    public static func parse(_ text: String, readFile: (String) -> String? = Self.readFile) -> [CompileCommand] {
        var commands: [CompileCommand] = []
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)[...]
        while let line = lines.popFirst() {
            guard line.hasPrefix("SwiftDriver ") || line.hasPrefix("CompileC ") else { continue }
            var block: [Substring] = []
            // Task lines are indented. lazyxcode's own step markers can land between them.
            while let next = lines.first, next.hasPrefix("    ") || next.hasPrefix("[lazyxcode:") {
                lines.removeFirst()
                if next.hasPrefix("    ") { block.append(next.dropFirst(4)) }
            }
            if let command = command(header: line, block: block, readFile: readFile) { commands.append(command) }
        }
        return commands
    }

    private static func command(header: Substring, block: [Substring], readFile: (String) -> String?)
        -> CompileCommand?
    {
        guard let range = header.range(of: " (in target '", options: .backwards), header.hasSuffix("')"),
            let separator = header[range.upperBound...].range(of: "' from project '")
        else { return nil }
        let target = String(header[range.upperBound..<separator.lowerBound])
        let project = String(header[separator.upperBound..<header.index(header.endIndex, offsetBy: -2)])
        let fields = split(header[..<range.lowerBound])
        let directory = block.first { $0.hasPrefix("cd ") }.flatMap { split($0.dropFirst(3)).first } ?? ""
        if fields.first == "SwiftDriver" {
            // SwiftDriver <module> <variant> <arch> com.apple.xcode.tools.swift.compiler
            guard fields.count >= 4, fields[2] == "normal",
                let line = block.first(where: { $0.hasPrefix("builtin-SwiftDriver -- ") })
            else { return nil }
            let words = split(line.dropFirst("builtin-SwiftDriver -- ".count))
            guard let compiler = words.first else { return nil }
            var arguments: [String] = []
            var files: [String] = []
            for word in words.dropFirst() {
                if word.hasPrefix("@"), word.hasSuffix(".SwiftFileList") {
                    // A file list that's gone, such as after DerivedData is cleared, leaves the module without sources.
                    guard let list = readFile(String(word.dropFirst())) else { return nil }
                    let sources = list.split(whereSeparator: \.isNewline).compactMap { split($0).first }
                    files += sources
                    arguments += sources
                } else {
                    // Other response files hold flags.
                    let expanded = word.hasPrefix("@") ? readFile(String(word.dropFirst())).map { split($0[...]) } : nil
                    for argument in expanded ?? [word] {
                        if argument.hasSuffix(".swift"), !argument.hasPrefix("-") { files.append(argument) }
                        arguments.append(argument)
                    }
                }
            }
            guard !files.isEmpty else { return nil }
            return CompileCommand(
                language: .swift, target: target, project: project, architecture: fields[3], compiler: compiler,
                directory: directory, arguments: arguments, files: files)
        }
        // CompileC <object> <source> <variant> <arch> <dialect> <compiler spec>
        guard fields.count >= 5, fields[3] == "normal",
            let line = block.last(where: {
                !$0.hasPrefix("cd ") && !$0.hasPrefix("export ") && !$0.hasPrefix("builtin-")
            })
        else { return nil }
        let words = split(line)
        guard let compiler = words.first else { return nil }
        // Xcode passes the flags that a target's files share in a response file, which it keeps in DerivedData.
        let arguments = words.dropFirst().flatMap { word -> [String] in
            guard word.hasPrefix("@"), let text = readFile(String(word.dropFirst())) else { return [word] }
            return split(text[...])
        }
        return CompileCommand(
            language: .clang, target: target, project: project, architecture: fields[4], compiler: compiler,
            directory: directory, arguments: arguments, files: [fields[2]])
    }

    public static func readFile(_ path: String) -> String? {
        (try? Data(contentsOf: URL(fileURLWithPath: path))).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Splits a command line or response file the way a POSIX shell would, for the quoting that Xcode uses:
    /// backslash escapes, and single and double quotes.
    public static func split(_ line: Substring) -> [String] {
        var words: [String] = []
        var word = ""
        var inWord = false
        var quote: Character?
        var escaped = false
        for character in line {
            if escaped {
                word.append(character)
                escaped = false
            } else if let open = quote {
                if character == open {
                    quote = nil
                } else if character == "\\" && open == "\"" {
                    escaped = true
                } else {
                    word.append(character)
                }
            } else if character == "\\" {
                escaped = true
                inWord = true
            } else if character == "'" || character == "\"" {
                quote = character
                inWord = true
            } else if character == " " || character == "\t" || character.isNewline {
                if inWord { words.append(word) }
                word = ""
                inWord = false
            } else {
                word.append(character)
                inWord = true
            }
        }
        if inWord { words.append(word) }
        return words
    }
}

/// The compile commands of a scheme's targets, merged from several builds' logs.
public struct CompileDatabase: Equatable, Sendable {
    public struct Target: Equatable, Sendable {
        public var project: String
        public var name: String
        /// The Swift module's command, when the target has Swift sources.
        public var swift: CompileCommand?
        /// Commands for C and Objective-C files, by path.
        public var clang: [String: CompileCommand]
        /// `<project>/<target>`, unique in a workspace.
        public var id: String { project + "/" + name }
        public var files: [String] { (swift?.files ?? []) + clang.keys.sorted() }
        public var compiler: String? { swift?.compiler ?? clang.values.first?.compiler }
    }

    public var targets: [Target]
    /// The targets that compile each file, and the file's path as the build named it, by path without symlinks.
    private var targetsByFile: [String: [(target: Int, path: String)]] = [:]

    public init(targets: [Target] = []) {
        self.targets = targets
        for (index, target) in targets.enumerated() {
            for file in target.files { targetsByFile[Self.canonical(file), default: []].append((index, file)) }
        }
    }

    public static func == (lhs: CompileDatabase, rhs: CompileDatabase) -> Bool { lhs.targets == rhs.targets }

    /// Merges logs given newest first. A newer log's command for a module or file replaces an older one. Within a
    /// log, the command for `architecture` is preferred when the build compiled for several.
    public static func merge(_ logs: [[CompileCommand]], architecture: String = hostArchitecture) -> CompileDatabase {
        var targets: [String: Target] = [:]
        for commands in logs {
            // One Swift command per target, and one clang command per file.
            var chosen: [String: CompileCommand] = [:]
            for command in commands {
                var key = command.project + "/" + command.target
                if command.language == .clang { key += "\0" + (command.files.first ?? "") }
                if let existing = chosen[key], existing.architecture == architecture { continue }
                chosen[key] = command
            }
            for command in chosen.values {
                let id = command.project + "/" + command.target
                var target =
                    targets[id] ?? Target(project: command.project, name: command.target, swift: nil, clang: [:])
                switch command.language {
                case .swift:
                    if target.swift == nil { target.swift = command }
                case .clang:
                    if let file = command.files.first, target.clang[file] == nil { target.clang[file] = command }
                }
                targets[id] = target
            }
        }
        return CompileDatabase(targets: targets.keys.sorted().compactMap { targets[$0] })
    }

    /// The database with only the targets whose IDs are in `ids`.
    public func keeping(_ ids: Set<String>) -> CompileDatabase {
        CompileDatabase(targets: targets.filter { ids.contains($0.id) })
    }

    public func target(id: String) -> Target? { targets.first { $0.id == id } }

    /// Every command, Swift modules first in each target, in target order.
    public var commands: [CompileCommand] {
        targets.flatMap { target in
            (target.swift.map { [$0] } ?? []) + target.clang.keys.sorted().compactMap { target.clang[$0] }
        }
    }

    /// The command that compiles `path` in the target, or in the first target that has it.
    public func command(for path: String, target id: String? = nil) -> CompileCommand? {
        let candidates = targetsByFile[Self.canonical(path)] ?? []
        guard let match = candidates.first(where: { targets[$0.target].id == id }) ?? candidates.first else {
            return nil
        }
        let target = targets[match.target]
        return target.clang[match.path] ?? target.swift
    }

    /// The database with paths under `root` spelled the way `root` is. Xcode may log a project in `/tmp` that an
    /// editor opened as `/private/tmp`, and SourceKit-LSP matches the files it opens to targets by path.
    public func rebased(onto root: String) -> CompileDatabase {
        let root = root.hasSuffix("/") && root.count > 1 ? String(root.dropLast()) : root
        let canonicalRoot = Self.canonical(root)
        var memo: [String: String] = [:]
        func rebase(_ path: String) -> String {
            if path == root || path.hasPrefix(root + "/") { return path }
            if let known = memo[path] { return known }
            let canonical = Self.canonical(path)
            let result =
                canonical == canonicalRoot || canonical.hasPrefix(canonicalRoot + "/")
                ? root + canonical.dropFirst(canonicalRoot.count) : path
            memo[path] = result
            return result
        }
        func rebase(_ command: CompileCommand) -> CompileCommand {
            var command = command
            let files = Set(command.files)
            command.arguments = command.arguments.map { files.contains($0) ? rebase($0) : $0 }
            command.files = command.files.map(rebase)
            command.directory = rebase(command.directory)
            return command
        }
        return CompileDatabase(
            targets: targets.map { target in
                var target = target
                target.swift = target.swift.map(rebase)
                target.clang = Dictionary(
                    target.clang.values.map(rebase).map { ($0.files[0], $0) }, uniquingKeysWith: { first, _ in first })
                return target
            })
    }

    /// Paths compared without symlinks, since an editor and Xcode may name `/tmp` and `/private/tmp` differently.
    static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static var hostArchitecture: String {
        #if arch(x86_64)
            "x86_64"
        #else
            "arm64"
        #endif
    }
}
