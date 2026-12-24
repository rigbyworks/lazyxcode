import CryptoKit
import Foundation
import SwiftTUI
import Synchronization
import Testing

@testable import LazyXcode
@testable import LazyXcodeCore

private final class SetupProtocol: URLProtocol, @unchecked Sendable {
    static let status = Mutex(200)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let status = Self.status.withLock { $0 }
        let body: String
        switch request.url?.lastPathComponent {
        case "buildRuns": body = #"{"data":[{"id":"run","attributes":{"number":704}}]}"#
        case "actions", "workflows": body = #"{"data":[]}"#
        default: body = #"{"data":[{"type":"ciProducts","id":"one","attributes":{"name":"App"}}],"links":{}}"#
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((status == 200 ? body : "{}").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class Keys: CloudKeyStore, @unchecked Sendable {
    var keys: [String: Data] = [:]
    func read(keyID: String) throws -> Data? { keys[keyID] }
    func write(_ key: Data, keyID: String) throws { keys[keyID] = key }
    func delete(keyID: String) throws { keys[keyID] = nil }
}

@MainActor private struct SetupFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let keys = Keys()
    let key = P256.Signing.PrivateKey()
    let model: WorkspaceModel
    let view: WorkspaceView
    var keyFile: URL { root.appendingPathComponent("AuthKey_2X9R4HXF34.p8") }

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(key.pemRepresentation.utf8).write(to: root.appendingPathComponent("AuthKey_2X9R4HXF34.p8"))
        model = WorkspaceModel(containers: [
            Container(kind: .project, name: "Example.xcodeproj", path: "/Example.xcodeproj")
        ])
        model.preferencesRoot = root.appendingPathComponent("state")
        model.environment = [:]
        model.cloudKeys = keys
        model.makeCloudClient = { credentials in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SetupProtocol.self]
            return CloudClient(credentials: credentials, apiSession: URLSession(configuration: configuration))
        }
        view = WorkspaceView(model: model, live: false)
    }
    func type(_ text: String) { for character in text { _ = view.handle(KeyPress(.character(character))) } }
    func finish() async { while let pending = model.pending { await pending.value } }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Suite(.serialized) @MainActor struct CloudSetupTests {
    @Test func cloudSummaryShowsTheRunWhileLoadingAndRecoversFromFailureAndCancellation() async throws {
        let fixture = try SetupFixture()
        defer { fixture.remove() }
        let model = fixture.model
        model.cloudMode = true
        model.cloudClient = model.makeCloudClient(
            CloudCredentials(issuer: "issuer", keyID: "key", privateKey: fixture.key))
        model.cloudPage.items = [CloudResource(.object(["id": "run", "attributes": .object(["number": 704])]))]

        SetupProtocol.status.withLock { $0 = 403 }
        defer { SetupProtocol.status.withLock { $0 = 200 } }
        model.selectCloud("run")
        #expect(model.displayedText.contains("XCODE CLOUD BUILD #704"))
        #expect(model.displayedText.contains("Loading build details"))
        await fixture.finish()
        fixture.type("a")
        #expect(model.displayedText.contains("HTTP 403"))
        #expect(!model.displayedText.contains("Loading build details"))

        SetupProtocol.status.withLock { $0 = 200 }
        model.selectCloud("run")
        let cancelled = model.pending
        _ = fixture.view.handle(KeyPress(.escape))
        await cancelled?.value
        #expect(!model.displayedText.contains("Loading build details"))
        #expect(model.displayedText.contains("[r]"))

        fixture.type("r")
        await model.cloudRefresh?.value
        await fixture.finish()
        #expect(model.displayedText.contains("ACTIONS (0)"))
        #expect(!model.displayedText.contains("HTTP 403"))
    }

    @Test func setupChecksTheKeyThenSavesItAndOffersToTrashTheFile() async throws {
        SetupProtocol.status.withLock { $0 = 200 }
        let fixture = try SetupFixture()
        defer { fixture.remove() }
        let model = fixture.model

        model.setUpCloud()
        #expect(model.textPrompt?.title == "Set up Xcode Cloud · 1 of 3")
        fixture.type(fixture.root.appendingPathComponent("missing.p8").path)
        _ = fixture.view.handle(KeyPress(.return))
        #expect(model.textPrompt?.error?.hasPrefix("No key file") == true)

        _ = fixture.view.handle(KeyPress(.character("u"), modifiers: .ctrl))
        fixture.type(fixture.keyFile.path)
        _ = fixture.view.handle(KeyPress(.return))
        #expect(model.textPrompt?.title == "Set up Xcode Cloud · 2 of 3")
        #expect(model.textPrompt?.text == "2X9R4HXF34")
        _ = fixture.view.handle(KeyPress(.return))

        #expect(model.textPrompt?.title == "Set up Xcode Cloud · 3 of 3")
        fixture.type("not an id")
        _ = fixture.view.handle(KeyPress(.return))
        #expect(model.textPrompt?.error?.hasPrefix("Enter the issuer ID") == true)
        _ = fixture.view.handle(KeyPress(.character("u"), modifiers: .ctrl))
        fixture.type("57246542-96fe-1a63-e053-0824d011072a")
        _ = fixture.view.handle(KeyPress(.return))
        #expect(model.textPrompt == nil)
        await fixture.finish()

        let account = try #require(try CloudAccount.load(root: model.preferencesRoot))
        #expect(account.keyID == "2X9R4HXF34")
        #expect(account.issuerID == "57246542-96fe-1a63-e053-0824d011072a")
        #expect(fixture.keys.keys["2X9R4HXF34"] == fixture.key.rawRepresentation)
        #expect(model.status == "Saved the key to your keychain. Found 1 Xcode Cloud product.")
        #expect(model.menu?.title == "Key file")
        #expect(
            model.menu?.items.map(\.title) == ["Move AuthKey_2X9R4HXF34.p8 to the Trash", "Keep AuthKey_2X9R4HXF34.p8"])

        // The saved account now loads without any environment variables.
        let credentials = try CloudCredentials.load(environment: [:], root: model.preferencesRoot, keys: fixture.keys)
        #expect(credentials.keyID == "2X9R4HXF34")
        #expect(model.cloudAccountItems().map(\.title).first == "Change App Store Connect key (2X9R4HXF34)...")

        model.removeCloudAccount()
        #expect(fixture.keys.keys.isEmpty)
        #expect(model.cloudAccount == nil)
        #expect(model.cloudAccountItems().map(\.title) == ["Set up Xcode Cloud..."])
    }

    @Test func rejectedKeyReopensTheLastStepAndSavesNothing() async throws {
        SetupProtocol.status.withLock { $0 = 401 }
        defer { SetupProtocol.status.withLock { $0 = 200 } }
        let fixture = try SetupFixture()
        defer { fixture.remove() }
        let model = fixture.model

        model.setUpCloud()
        fixture.type(fixture.keyFile.path)
        _ = fixture.view.handle(KeyPress(.return))
        _ = fixture.view.handle(KeyPress(.return))
        fixture.type("57246542-96fe-1a63-e053-0824d011072a")
        _ = fixture.view.handle(KeyPress(.return))
        await fixture.finish()

        #expect(model.textPrompt?.title == "Set up Xcode Cloud · 3 of 3")
        #expect(model.textPrompt?.text == "57246542-96fe-1a63-e053-0824d011072a")
        #expect(model.textPrompt?.error?.contains("HTTP 401") == true)
        #expect(try CloudAccount.load(root: model.preferencesRoot) == nil)
        #expect(fixture.keys.keys.isEmpty)
        #expect(FileManager.default.fileExists(atPath: fixture.keyFile.path))
    }

    @Test func switchingToCloudWithoutAKeyOpensSetup() async throws {
        let fixture = try SetupFixture()
        defer { fixture.remove() }
        let model = fixture.model
        model.toggleMode()
        await model.cloudRefresh?.value
        #expect(model.textPrompt?.title == "Set up Xcode Cloud · 1 of 3")
        #expect(model.cloudStatus.hasPrefix("Xcode Cloud isn't set up"))

        // Timed refreshes report it without reopening the form.
        _ = fixture.view.handle(KeyPress(.escape))
        #expect(model.textPrompt == nil)
        model.refreshCloud()
        await model.cloudRefresh?.value
        #expect(model.textPrompt == nil)
    }

    @Test func refreshDoesNotOpenTheProductMenuOverSetup() async throws {
        let fixture = try SetupFixture()
        defer { fixture.remove() }
        let model = fixture.model
        model.cloudMode = true
        model.cloudClient = model.makeCloudClient(
            CloudCredentials(issuer: "issuer", keyID: "OLD", privateKey: fixture.key))
        model.cloudProducts = ["one", "two"].map { CloudResource(.object(["id": .string($0)])) }

        model.setUpCloud()
        model.refreshCloud()
        await model.cloudRefresh?.value
        #expect(model.menu == nil)
        #expect(model.textPrompt?.title == "Set up Xcode Cloud · 1 of 3")

        // Opening a menu cancels the pending load, which would drop the key check.
        model.textPrompt = nil
        var finished = false
        model.load("Checking the key") {
            try await Task.sleep(for: .milliseconds(200))
            finished = true
        }
        let check = model.pending
        model.refreshCloud()
        await model.cloudRefresh?.value
        await check?.value
        #expect(model.menu == nil)
        #expect(finished)
    }
}
