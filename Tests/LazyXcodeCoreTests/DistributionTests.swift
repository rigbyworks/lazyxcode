import Foundation
import Testing

@testable import LazyXcodeCore

/// Stands in for `xcodebuild archive`, which writes an archive of App 1.2 (45), and `xcodebuild -exportArchive`,
/// which writes App.ipa. Nothing is signed or uploaded.
actor Distributor: CommandRunning {
    var calls: [[String]] = []
    /// The options plist that each export was given.
    var exportOptions: [Data] = []
    var archiveOutput = "SwiftCompile normal arm64 /src/App.swift\nCodeSign /build/App.app\n** ARCHIVE SUCCEEDED **\n"
    var archiveFails = false
    func failArchive(_ output: String) {
        archiveOutput = output
        archiveFails = true
    }
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        calls.append([executable] + arguments)
        guard executable == "xcodebuild" else { return Data() }
        if arguments.last == "archive", let index = arguments.firstIndex(of: "-archivePath") {
            output?(Data(archiveOutput.utf8))
            if archiveFails { throw AppError("xcodebuild exited 65:\n" + archiveOutput) }
            try Self.writeArchive(at: URL(fileURLWithPath: arguments[index + 1]))
        } else if arguments.first == "-exportArchive", let plist = arguments.firstIndex(of: "-exportOptionsPlist"),
            let path = arguments.firstIndex(of: "-exportPath")
        {
            exportOptions.append(try Data(contentsOf: URL(fileURLWithPath: arguments[plist + 1])))
            let directory = URL(fileURLWithPath: arguments[path + 1])
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for name in ["App.ipa", "DistributionSummary.plist", "ExportOptions.plist", "Packaging.log"] {
                FileManager.default.createFile(atPath: directory.appendingPathComponent(name).path, contents: nil)
            }
            output?(Data("Exported App to: \(directory.path)\n** EXPORT SUCCEEDED **\n".utf8))
        }
        return Data()
    }
    static func writeArchive(at url: URL, version: String = "1.2", build: String = "45") throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "ApplicationProperties": [
                "ApplicationPath": "Applications/App.app", "CFBundleShortVersionString": version,
                "CFBundleVersion": build, "CFBundleIdentifier": "com.example.app",
            ],
            "ArchiveVersion": 2, "CreationDate": Date(), "Name": "App", "SchemeName": "App",
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Info.plist"))
    }
}

private let iPhone = Destination(id: "PHONE-1", name: "iPhone", os: "26.0", platform: "iOS", physical: true)

@MainActor private func finish(_ manager: BuildManager) async throws {
    let deadline = Date().addingTimeInterval(5)
    while manager.active && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!manager.active)
}

private func plist(_ data: Data) throws -> [String: String] {
    try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
}

@Test func archiveArgumentsUseTheDevicePlatformAndTheArchivePath() {
    let container = Container(kind: .workspace, name: "App", path: "/App.xcworkspace")
    var record = BuildRecord(
        container: container, scheme: "App", destination: iPhone, operation: .archive, derivedData: "/cache",
        logPath: "/log")
    record.archivePath = "/Archives/2026-12-20/App 2026-12-20 14.03.12.xcarchive"
    let arguments = XcodeClient().arguments(for: record)
    #expect(arguments.contains("generic/platform=iOS"))
    #expect(
        arguments.suffix(3) == ["-archivePath", "/Archives/2026-12-20/App 2026-12-20 14.03.12.xcarchive", "archive"])
    // A Mac keeps its ID, and a plain build of a device is unchanged.
    record.simulator = Destination(id: "MAC-1", name: "My Mac", platform: "macOS")
    #expect(XcodeClient().arguments(for: record).contains("id=MAC-1"))
    record.simulator = iPhone
    record.operation = .build
    #expect(XcodeClient().arguments(for: record).contains("id=PHONE-1"))
    #expect(XcodeClient().arguments(for: record).last == "build")
}

@Test @MainActor func archiveIsListedWithItsVersionAndExportWritesAnIPAWithoutUploading() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let runner = Distributor()
    let manager = try BuildManager(store: fixture.store, client: XcodeClient(runner: runner))
    let archiveID = try await manager.start(
        container: fixture.container, scheme: "App", destination: iPhone, operation: .archive)
    try await finish(manager)
    let archived = try #require(manager.records.first { $0.id == archiveID })
    #expect(archived.phase == .succeeded)
    let path = try #require(archived.archivePath)
    #expect(Store.contains(URL(fileURLWithPath: path), in: fixture.root.appendingPathComponent("Archives")))
    #expect(path.hasSuffix(".xcarchive"))

    let archives = fixture.store.archives()
    #expect(archives.count == 1)
    let archive = try #require(archives.first)
    #expect(archive.path == path)
    #expect(archive.scheme == "App")
    #expect(archive.version == "1.2")
    #expect(archive.build == "45")
    #expect(archive.destination == iPhone)
    #expect(archive.title.hasPrefix("App · 1.2 (45) · "))

    let exportID = try await manager.start(
        container: fixture.container, scheme: archive.scheme, destination: archive.destination, operation: .export,
        archive: archive.path, exportOptions: .method(.adHoc))
    try await finish(manager)
    let exported = try #require(manager.records.first { $0.id == exportID })
    #expect(exported.phase == .succeeded)
    #expect(exported.archivePath == path)
    // An export builds nothing, so it holds no DerivedData slot.
    #expect(exported.derivedDataKey.isEmpty)
    let file = try #require(exported.export?.file)
    #expect(file.hasSuffix("/Export/App.ipa"))
    #expect(exported.export?.options == "Ad hoc")

    let calls = await runner.calls
    let export = try #require(calls.first { $0.contains("-exportArchive") })
    #expect(export.contains(path))
    // Xcode may sign only with what is already on this Mac, and may not create certificates or change profiles.
    #expect(!export.contains("-allowProvisioningUpdates"))
    #expect(
        try plist(#require(await runner.exportOptions.first)) == [
            "method": "release-testing", "signingStyle": "automatic", "destination": "export",
        ])
    #expect(!calls.contains { $0.contains { $0.localizedCaseInsensitiveContains("upload") } })

    let report = ActivityReport(record: exported, summary: BuildOutput())
    #expect(report.exportedPath == file)
    #expect(report.archivePath == path)
    #expect(report.conciseText().contains("Export succeeded in"))
    #expect(report.conciseText().contains("Exported: \(file)"))
    await manager.shutdown()
}

@Test @MainActor func aProjectPlistThatUploadsIsExportedOnly() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let archive = fixture.root.appendingPathComponent("Archives/App.xcarchive")
    try Distributor.writeArchive(at: archive)
    let options = fixture.root.appendingPathComponent("ExportOptions.plist")
    try PropertyListSerialization.data(
        fromPropertyList: ["method": "app-store-connect", "destination": "upload", "teamID": "ABCDE12345"],
        format: .xml, options: 0
    ).write(to: options)
    let runner = Distributor()
    let manager = try BuildManager(store: fixture.store, client: XcodeClient(runner: runner))
    let id = try await manager.start(
        container: fixture.container, scheme: "App", destination: iPhone, operation: .export, archive: archive.path,
        exportOptions: .plist(options))
    try await finish(manager)
    #expect(manager.records.first?.phase == .succeeded)
    #expect(manager.records.first?.export?.options == "ExportOptions.plist")
    #expect(
        try plist(#require(await runner.exportOptions.first)) == [
            "method": "app-store-connect", "destination": "export", "teamID": "ABCDE12345",
        ])
    let log = try String(contentsOf: fixture.store.logURL(id: id), encoding: .utf8)
    #expect(log.contains("ExportOptions.plist sets destination to upload. lazyxcode only exports, so it uses export."))
    await manager.shutdown()
}

@Test @MainActor func aFailedArchiveShowsSigningErrorsAndIsNotListed() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let runner = Distributor()
    await runner.failArchive(
        """
        /src/App.xcodeproj: error: No profiles for 'com.example.app' were found: Xcode couldn't find any iOS App \
        Development provisioning profiles matching 'com.example.app'. (in target 'App' from project 'App')
        ** ARCHIVE FAILED **

        """)
    let manager = try BuildManager(store: fixture.store, client: XcodeClient(runner: runner))
    _ = try await manager.start(
        container: fixture.container, scheme: "App", destination: iPhone, operation: .archive)
    try await finish(manager)
    let record = try #require(manager.records.first)
    #expect(record.phase == .buildFailed)
    #expect(fixture.store.archives().isEmpty)
    let summary = try ActivityHistory(store: fixture.store).summary(of: record)
    #expect(summary.diagnostics.count == 1)
    #expect(summary.diagnostics.first?.summary.hasPrefix("error: Signing — No profiles for 'com.example.app'") == true)
    #expect(summary.text().hasSuffix("** ARCHIVE FAILED **"))
    let report = ActivityReport(record: record, summary: summary)
    #expect(report.conciseText().contains("Archive failed in"))
    #expect(report.archivePath == nil)
    await manager.shutdown()
}

@Test func exportErrorsAreDiagnosticsWithoutXcodesPrefix() {
    var output = BuildOutput()
    output.append(
        Data(
            """
            error: exportArchive: No signing certificate "iOS Distribution" found
            error: exportArchive: The method developer-id is not supported for this archive.
            ** EXPORT FAILED **

            """.utf8))
    output.finish()
    #expect(
        output.diagnostics.map(\.summary) == [
            "error: Signing — No signing certificate \"iOS Distribution\" found",
            "error: Export — The method developer-id is not supported for this archive.",
        ])
}

@Test func archivesOfOneSchemeInTheSameSecondGetTheirOwnBundles() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    // Another project, as in another lazyxcode window, archiving into the same Archives folder.
    let other = ProjectStore(
        container: Container(
            kind: .project, name: "Other.xcodeproj", path: fixture.root.appendingPathComponent("Other.xcodeproj").path),
        stateRoot: fixture.root.appendingPathComponent("state"),
        cacheRoot: fixture.root.appendingPathComponent("cache"),
        archiveRoot: fixture.store.archiveRoot)
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let paths = [
        fixture.store.archiveURL(scheme: "App", date: date, id: "11111111-1111-1111-1111-111111111111"),
        fixture.store.archiveURL(scheme: "App", date: date, id: "22222222-2222-2222-2222-222222222222"),
        other.archiveURL(scheme: "App", date: date, id: "33333333-3333-3333-3333-333333333333"),
    ]
    #expect(Set(paths).count == 3)
    #expect(Set(paths.map { $0.deletingLastPathComponent() }).count == 1)
    #expect(paths[0].lastPathComponent.hasSuffix(" 11111111-1111-1111-1111-111111111111.xcarchive"))

    // Two archives started together in two lazyxcode processes each list their own bundle.
    let first = Distributor()
    let second = Distributor()
    let managers = try await MainActor.run {
        try [
            BuildManager(store: fixture.store, client: XcodeClient(runner: first)),
            BuildManager(store: other, client: XcodeClient(runner: second)),
        ]
    }
    for manager in managers {
        _ = try await manager.start(
            container: manager.store.container, scheme: "App", destination: iPhone, operation: .archive)
    }
    for manager in managers { try await finish(manager) }
    let archived = await MainActor.run { managers.compactMap { $0.records.first?.archivePath } }
    #expect(archived.count == 2)
    #expect(Set(archived).count == 2)
    #expect(fixture.store.archives().map(\.path) == [archived[0]])
    #expect(other.archives().map(\.path) == [archived[1]])
    for manager in managers { await manager.shutdown() }
}

@Test @MainActor func archivesAreNeverSanitized() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let runner = Distributor()
    let manager = try BuildManager(store: fixture.store, client: XcodeClient(runner: runner))
    _ = try await manager.start(
        container: fixture.container, scheme: "App", destination: iPhone, operation: .archive,
        sanitizers: Sanitizers(mode: .address, undefinedBehavior: true))
    try await finish(manager)
    #expect(manager.records.first?.phase == .succeeded)
    #expect(manager.records.first?.sanitizers == nil)
    let archive = try #require(await runner.calls.first { $0.last == "archive" })
    #expect(!archive.contains { $0.hasPrefix("-enable") && $0.hasSuffix("Sanitizer") })
    await manager.shutdown()
}

@Test func signingErrorsAreToldApartFromOtherBuildErrors() {
    #expect(BuildOutput.isSigning("Signing for \"App\" requires a development team."))
    #expect(
        BuildOutput.isSigning("Provisioning profile \"App Dev\" doesn't include the Push Notifications capability."))
    #expect(!BuildOutput.isSigning("Cannot use the result of assigning to a property."))
    #expect(!BuildOutput.isSigning("Unable to find a destination matching the provided destination specifier."))
}

@Test func deletedArchivesDropOutOfTheList() throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let first = fixture.store.archiveURL(scheme: "App", date: Date(timeIntervalSince1970: 1_000_000), id: "A")
    let second = fixture.store.archiveURL(scheme: "App/Watch", date: Date(timeIntervalSince1970: 2_000_000), id: "B")
    #expect(second.lastPathComponent.hasPrefix("App-Watch "))
    try Distributor.writeArchive(at: first, version: "1.0", build: "1")
    try Distributor.writeArchive(at: second, version: "1.1", build: "2")
    try fixture.store.recordArchive(path: first.path, scheme: "App", destination: iPhone, createdAt: Date())
    try fixture.store.recordArchive(path: second.path, scheme: "App", destination: iPhone, createdAt: Date())
    #expect(Set(fixture.store.archives().map(\.build)) == ["1", "2"])
    try FileManager.default.removeItem(at: first)
    #expect(fixture.store.archives().map(\.build) == ["2"])
}

@Test func exportOptionsAreFoundInTheProjectButNotInDependencies() throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    func write(_ path: String, _ values: [String: String]) throws {
        let url = fixture.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: url)
    }
    try write("ExportOptions.plist", ["method": "app-store-connect"])
    try write("ci/AdHoc.plist", ["method": "release-testing"])
    try write("App/Info.plist", ["CFBundleIdentifier": "com.example.app"])
    try write("Pods/Thing/ExportOptions.plist", ["method": "debugging"])
    try write(".github/ExportOptions.plist", ["method": "debugging"])
    try write("a/b/c/d/e/ExportOptions.plist", ["method": "debugging"])
    let found = ExportOptions.find(in: fixture.root).map {
        $0.path.replacingOccurrences(of: fixture.root.path, with: "")
    }
    #expect(found == ["/ci/AdHoc.plist", "/ExportOptions.plist"])
}

@Test @MainActor func archivesAndExportsStayInTheCommandLineHistoryWithoutPackageActions() async throws {
    let fixture = try TemporaryProject()
    defer { fixture.remove() }
    let manager = try BuildManager(store: fixture.store, client: XcodeClient(runner: Distributor()))
    _ = try await manager.start(
        container: fixture.container, scheme: "App", destination: iPhone, operation: .archive)
    try await finish(manager)
    let archive = try #require(fixture.store.archives().first)
    _ = try await manager.start(
        container: fixture.container, scheme: "App", destination: iPhone, operation: .export,
        archive: archive.path, exportOptions: .method(.adHoc))
    try await finish(manager)
    await manager.shutdown()

    var package = BuildRecord(
        container: fixture.container, scheme: "App", destination: Destination(id: "", name: "App"),
        operation: .resolvePackages, derivedData: "", logPath: fixture.store.logURL(id: "package").path)
    package.phase = .succeeded
    _ = try fixture.store.save([package] + fixture.store.records(), owned: [])
    let listed = try ActivityHistory(store: fixture.store).activities()
    #expect(listed.compactMap(\.operation) == [.export, .archive])
    #expect(try ActivityHistory(store: fixture.store).find(kind: .archive).archivePath == archive.path)
}
