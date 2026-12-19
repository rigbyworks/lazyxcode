import Foundation
import Testing

@testable import LazyXcodeCore

/// Lines as Xcode 27 prints them, with lazyxcode's step markers where its build output puts them.
private let log = #"""
    Build description path: /dd/Build/Intermediates.noindex/XCBuildData/abc.xcbuilddata
    SwiftDriver Kit normal x86_64 com.apple.xcode.tools.swift.compiler (in target 'Kit' from project 'Demo')
        cd /p
        builtin-SwiftDriver -- /X/XcodeDefault.xctoolchain/usr/bin/swiftc -module-name Kit -Onone @/dd/x86_64/Kit.SwiftFileList -target x86_64-apple-ios16.0-simulator -working-directory /p

    SwiftDriver Kit normal arm64 com.apple.xcode.tools.swift.compiler (in target 'Kit' from project 'Demo')
    [lazyxcode:step] done 0 5 Link
    [lazyxcode:step] start 1797667332324 4 Compile sources
        cd /p
        builtin-SwiftDriver -- /X/XcodeDefault.xctoolchain/usr/bin/swiftc -module-name Kit -Onone @/dd/arm64/Kit.SwiftFileList -target arm64-apple-ios16.0-simulator -incremental -output-file-map /dd/arm64/Kit-OutputFileMap.json -save-temps -explicit-module-build -emit-module -emit-module-path /dd/arm64/Kit.swiftmodule -Xcc -fmodules-prune-interval\=86400 -I /dd/Build/Products/Debug-iphonesimulator -working-directory /p -experimental-emit-module-separately -disable-cmo

    SwiftDriver\ Compilation Kit normal arm64 com.apple.xcode.tools.swift.compiler (in target 'Kit' from project 'Demo')
        cd /p
        builtin-Swift-Compilation -- /X/XcodeDefault.xctoolchain/usr/bin/swiftc -module-name Kit

    SwiftCompile normal arm64 /p/Kit/Counter.swift (in target 'Kit' from project 'Demo')
        cd /p

    CompileC /dd/arm64/Legacy\ File.o /p/Legacy/Legacy\ File.m normal arm64 objective-c com.apple.compilers.llvm.clang.1_0.compiler (in target 'Kit' from project 'Demo')
        cd /p
        export LANG\=en_US.US-ASCII
        
        Using response file: /dd/arm64/abc-common-args.resp
        
        /X/XcodeDefault.xctoolchain/usr/bin/clang -x objective-c -target arm64-apple-ios16.0-simulator @/dd/arm64/abc-common-args.resp -c /p/Legacy/Legacy\ File.m -o /dd/arm64/Legacy\ File.o

    ** BUILD SUCCEEDED **
    """#

private let fileLists = [
    "/dd/arm64/Kit.SwiftFileList": "/p/Kit/Counter.swift\n/p/Kit/Two\\ Words.swift\n",
    "/dd/x86_64/Kit.SwiftFileList": "/p/Kit/Counter.swift\n",
    "/dd/arm64/abc-common-args.resp": "-fmodules -I/p/include\n-iquote '/p/with space'",
]

@Test func buildLogCommandsReadSwiftModulesAndClangFiles() throws {
    let commands = BuildLogCommands.parse(log) { fileLists[$0] }
    #expect(commands.count == 3)
    let swift = try #require(commands.first { $0.language == .swift && $0.architecture == "arm64" })
    #expect(swift.target == "Kit")
    #expect(swift.project == "Demo")
    #expect(swift.directory == "/p")
    #expect(swift.compiler == "/X/XcodeDefault.xctoolchain/usr/bin/swiftc")
    #expect(swift.files == ["/p/Kit/Counter.swift", "/p/Kit/Two Words.swift"])
    // The file list is replaced by its files, and escaped characters are unescaped.
    #expect(
        swift.arguments.starts(with: [
            "-module-name", "Kit", "-Onone", "/p/Kit/Counter.swift", "/p/Kit/Two Words.swift",
        ]))
    #expect(swift.arguments.contains("-fmodules-prune-interval=86400"))

    let clang = try #require(commands.first { $0.language == .clang })
    #expect(clang.files == ["/p/Legacy/Legacy File.m"])
    #expect(clang.compiler == "/X/XcodeDefault.xctoolchain/usr/bin/clang")
    #expect(
        clang.arguments == [
            "-x", "objective-c", "-target", "arm64-apple-ios16.0-simulator", "-fmodules", "-I/p/include", "-iquote",
            "/p/with space", "-c", "/p/Legacy/Legacy File.m", "-o", "/dd/arm64/Legacy File.o",
        ])
}

@Test func buildLogCommandsSkipModulesWhoseFileListIsGone() {
    // After DerivedData is cleared, the old log's file lists no longer say which files a module has.
    #expect(BuildLogCommands.parse(log) { _ in nil }.map(\.language) == [.clang])
}

@Test func editorArgumentsDropWhatOnlyABuildNeeds() throws {
    let swift = try #require(BuildLogCommands.parse(log) { fileLists[$0] }.first { $0.architecture == "arm64" })
    #expect(
        swift.editorArguments == [
            "-module-name", "Kit", "-Onone", "/p/Kit/Counter.swift", "/p/Kit/Two Words.swift", "-target",
            "arm64-apple-ios16.0-simulator", "-Xcc", "-fmodules-prune-interval=86400", "-I",
            "/dd/Build/Products/Debug-iphonesimulator", "-working-directory", "/p",
        ])
}

@Test func editorArgumentsDropPassedOnBuildOnlyFlagsWithTheirPrefix() {
    let swift = command("App", ["/p/A.swift"])
    var passed = swift
    passed.arguments = [
        "-Xfrontend", "-validate-clang-modules-once", "-module-name", "App", "-Xfrontend",
        "-const-gather-protocols-list", "-Xfrontend", "/dd/list.json", "-Xfrontend", "-serialize-debugging-options",
        "-Xcc", "-DDEBUG=1", "/p/A.swift",
    ]
    #expect(
        passed.editorArguments == [
            "-module-name", "App", "-Xfrontend", "-serialize-debugging-options", "-Xcc", "-DDEBUG=1", "/p/A.swift",
        ])
}

@Test func swiftResponseFilesAreExpanded() throws {
    let text = """
        SwiftDriver App normal arm64 com.apple.xcode.tools.swift.compiler (in target 'App' from project 'Demo')
            cd /p
            builtin-SwiftDriver -- /X/swiftc -module-name App @/dd/App.SwiftFileList @/dd/App-args.resp -c

        """
    let files = [
        "/dd/App.SwiftFileList": "/p/A.swift\n", "/dd/App-args.resp": "-I /dd/Products\n-D DEBUG\n/p/Extra.swift\n",
    ]
    let swift = try #require(BuildLogCommands.parse(text) { files[$0] }.first)
    #expect(
        swift.arguments == [
            "-module-name", "App", "/p/A.swift", "-I", "/dd/Products", "-D", "DEBUG", "/p/Extra.swift", "-c",
        ])
    #expect(swift.files == ["/p/A.swift", "/p/Extra.swift"])
}

@Test func shellSplittingHandlesXcodeQuoting() {
    #expect(BuildLogCommands.split(#"a\ b 'c d' "e \"f\"" g\=h"#) == ["a b", "c d", #"e "f""#, "g=h"])
    #expect(BuildLogCommands.split("  one   two  ") == ["one", "two"])
    #expect(BuildLogCommands.split(#"empty '' end"#) == ["empty", "", "end"])
}

private func command(
    _ target: String, _ files: [String], architecture: String = "arm64", marker: String = "",
    language: CompileCommand.Language = .swift
) -> CompileCommand {
    CompileCommand(
        language: language, target: target, project: "Demo", architecture: architecture, compiler: "swiftc",
        directory: "/p", arguments: ["-module-name", target, marker] + files, files: files)
}

@Test func mergingPrefersNewerLogsAndTheHostArchitecture() throws {
    let newest = [
        command("App", ["/p/App/A.swift", "/p/App/New.swift"], marker: "new"),
        command("Kit", ["/p/Kit/K.swift"], architecture: "x86_64", marker: "intel"),
        command("Kit", ["/p/Kit/K.swift"], architecture: "arm64", marker: "arm"),
    ]
    // An incremental build skipped Library, so its command comes from an older log.
    let older = [
        command("App", ["/p/App/A.swift"], marker: "old"),
        command("Library", ["/p/Library/L.swift"], marker: "old"),
        command("Legacy", ["/p/Legacy/One.m"], marker: "old", language: .clang),
    ]
    let database = CompileDatabase.merge([newest, older], architecture: "arm64")
    #expect(database.targets.map(\.id) == ["Demo/App", "Demo/Kit", "Demo/Legacy", "Demo/Library"])
    #expect(database.target(id: "Demo/App")?.swift?.arguments.contains("new") == true)
    #expect(database.target(id: "Demo/App")?.files == ["/p/App/A.swift", "/p/App/New.swift"])
    #expect(database.target(id: "Demo/Kit")?.swift?.architecture == "arm64")
    #expect(database.command(for: "/p/Library/L.swift")?.target == "Library")
    #expect(database.command(for: "/p/Legacy/One.m")?.language == .clang)
    #expect(database.command(for: "/p/Missing.swift") == nil)
    // The x86_64 command serves a Mac without an arm64 build of the target.
    #expect(
        CompileDatabase.merge([newest], architecture: "x86_64").target(id: "Demo/Kit")?.swift?.arguments[2] == "intel")
}

@Test func buildLogTargetsComeFromTheDependencyGraph() {
    let text = """
        ComputeTargetDependencyGraph
        note: Building targets in dependency order
        note: Target dependency graph (3 targets)
            Target 'App' in project 'Demo'
                ➜ Explicit dependency on target 'Kit' in project 'Demo'
            Target 'Greeting' in project 'Greeting' (no dependencies)
            Target 'Kit' in project 'Demo' (no dependencies)

        SwiftDriver App normal arm64 com.apple.xcode.tools.swift.compiler (in target 'App' from project 'Demo')
        """
    #expect(BuildLogCommands.targets(text) == ["Demo/App", "Greeting/Greeting", "Demo/Kit"])
    #expect(BuildLogCommands.targets("no graph") == nil)
}

@Test func commandsFollowTheEditorsSpellingOfTheProjectPath() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let real = root.appendingPathComponent("real")
    let link = root.appendingPathComponent("link")
    try FileManager.default.createDirectory(at: real.appendingPathComponent("App"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    let file = real.appendingPathComponent("App/A.swift").path
    FileManager.default.createFile(atPath: file, contents: Data())
    var logged = command("App", [file])
    logged.directory = real.path

    // Xcode logged the real path. The editor opened the project through the link.
    let database = CompileDatabase.merge([[logged]]).rebased(onto: link.path)
    let rebased = try #require(database.targets.first?.swift)
    #expect(rebased.files == [link.path + "/App/A.swift"])
    #expect(rebased.arguments.last == link.path + "/App/A.swift")
    #expect(rebased.directory == link.path)
    #expect(database.command(for: file)?.target == "App")
    #expect(database.command(for: link.path + "/App/A.swift")?.target == "App")
}

/// A project with lazyxcode's state for it: preferences, history, logs, and DerivedData.
private struct EditorFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var project: URL { root.appendingPathComponent("App") }
    var state: URL { root.appendingPathComponent("state") }
    var cache: URL { root.appendingPathComponent("cache") }
    /// As discovery finds it, which may spell the temporary directory through /private.
    var container: Container { (try? Container.discover(in: project).first)! }
    var store: ProjectStore { ProjectStore(container: container, stateRoot: state, cacheRoot: cache) }

    init() throws {
        try FileManager.default.createDirectory(
            at: project.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true)
    }

    func select(scheme: String, destination: String?) throws {
        var preferences = (try? Preferences.load(root: state)) ?? Preferences()
        preferences.schemes[container.path] = scheme
        preferences.simulators[container.path + "\0" + scheme] = destination
        try preferences.save(root: state)
    }

    /// Saves a finished build whose log compiles `files` into a module named after `target`.
    func build(
        scheme: String = "App", destination: Destination, target: String = "App", files: [String],
        at date: Date, phase: Phase = .succeeded, operation: LazyXcodeCore.Operation = .build, graph: [String]? = nil
    ) throws -> BuildRecord {
        let derivedData = store.derivedData(slot: 0)
        for file in files where !FileManager.default.fileExists(atPath: file) {
            FileManager.default.createFile(atPath: file, contents: nil)
        }
        let list = derivedData.appendingPathComponent("\(target)-\(UUID().uuidString).SwiftFileList")
        try FileManager.default.createDirectory(at: derivedData, withIntermediateDirectories: true)
        try files.map { $0 + "\n" }.joined().write(to: list, atomically: true, encoding: .utf8)
        var record = BuildRecord(
            container: container, scheme: scheme, destination: destination, operation: operation,
            derivedData: derivedData.path, logPath: store.logURL(id: UUID().uuidString).path)
        record.startedAt = date
        record.phase = phase
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: record.logPath).deletingLastPathComponent(), withIntermediateDirectories: true)
        let graphLines = graph.map { targets in
            "note: Target dependency graph (\(targets.count) targets)\n"
                + targets.map { "    Target '\($0)' in project 'App' (no dependencies)\n" }.joined() + "\n"
        }
        try
            ((graphLines ?? "") + """
                SwiftDriver \(target) normal arm64 com.apple.xcode.tools.swift.compiler (in target '\(target)' from project 'App')
                    cd \(project.path)
                    builtin-SwiftDriver -- /X/XcodeDefault.xctoolchain/usr/bin/swiftc -module-name \(target) @\(list.path) -target \(destination.platform == "macOS" ? "arm64-apple-macos15.0" : "arm64-apple-ios18.0-simulator")

                """).write(toFile: record.logPath, atomically: true, encoding: .utf8)
        try store.save([record] + store.records(), owned: [record.id])
        return record
    }

    func load(_ cache: CompileCommandCache = CompileCommandCache()) -> EditorBuildSettings {
        EditorBuildSettings.load(directory: project, stateRoot: state, cacheRoot: self.cache, cache: cache)
    }
}

private let iPhone = Destination(id: "SIM-1", name: "iPhone 16", os: "18.4", platform: "iOS Simulator")
private let otherPhone = Destination(id: "SIM-2", name: "iPhone 17", os: "26.0", platform: "iOS Simulator")
private let mac = Destination(id: "MAC", name: "My Mac", platform: "macOS")

@Test func editorSettingsExplainWhatIsMissing() throws {
    let fixture = try EditorFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }

    let empty = EditorBuildSettings.load(
        directory: fixture.root, stateRoot: fixture.state, cacheRoot: fixture.cache)
    #expect(empty.problem?.contains("no .xcworkspace or .xcodeproj") == true)

    let unselected = fixture.load()
    #expect(unselected.problem == "No scheme is selected for App.xcodeproj. Choose one in lazyxcode and build it.")

    try fixture.select(scheme: "App", destination: "SIM-1")
    let unbuilt = fixture.load()
    #expect(unbuilt.scheme == "App")
    #expect(unbuilt.database.targets.isEmpty)
    #expect(unbuilt.problem?.hasPrefix("Build App on SIM-1 in lazyxcode, or run lazyxcode build") == true)
    // The index store is the first DerivedData slot's until a build says otherwise.
    #expect(unbuilt.indexStorePath == fixture.store.derivedData(slot: 0).path + "/Index.noindex/DataStore")
}

@Test func editorSettingsFollowTheSelectedSchemeAndDestination() throws {
    let fixture = try EditorFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let source = fixture.project.appendingPathComponent("A.swift").path
    try fixture.select(scheme: "App", destination: "SIM-1")
    let older = try fixture.build(
        destination: iPhone, target: "Library", files: [source + ".lib"], at: Date(timeIntervalSince1970: 100))
    let newer = try fixture.build(destination: iPhone, files: [source], at: Date(timeIntervalSince1970: 200))
    _ = try fixture.build(destination: mac, target: "MacApp", files: [source], at: Date(timeIntervalSince1970: 300))
    let cache = CompileCommandCache()

    let phone = fixture.load(cache)
    #expect(phone.problem == nil)
    #expect(phone.destination == "iPhone 16 (18.4)")
    #expect(phone.builds == [newer.id, older.id])
    #expect(phone.database.targets.map(\.name) == ["App", "Library"])
    #expect(phone.database.command(for: source)?.arguments.contains("arm64-apple-ios18.0-simulator") == true)

    // Another simulator of the same platform uses the same builds.
    try fixture.select(scheme: "App", destination: "SIM-2")
    _ = try fixture.build(
        destination: otherPhone, target: "Library", files: [source + ".lib"], at: Date(timeIntervalSince1970: 50))
    #expect(fixture.load(cache).database.targets.map(\.name) == ["App", "Library"])

    try fixture.select(scheme: "App", destination: "MAC")
    let desktop = fixture.load(cache)
    #expect(desktop.destination == "My Mac")
    #expect(desktop.database.targets.map(\.name) == ["MacApp"])

    try fixture.select(scheme: "Other", destination: "SIM-1")
    #expect(fixture.load(cache).problem?.hasPrefix("Build Other on iPhone 16 (18.4)") == true)

    // Parsed logs are saved, and forgotten when their activities leave the history.
    let saved = try FileManager.default.contentsOfDirectory(
        atPath: CompileCommandCache.directory(fixture.store).path)
    #expect(Set([older.id, newer.id].map { $0 + ".json" }).isSubset(of: Set(saved)))
    try fixture.store.save(fixture.store.records().filter { $0.id != older.id })
    _ = fixture.load(cache)
    #expect(
        !FileManager.default.fileExists(
            atPath: CompileCommandCache.directory(fixture.store).appendingPathComponent(older.id + ".json").path))

    // The arguments merged before keep a target whose module no build in the history compiled.
    try fixture.select(scheme: "App", destination: "SIM-1")
    #expect(fixture.load(CompileCommandCache()).database.targets.map(\.name) == ["App", "Library"])
    DiscoveryCache(store: fixture.store).saveDestinations([iPhone], scheme: "App")
    try fixture.store.save([])
    let remembered = fixture.load(CompileCommandCache())
    #expect(remembered.problem == nil)
    #expect(remembered.database.targets.map(\.name) == ["App", "Library"])
}

@Test func editorSettingsKeepOnlyTargetsTheSchemeStillBuilds() throws {
    let fixture = try EditorFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try fixture.select(scheme: "App", destination: "SIM-1")
    let kit = fixture.project.appendingPathComponent("Kit.swift").path
    let shared = fixture.project.appendingPathComponent("Shared.swift").path
    let test = fixture.project.appendingPathComponent("Test.swift").path
    let before = ["App", "Helper", "Kit"]
    _ = try fixture.build(
        destination: iPhone, target: "AppTests", files: [test], at: Date(timeIntervalSince1970: 10),
        operation: .test, graph: before + ["AppTests"])
    _ = try fixture.build(
        destination: iPhone, target: "Kit", files: [kit], at: Date(timeIntervalSince1970: 20), graph: before)
    _ = try fixture.build(
        destination: iPhone, target: "Helper", files: [shared], at: Date(timeIntervalSince1970: 30), graph: before)
    // Kit is renamed Core. Helper compiles the same file as App, and didn't need to compile again.
    let after = ["App", "Helper", "Core"]
    _ = try fixture.build(
        destination: iPhone, target: "Core", files: [kit], at: Date(timeIntervalSince1970: 40), graph: after)
    _ = try fixture.build(
        destination: iPhone, target: "App", files: [shared], at: Date(timeIntervalSince1970: 50), graph: after)
    let settings = fixture.load()
    // The test's targets count, though the newest build has none.
    #expect(settings.database.targets.map(\.name) == ["App", "AppTests", "Core", "Helper"])
    #expect(settings.database.command(for: kit)?.target == "Core")
    // The index store is the newest build's DerivedData.
    #expect(settings.derivedData == fixture.store.derivedData(slot: 0).path)
}

@Test func editorSettingsSkipBuildsThatAreRunningOrWhoseDerivedDataIsGone() throws {
    let fixture = try EditorFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try fixture.select(scheme: "App", destination: "SIM-1")
    let source = fixture.project.appendingPathComponent("A.swift").path
    _ = try fixture.build(destination: iPhone, files: [source], at: Date(), phase: .building)
    #expect(fixture.load().problem?.hasPrefix("Build App on iPhone 16 (18.4)") == true)
    // A test builds and tests in one step. A run has finished building once it installs the app.
    _ = try fixture.build(destination: iPhone, files: [source], at: Date(), phase: .testing, operation: .test)
    #expect(fixture.load().problem?.hasPrefix("Build App on iPhone 16 (18.4)") == true)
    let running = try fixture.build(destination: iPhone, files: [source], at: Date(), phase: .running, operation: .run)
    #expect(fixture.load().builds == [running.id])
    try fixture.store.save(fixture.store.records().filter { $0.id != running.id })

    _ = try fixture.build(destination: iPhone, files: [source], at: Date(timeIntervalSince1970: 10))
    #expect(fixture.load().problem == nil)
    try FileManager.default.removeItem(at: fixture.store.derivedData(slot: 0))
    #expect(fixture.load().database.targets.isEmpty)
}

@Test func lspSetupCountsTargetsInTheSingularForOne() {
    var settings = EditorBuildSettings()
    settings.scheme = "App"
    settings.destination = "iPhone 16"
    let result = EditorSetup.Result(url: URL(fileURLWithPath: "/App/buildServer.json"), replaced: false)
    let target = CompileDatabase.Target(project: "App", name: "App", swift: nil, clang: [:])
    settings.database.targets = [target]
    #expect(EditorSetup.summary(result, settings: settings).contains("on iPhone 16 for 1 target."))
    settings.database.targets = [target, target]
    #expect(EditorSetup.summary(result, settings: settings).contains("on iPhone 16 for 2 targets."))
}
