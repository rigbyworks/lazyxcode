import Foundation
import Testing

@testable import LazyXcodeCore

private struct Resolver: CommandRunning {
    let resolve: @Sendable ([String]) async throws -> Void
    func run(_ executable: String, _ arguments: [String], output: (@Sendable (Data) -> Void)?) async throws -> Data {
        #expect(executable == "xcodebuild")
        #expect(arguments.contains("-resolvePackageDependencies"))
        try await resolve(arguments)
        return Data("Resolve Package Graph\n".utf8)
    }
}

private struct PackageFixture: Sendable {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store: ProjectStore
    let file: URL
    let pins = Data(
        """
        {"version":2,"pins":[{"identity":"network","location":"git@host:org/network.git",
        "state":{"revision":"7b0ca8","branch":"main"}}]}
        """.utf8)
    init() throws {
        let project = root.appendingPathComponent("App.xcodeproj")
        file = project.appendingPathComponent("project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try pins.write(to: file)
        store = ProjectStore(
            container: try #require(try Container.discover(in: root).first), stateRoot: root, cacheRoot: root)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }

    @MainActor func run(
        _ operation: LazyXcodeCore.Operation, resolve: @escaping @Sendable ([String]) async throws -> Void
    ) async throws -> BuildRecord {
        let client = XcodeClient(runner: Resolver(resolve: resolve))
        let manager = try BuildManager(store: store, client: client)
        let id = try await manager.start(
            container: store.container, scheme: "App", destination: Destination(id: "", name: "App"),
            operation: operation)
        await manager.wait(id)
        return try #require(try store.records().first { $0.id == id })
    }
}

@Test func packagePinsReadModernAndLegacyFormats() throws {
    let fixture = try PackageFixture()
    defer { fixture.remove() }
    let pin = try #require(try PackagePin.read(in: fixture.store.container).first)
    #expect(pin.name == "network" && pin.reference == "7b0ca8" && pin.location == "git@host:org/network.git")
    let legacy = Data(
        """
        {"version":1,"object":{"pins":[{"package":"Kit","repositoryURL":"https://token@example.org/kit",
        "state":{"version":"1.0.0","revision":"abc"}}]}}
        """.utf8)
    let old = try PackagePin.decode(legacy)
    #expect(old.first?.location == "https://example.org/kit")
    #expect(PackagePin.changes(from: old, to: [pin]) == ["Kit  1.0.0 → —", "network  — → 7b0ca8"])
    #expect(throws: AppError.self) { try PackagePin.decode(Data("{}".utf8)) }
}

@Test func resolvePackagesUsesProjectCheckoutAndStrictlyEnforcesPins() async throws {
    let fixture = try PackageFixture()
    defer { fixture.remove() }
    let resolved = try await fixture.run(.resolvePackages) { args in
        #expect(args.starts(with: ["-project", fixture.store.container.path]))
        #expect(!args.contains("-onlyUsePackageVersionsFromResolvedFile"))
        let index = try #require(args.firstIndex(of: "-clonedSourcePackagesDirPath"))
        #expect(args[index + 1] == fixture.store.derivedData(slot: 0).appendingPathComponent("SourcePackages").path)
    }
    #expect(resolved.phase == .succeeded && resolved.packageSummary == "Resolved 1 package.\nNo pins changed.")
    let strict = try await fixture.run(.resolveStrictly) { args in
        #expect(args.contains("-onlyUsePackageVersionsFromResolvedFile"))
        try Data(#"{"pins":[],"version":3}"#.utf8).write(to: fixture.file)
    }
    #expect(strict.phase == .packageFailed)
    #expect(try Data(contentsOf: fixture.file) == fixture.pins)
    try FileManager.default.removeItem(at: fixture.file)
    let missing = try await fixture.run(.resolveStrictly) { _ in Issue.record("Unexpected resolve") }
    #expect(missing.phase == .packageFailed)
}

@Test func updateRestoresPinsOnCancellationAndAuthenticationFailure() async throws {
    let fixture = try PackageFixture()
    defer { fixture.remove() }
    let cancelled = try await fixture.run(.updatePackages) { _ in
        try Data().write(to: fixture.file)
        throw CancellationError()
    }
    #expect(cancelled.phase == .cancelled)
    #expect(try Data(contentsOf: fixture.file) == fixture.pins)
    let failure = try await fixture.run(.updatePackages) { _ in
        throw AppError(
            "Failed to clone https://alice:secret@example.org/org/private.git?access_token=secret:\nfatal: could not read Username for 'https://example.org': terminal prompts disabled"
        )
    }
    #expect(failure.phase == .packageFailed)
    #expect(failure.error?.contains("secret") == false)
    #expect(failure.error?.contains("Authentication failed for https://example.org/org/private.git") == true)
    #expect(try !String(contentsOfFile: failure.logPath, encoding: .utf8).contains("secret"))
    #expect(try Data(contentsOf: fixture.file) == fixture.pins)
}

@Test @MainActor func cancellingActivePackageUpdateRestoresPinsAndReleasesCheckout() async throws {
    let fixture = try PackageFixture()
    defer { fixture.remove() }
    let (started, signal) = AsyncStream<Void>.makeStream()
    let runner = Resolver { _ in
        try Data().write(to: fixture.file)
        signal.yield()
        try await Task.sleep(for: .seconds(30))
    }
    let manager = try BuildManager(store: fixture.store, client: XcodeClient(runner: runner))
    let id = try await manager.start(
        container: fixture.store.container, scheme: "App", destination: Destination(id: "", name: "App"),
        operation: .updatePackages, onPhase: { if !$0.phase.active { signal.finish() } })
    for await _ in started {
        manager.cancel(id)
        break
    }
    await manager.wait(id)
    #expect(manager.records.first?.phase == .cancelled)
    #expect(try Data(contentsOf: fixture.file) == fixture.pins)
    let lease = try fixture.store.leaseDerivedData()
    defer { lease.release() }
    #expect(lease.url.path == fixture.store.derivedData(slot: 0).path)
}

@Test func signaledPackageUpdateRedactsHistoryAndLog() async throws {
    let fixture = try PackageFixture()
    defer { fixture.remove() }
    let failure = try await fixture.run(.updatePackages) { _ in
        throw CommandSignaled(
            executable: "xcodebuild", signal: SIGTERM,
            output: "Fetching https://alice:password@example.org/org/kit.git?access_token=secret")
    }
    #expect(failure.phase == .packageFailed)
    let message = try #require(failure.error)
    let log = try String(contentsOfFile: failure.logPath, encoding: .utf8)
    for text in [message, log] {
        #expect(text.contains("SIGTERM"))
        #expect(text.contains("Fetching https://example.org/org/kit.git"))
        #expect(!text.contains("alice") && !text.contains("password") && !text.contains("secret"))
    }
    #expect(try Data(contentsOf: fixture.file) == fixture.pins)
}

@Test func packageAuthenticationRedactsOtherRunnerErrors() async throws {
    let fixture = try PackageFixture()
    defer { fixture.remove() }
    let failure = try await fixture.run(.resolvePackages) { _ in
        let output = "fatal: Authentication failed for 'https://secret@example.org/private.git'"
        throw NSError(domain: "Resolver", code: 1, userInfo: [NSLocalizedDescriptionKey: output])
    }
    #expect(failure.error == "Authentication failed for https://example.org/private.git. Check your Git credentials.")
    #expect(try !String(contentsOfFile: failure.logPath, encoding: .utf8).contains("secret"))
}

@Test func resetRemovesOnlyThePrimaryCheckoutThenResolves() async throws {
    let fixture = try PackageFixture()
    defer { fixture.remove() }
    let slot = fixture.store.derivedData(slot: 0)
    let checkout = slot.appendingPathComponent("SourcePackages")
    try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
    let product = slot.appendingPathComponent("app")
    try Data().write(to: product)
    let reset = try await fixture.run(.resetPackageCache) { _ in
        #expect(!FileManager.default.fileExists(atPath: checkout.path))
        #expect(FileManager.default.fileExists(atPath: product.path))
        let kept = try Data(contentsOf: fixture.file)
        #expect(kept == fixture.pins)
    }
    #expect(reset.phase == .succeeded)
}

@Test func failedFirstUpdateLeavesNoPartialFileAndBlocksDiscovery() async throws {
    let fixture = try PackageFixture()
    defer { fixture.remove() }
    try FileManager.default.removeItem(at: fixture.file)
    let failure = try await fixture.run(.updatePackages) { _ in
        let client = XcodeClient(runner: Resolver { _ in Issue.record("Xcode query raced with update") })
        await #expect(throws: AppError.self) { try await client.schemes(fixture.store.container) }
        await #expect(throws: AppError.self) { try await client.buildSettings(fixture.store.container, scheme: "App") }
        await #expect(throws: AppError.self) {
            try await client.appBundleID(
                fixture.store.container, scheme: "App", destination: Destination(id: "test", name: "Test"))
        }
        try Data().write(to: fixture.file)
        throw AppError(
            "Fetching https://host/ok.git\nremote: Repository not found.\nfatal: repository 'https://host/private.git/' not found"
        )
    }
    #expect(failure.error == "Authentication failed for https://host/private.git. Check your Git credentials.")
    #expect(!FileManager.default.fileExists(atPath: fixture.file.path))
}

@Test func packageUpdateRefusesLinkedPins() async throws {
    let fixture = try PackageFixture()
    defer { fixture.remove() }
    let other = fixture.root.appendingPathComponent("other.resolved")
    try FileManager.default.moveItem(at: fixture.file, to: other)
    try FileManager.default.createSymbolicLink(at: fixture.file, withDestinationURL: other)
    let failure = try await fixture.run(.updatePackages) { _ in Issue.record("Unexpected resolve") }
    #expect(failure.phase == .packageFailed)
    #expect(try Data(contentsOf: other) == fixture.pins)
}

@Test func packageDiscoveryNamesPrivateSSHRepository() {
    let error = XcodeClient.packageResolutionError(
        """
        Failed to clone repository git@github.com:example/private.git:
        git@github.com: Permission denied (publickey).
        xcodebuild: error: Could not resolve package dependencies:
        """)
    #expect(error.message.contains("Authentication failed for git@github.com:example/private.git"))
}
