import CryptoKit
import Foundation
import Testing

@testable import LazyXcodeCore

@Test func cloudTokenUsesES256AndShortLivedClaims() throws {
    let key = P256.Signing.PrivateKey()
    let credentials = CloudCredentials(issuer: "issuer", keyID: "key-id", privateKey: key)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let token = try credentials.token(now: now)
    let parts = token.split(separator: ".")
    func decode(_ part: Substring) throws -> Data {
        var base64 = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        return try #require(Data(base64Encoded: base64))
    }
    let header = try JSONValue.decode(decode(parts[0]))
    let claims = try JSONValue.decode(decode(parts[1]))
    #expect(header["alg"].string == "ES256")
    #expect(header["kid"].string == "key-id")
    #expect(claims["aud"].string == "appstoreconnect-v1")
    #expect(claims["exp"].number - claims["iat"].number == 600)
    let signature = try P256.Signing.ECDSASignature(rawRepresentation: decode(parts[2]))
    #expect(key.publicKey.isValidSignature(signature, for: Data((parts[0] + "." + parts[1]).utf8)))
}

final class MemoryKeyStore: CloudKeyStore, @unchecked Sendable {
    var keys: [String: Data] = [:]
    func read(keyID: String) throws -> Data? { keys[keyID] }
    func write(_ key: Data, keyID: String) throws { keys[keyID] = key }
    func delete(keyID: String) throws { keys[keyID] = nil }
}

private func temporaryRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
}

@Test func cloudCredentialsAreOptionalAndErrorsDoNotIncludeKeyContents() throws {
    let root = temporaryRoot()
    #expect(throws: CloudNotConfigured.self) {
        try CloudCredentials.load(environment: [:], root: root, keys: MemoryKeyStore())
    }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data("PRIVATE-KEY-SENTINEL".utf8).write(to: file)
    do {
        _ = try CloudCredentials.load(
            environment: [
                "LAZYXCODE_ASC_ISSUER_ID": "issuer", "LAZYXCODE_ASC_KEY_ID": "key",
                "LAZYXCODE_ASC_PRIVATE_KEY_PATH": file.path,
            ], root: root, keys: MemoryKeyStore())
        Issue.record("Malformed key accepted")
    } catch { #expect(!error.localizedDescription.contains("PRIVATE-KEY-SENTINEL")) }
}

@Test func cloudRejectsUntrustedPaginationAndResourceIDs() async throws {
    let client = CloudClient(
        credentials: CloudCredentials(issuer: "issuer", keyID: "key", privateKey: P256.Signing.PrivateKey()))
    for target in [
        "https://evil.example/v1/ciProducts", "http://api.appstoreconnect.apple.com/v1/ciProducts",
        "https://user@api.appstoreconnect.apple.com/v1/ciProducts",
    ] {
        do {
            _ = try await client.page(target)
            Issue.record("Untrusted URL accepted")
        } catch { #expect(error.localizedDescription.contains("untrusted")) }
    }
    #expect(throws: AppError.self) { try CloudClient.route("ciProducts", id: "../secret", relationship: "buildRuns") }
}

@Test func cloudRefreshPreservesOlderPagesAndUpdatesIncludedResources() {
    func resource(_ id: String, name: String = "") -> CloudResource {
        CloudResource(
            .object(["id": .string(id), "type": .string("ciBuildRuns"), "attributes": .object(["name": .string(name)])])
        )
    }
    var page = CloudPage(items: [resource("3"), resource("2")], included: [], next: "page2")
    page.merge(
        CloudPage(items: [resource("1")], included: [resource("workflow", name: "Old")], next: "page3"), older: true)
    page.merge(
        CloudPage(items: [resource("4"), resource("3")], included: [resource("workflow", name: "New")], next: "page2"),
        older: false)
    #expect(page.items.map(\.id) == ["4", "3", "2", "1"])
    #expect(page.next == "page3")
    #expect(page.included.map(\.name) == ["New"])
}

@Test func cloudLogRecognitionAndFingerprintTrackChanges() {
    let log = CloudResource(
        .object([
            "id": .string("log"), "attributes": .object(["fileName": .string("BUILD.TXT"), "fileSize": .number(42)]),
        ]))
    #expect(log.isLog)
    #expect(log.logFingerprint == "log:42")
}

@Test func cloudCredentialsComeFromTheSavedAccountUnlessTheEnvironmentOverrides() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let keys = MemoryKeyStore()
    let key = P256.Signing.PrivateKey()
    let issuer = "57246542-96fe-1a63-e053-0824d011072a"
    try CloudAccount(issuerID: issuer, keyID: "ABC123DEF4").save(key: key, root: root, keys: keys)

    let saved = try CloudCredentials.load(environment: [:], root: root, keys: keys)
    #expect(saved.issuer == issuer)
    #expect(saved.keyID == "ABC123DEF4")
    #expect(saved.privateKey.rawRepresentation == key.rawRepresentation)
    // Only the IDs go in the file.
    let file = try String(contentsOf: root.appendingPathComponent("cloud-account.json"), encoding: .utf8)
    #expect(!file.contains(key.rawRepresentation.base64EncodedString()))
    #expect(!file.lowercased().contains("private"))
    let mode =
        try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("cloud-account.json").path)[
            .posixPermissions] as? NSNumber
    #expect(mode?.intValue == 0o600)

    // A partly set environment still overrides, and says what's missing.
    do {
        _ = try CloudCredentials.load(environment: ["LAZYXCODE_ASC_KEY_ID": "OTHER"], root: root, keys: keys)
        Issue.record("Partial environment ignored")
    } catch { #expect(error.localizedDescription.contains("LAZYXCODE_ASC_PRIVATE_KEY_PATH")) }

    keys.keys = [:]
    #expect(throws: AppError.self) { try CloudCredentials.load(environment: [:], root: root, keys: keys) }
}

@Test func savingAnotherKeyReplacesTheOldOneAndRemovingDeletesBoth() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let keys = MemoryKeyStore()
    let issuer = "57246542-96fe-1a63-e053-0824d011072a"
    try CloudAccount(issuerID: issuer, keyID: "FIRST").save(key: P256.Signing.PrivateKey(), root: root, keys: keys)
    try CloudAccount(issuerID: issuer, keyID: "SECOND").save(key: P256.Signing.PrivateKey(), root: root, keys: keys)
    #expect(Set(keys.keys.keys) == ["SECOND"])
    #expect(try CloudAccount.load(root: root)?.keyID == "SECOND")

    try CloudAccount.remove(root: root, keys: keys)
    #expect(keys.keys.isEmpty)
    #expect(try CloudAccount.load(root: root) == nil)
    try CloudAccount.remove(root: root, keys: keys)
}

@Test func cloudSetupReadsDroppedPathsAndKeyFileNames() throws {
    #expect(CloudAccount.expandPath("  '/tmp/My Keys/AuthKey_X.p8' ", relativeTo: "/") == "/tmp/My Keys/AuthKey_X.p8")
    #expect(CloudAccount.expandPath(#"/tmp/My\ Keys/AuthKey_X.p8"#, relativeTo: "/") == "/tmp/My Keys/AuthKey_X.p8")
    #expect(CloudAccount.expandPath("keys/a.p8", relativeTo: "/work") == "/work/keys/a.p8")
    #expect(
        CloudAccount.expandPath("~/a.p8", relativeTo: "/")
            == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("a.p8").path)

    #expect(CloudAccount.keyID(fromFileName: "/x/AuthKey_2X9R4HXF34.p8") == "2X9R4HXF34")
    #expect(CloudAccount.keyID(fromFileName: "/x/key.p8") == nil)
    #expect(CloudAccount.validIssuerID("57246542-96fe-1a63-e053-0824d011072a"))
    #expect(!CloudAccount.validIssuerID("issuer"))
    #expect(!CloudAccount.validKeyID("../x"))
    #expect(!CloudAccount.validKeyID(""))
}

@Test func cloudSetupKeyFileErrorsDoNotIncludeKeyContents() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let bad = root.appendingPathComponent("AuthKey_BAD.p8")
    try Data("PRIVATE-KEY-SENTINEL".utf8).write(to: bad)
    do {
        _ = try CloudAccount.readKeyFile(bad.path)
        Issue.record("Malformed key accepted")
    } catch { #expect(!error.localizedDescription.contains("PRIVATE-KEY-SENTINEL")) }
    #expect(throws: AppError.self) { try CloudAccount.readKeyFile(root.path) }

    let key = P256.Signing.PrivateKey()
    let good = root.appendingPathComponent("AuthKey_GOOD.p8")
    try Data(key.pemRepresentation.utf8).write(to: good)
    #expect(try CloudAccount.readKeyFile(good.path).rawRepresentation == key.rawRepresentation)
}
