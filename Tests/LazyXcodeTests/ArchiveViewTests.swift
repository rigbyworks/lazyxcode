import Foundation
import LazyXcodeCore
import SwiftTUI
import SwiftTUICLI
import Testing

@testable import LazyXcode

/// Stands in for `xcodebuild archive` and `-exportArchive`: an archive of App 1.2 (45), exported as App.ipa.
private actor Xcodebuild: CommandRunning {
    var calls: [[String]] = []
    /// The `destination` of each export's options plist.
    var exportDestinations: [String] = []
    /// Fails exports the way Xcode does without a distribution certificate.
    var exportFails = false
    func failExports() { exportFails = true }
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        calls.append([executable] + arguments)
        guard executable == "xcodebuild" else { return Data() }
        func value(after flag: String) -> URL? {
            arguments.firstIndex(of: flag).map { URL(fileURLWithPath: arguments[$0 + 1]) }
        }
        if arguments.last == "archive", let archive = value(after: "-archivePath") {
            try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
            let info: [String: Any] = [
                "ApplicationProperties": [
                    "ApplicationPath": "Applications/App.app", "CFBundleShortVersionString": "1.2",
                    "CFBundleVersion": "45",
                ],
                "CreationDate": Date(), "Name": "App", "SchemeName": "App",
            ]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: archive.appendingPathComponent("Info.plist"))
            output?(Data("SwiftCompile normal arm64 /src/App.swift\nCodeSign App.app\n** ARCHIVE SUCCEEDED **\n".utf8))
        } else if let options = value(after: "-exportOptionsPlist"), let directory = value(after: "-exportPath") {
            let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: options), format: nil)
            exportDestinations.append((plist as? [String: Any])?["destination"] as? String ?? "")
            if exportFails {
                let failure =
                    "error: exportArchive: No signing certificate \"iOS Distribution\" found\n** EXPORT FAILED **\n"
                output?(Data(failure.utf8))
                throw AppError("xcodebuild exited 70:\n" + failure)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: directory.appendingPathComponent("App.ipa").path, contents: nil)
            output?(Data("Exported App to: \(directory.path)\n** EXPORT SUCCEEDED **\n".utf8))
        }
        return Data()
    }
}

/// A project with an export options plist, an iPhone, and a simulator, with lazyxcode's state and archives in a
/// temporary directory.
@MainActor private final class ArchiveProject {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lazyxcode archive \(UUID().uuidString)")
    let xcode = Xcodebuild()
    let model: WorkspaceModel
    let view: WorkspaceView
    var copied: [String] = []
    static let iPhone = Destination(id: "PHONE-1", name: "iPhone", os: "26.0", platform: "iOS", physical: true)
    static let simulator = Destination(id: "SIM-1", name: "iPhone 17", os: "26.0", platform: "iOS Simulator")

    init(target: Destination) throws {
        let project = root.appendingPathComponent("App")
        try FileManager.default.createDirectory(
            at: project.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["method": "app-store-connect", "destination": "upload"], format: .xml, options: 0
        ).write(to: project.appendingPathComponent("ExportOptions.plist"))
        let container = Container(
            kind: .project, name: "App.xcodeproj", path: project.appendingPathComponent("App.xcodeproj").path)
        let client = XcodeClient(runner: xcode)
        model = WorkspaceModel(containers: [container], client: client)
        let state = root.appendingPathComponent("state")
        model.manager = try BuildManager(
            store: ProjectStore(
                container: container, stateRoot: state, cacheRoot: state,
                archiveRoot: root.appendingPathComponent("Archives")),
            client: client)
        model.schemes = ["App"]
        model.scheme = "App"
        model.destinations = [Self.iPhone, Self.simulator]
        model.destinationID = target.id
        model.status = "Ready"
        // The stand-in answers no destination queries.
        model.lastDestinationRefresh = Date()
        view = WorkspaceView(model: model, live: false)
        model.copyPath = { [unowned self] path in
            copied.append(path)
            return true
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func press(_ key: KeyEvent) { _ = view.handle(KeyPress(key)) }
    func type(_ text: String) { for character in text { press(.character(character)) } }
    func finished(_ operation: LazyXcodeCore.Operation) async throws -> BuildRecord {
        // Other tests share the main actor, so give the activity as long as theirs.
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if let record = model.records.first(where: { $0.operation == operation }), !record.phase.active {
                return record
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AppError(
            "The \(operation.rawValue) didn't finish. Status: \(model.status). Activities: "
                + model.records.map { "\($0.operationLabel) \($0.phase.rawValue)" }.joined(separator: ", "))
    }
    func render() -> String {
        RenderOnce.render(
            view.frame(width: 120, height: 30), width: 120, environment: ["NO_COLOR": "1"], isStdoutTTY: false)
    }
    /// Saves what the terminal shows, when `LAZYXCODE_SNAPSHOT_DIR` is set.
    func snapshot(_ name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["LAZYXCODE_SNAPSHOT_DIR"] else { return }
        let url = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try render().write(to: url.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
    }
}

@Test @MainActor func archiveThenExportFromTheKeyboardShowsAndCopiesTheExportedFile() async throws {
    let project = try ArchiveProject(target: ArchiveProject.iPhone)
    let model = project.model
    project.press(.character("A"))
    #expect(model.menu?.title == "Archives")
    #expect(model.menu?.filtered.map(\.title) == ["Archive App for iOS devices"])
    project.press(.return)

    let archive = try await project.finished(.archive)
    #expect(archive.phase == .succeeded)
    #expect(archive.statusLabel == "OK")
    #expect(archive.operationLabel == "Archive")
    let path = try #require(archive.archivePath)
    #expect(model.selectedRecord?.id == archive.id)
    #expect(model.displayedText.contains("ARCHIVE\n  \(path)\n\n[Enter] Export   [Y] Copy path"))

    // The archive is listed with its scheme, version, and build number, and opens the export choices.
    project.press(.character("A"))
    try project.snapshot("archives-menu")
    let listed = try #require(model.menu?.filtered.dropFirst().first)
    #expect(listed.title.hasPrefix("App · 1.2 (45) · "))
    project.press(.arrowDown)
    project.press(.return)
    await model.pending?.value
    #expect(model.menu?.title == "Export App 1.2 (45)")
    #expect(
        model.menu?.filtered.map(\.title) == [
            "App Store Connect", "Ad hoc", "Development", "Developer ID", "Options file: ExportOptions.plist",
        ])
    try project.snapshot("export-menu")
    // Esc goes back to the archives.
    project.press(.escape)
    #expect(model.menu?.title == "Archives")
    project.press(.return)
    await model.pending?.value
    project.type("options")
    project.press(.return)

    let export = try await project.finished(.export)
    #expect(export.phase == .succeeded)
    let file = try #require(export.export?.file)
    #expect(file.hasSuffix("/Export/App.ipa"))
    // The project's plist asks to upload, and the export only exports.
    #expect(await project.xcode.exportDestinations == ["export"])
    #expect(model.selectedRecord?.id == export.id)
    #expect(
        model.displayedText.contains(
            "EXPORT\n  ExportOptions.plist · export only, nothing uploaded\n  Archive: \(path)\n  Exported: \(file)"))

    model.pane = 2
    #expect(model.footer(width: 200).contains("[Y] Copy path"))
    project.press(.character("Y"))
    #expect(project.copied == [file])
    #expect(model.status == "Copied \(file)")

    // Enter on the export reaches the file too.
    model.pane = 1
    project.press(.return)
    #expect(model.menu?.filtered.map(\.title) == ["Copy path", "Show in Finder"])
    project.press(.return)
    #expect(project.copied == [file, file])

    model.selectRecord(export.id)
    model.pane = 2
    await model.historyLoad?.value
    let output = project.render()
    // Without a terminal, the snapshot draws · as ?.
    #expect(output.contains("OK Export ? App"))
    #expect(output.contains("OK Archive ? App"))
    #expect(output.contains("** EXPORT SUCCEEDED **"))
    #expect(output.contains("  ExportOptions.plist ? export only, nothing uploaded"))
    #expect(output.contains("  Exported: "))
    try project.snapshot("export-output")
    await model.shutdown()
}

@Test @MainActor func archiveAndExportAreUnavailableForASimulatorTarget() async throws {
    let project = try ArchiveProject(target: ArchiveProject.simulator)
    let model = project.model
    let reason = "Simulator builds can't be archived or exported for distribution. Choose a device or Mac target."
    project.press(.character("A"))
    #expect(model.menu == nil)
    #expect(model.status == reason)

    model.actionMenu()
    project.type("export an archive")
    project.press(.return)
    #expect(model.menu == nil)
    #expect(model.status == reason)

    // An archive made for the iPhone can't be exported either while the Target is a simulator.
    let store = try #require(model.manager?.store)
    let path = store.archiveURL(scheme: "App", date: Date(), id: UUID().uuidString)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: ["SchemeName": "App"], format: .xml, options: 0)
        .write(to: path.appendingPathComponent("Info.plist"))
    try store.recordArchive(path: path.path, scheme: "App", destination: ArchiveProject.iPhone, createdAt: Date())
    let archive = try #require(store.archives().first)
    model.startExport(archive, .method(.appStoreConnect))
    #expect(model.status == reason)
    await model.queuedRequests.values.first?.value
    #expect(model.records.isEmpty)
    // Destination refreshes may query Xcode on a slow machine, but nothing archives or exports.
    #expect(!(await project.xcode.calls).contains { $0.contains("archive") || $0.contains("-exportArchive") })
    await model.shutdown()
}

@Test @MainActor func archivingLeavesTheNextBuildsSanitizersAlone() async throws {
    let project = try ArchiveProject(target: ArchiveProject.iPhone)
    let model = project.model
    model.sanitizers = Sanitizers(mode: .thread)
    project.press(.character("A"))
    project.press(.return)
    let archive = try await project.finished(.archive)
    #expect(archive.phase == .succeeded)
    #expect(archive.sanitizers == nil)
    let call = try #require(await project.xcode.calls.first { $0.last == "archive" })
    #expect(!call.contains("-enableThreadSanitizer"))
    // The one-shot choice is still there for the next build, run, or test.
    #expect(model.sanitizers == Sanitizers(mode: .thread))
    await model.shutdown()
}

@Test @MainActor func aFailedExportSaysHowToFixSigningWithoutLettingXcodeChangeProfiles() async throws {
    let project = try ArchiveProject(target: ArchiveProject.iPhone)
    let model = project.model
    await project.xcode.failExports()
    let store = try #require(model.manager?.store)
    let path = store.archiveURL(scheme: "App", date: Date(), id: UUID().uuidString)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: ["SchemeName": "App"], format: .xml, options: 0)
        .write(to: path.appendingPathComponent("Info.plist"))
    try store.recordArchive(path: path.path, scheme: "App", destination: ArchiveProject.iPhone, createdAt: Date())
    model.startExport(try #require(store.archives().first), .method(.appStoreConnect))

    let export = try await project.finished(.export)
    #expect(export.phase == .buildFailed)
    #expect(export.outputPath == nil)
    model.selectRecord(export.id)
    await model.historyLoad?.value
    let text = model.displayedText
    #expect(text.contains("error: Signing — No signing certificate \"iOS Distribution\" found"))
    #expect(text.contains("EXPORT\n  App Store Connect · export only, nothing uploaded"))
    #expect(text.contains(BuildRecord.exportSigningHelp.joined(separator: "\n")))
    #expect(!text.contains("Exported:"))
    // On a slow machine a destination refresh may also query Xcode, so count only the exports.
    let calls = await project.xcode.calls.filter { $0.first == "xcodebuild" }
    #expect(calls.filter { $0.contains("-exportArchive") }.count == 1)
    #expect(!calls.contains { $0.contains("-allowProvisioningUpdates") })
    model.pane = 2
    #expect(!model.footer(width: 200).contains("[Y] Copy path"))
    await model.shutdown()
}

@Test @MainActor func archiveUsesTheSchemesArchiveDefaultsAndNoRunTestOrSanitizerOptions() async throws {
    let project = try ArchiveProject(target: ArchiveProject.iPhone)
    let model = project.model
    let store = try #require(model.manager?.store)
    // Choices for builds, runs, and tests that an archive or export must not pick up.
    model.schemeConfigurations = SchemeConfigurations(run: "Debug", test: "Debug", archive: "Release")
    model.preferences.configurations[model.configurationKey] = "Staging"
    var launch = try store.launchSettings(for: "App", client: model.client)
    launch.rows = [.init(value: "-SkipOnboarding YES"), .init(key: "API_HOST", value: "staging.example")]
    try store.saveLaunchSettings(&launch, for: "App")
    model.sanitizers = Sanitizers(mode: .address, undefinedBehavior: true)
    model.pinSanitizers = true
    #expect(model.buildConfiguration(for: .build) == "Staging")

    project.press(.character("A"))
    #expect(model.menu?.filtered.first?.title == "Archive App for iOS devices · Release")
    project.press(.return)
    let archive = try await project.finished(.archive)
    #expect(archive.phase == .succeeded)
    #expect(archive.configuration == "Release")
    #expect(archive.sanitizers == nil)
    #expect(archive.testTargets == nil && archive.repetition == nil && archive.resultBundlePath == nil)

    model.startExport(try #require(store.archives().first), .method(.development))
    let export = try await project.finished(.export)
    #expect(export.phase == .succeeded)
    #expect(export.configuration == nil)
    #expect(export.sanitizers == nil)

    let calls = await project.xcode.calls
    let archiveCall = try #require(calls.first { $0.last == "archive" })
    let exportCall = try #require(calls.first { $0.contains("-exportArchive") })
    // Only the scheme, its Archive configuration, the device platform, and where to put the archive.
    #expect(
        Set(archiveCall.filter { $0.hasPrefix("-") }) == [
            "-project", "-scheme", "-configuration", "-destination", "-derivedDataPath", "-showBuildTimingSummary",
            "-archivePath",
        ])
    #expect(archiveCall.contains("Release") && archiveCall.contains("generic/platform=iOS"))
    #expect(
        Set(exportCall.filter { $0.hasPrefix("-") }) == [
            "-exportArchive", "-archivePath", "-exportOptionsPlist", "-exportPath",
        ])
    // Nothing installs, launches, or debugs the app.
    #expect(calls.allSatisfy { $0.first == "xcodebuild" })
    #expect(!calls.joined().contains { $0.contains("SkipOnboarding") || $0.contains("API_HOST") })
    // Pinned sanitizers stay for the next build.
    #expect(model.sanitizers == Sanitizers(mode: .address, undefinedBehavior: true) && model.pinSanitizers)

    // Without an Archive configuration in the scheme, xcodebuild uses the scheme's default, not the chosen one.
    model.schemeConfigurations = SchemeConfigurations(run: "Debug", test: "Debug")
    #expect(model.buildConfiguration(for: .archive) == nil)
    #expect(model.buildConfiguration(for: .export) == nil)
    project.press(.character("A"))
    #expect(model.menu?.filtered.first?.title == "Archive App for iOS devices")
    await model.shutdown()
}
