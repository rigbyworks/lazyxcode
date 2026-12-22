import CryptoKit
import Foundation
import Security

/// The App Store Connect API key that Cloud mode signs in with, saved by its setup form.
///
/// The issuer and key IDs aren't secret, so they go in `cloud-account.json`. The private key goes in the login
/// keychain, so the `.p8` file the key came from can be deleted once setup finishes. The account has its own file
/// because each lazyxcode window saves its whole `Preferences` when any value changes.
public struct CloudAccount: Codable, Equatable, Sendable {
    public var version = 1
    public var issuerID: String
    public var keyID: String
    public init(issuerID: String, keyID: String) {
        self.issuerID = issuerID
        self.keyID = keyID
    }
    enum CodingKeys: String, CodingKey { case version, issuerID, keyID }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        issuerID = try values.decode(String.self, forKey: .issuerID)
        keyID = try values.decode(String.self, forKey: .keyID)
    }

    static func url(root: URL) -> URL { root.appendingPathComponent("cloud-account.json") }

    /// The saved account, or nil when Cloud mode hasn't been set up.
    public static func load(root: URL = Store.stateRoot) throws -> CloudAccount? {
        let url = url(root: root)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Store.read(CloudAccount.self, from: url)
    }

    /// Saves the key to `keys` before writing the IDs, so a saved account always has a key to go with it.
    public func save(key: P256.Signing.PrivateKey, root: URL = Store.stateRoot, keys: any CloudKeyStore) throws {
        let previous = try? Self.load(root: root)
        try keys.write(key.rawRepresentation, keyID: keyID)
        try Store.write(self, to: Self.url(root: root))
        if let previous, previous.keyID != keyID { try? keys.delete(keyID: previous.keyID) }
    }

    /// Deletes the saved IDs and the key. Does nothing when Cloud mode hasn't been set up.
    public static func remove(root: URL = Store.stateRoot, keys: any CloudKeyStore) throws {
        guard let account = try? load(root: root) else {
            try? FileManager.default.removeItem(at: url(root: root))
            return
        }
        try keys.delete(keyID: account.keyID)
        try FileManager.default.removeItem(at: url(root: root))
    }

    /// Checks that an issuer ID is the UUID App Store Connect shows above the team keys.
    public static func validIssuerID(_ value: String) -> Bool { UUID(uuidString: value) != nil }

    /// Checks that a key ID could be one App Store Connect issued: letters and digits only, as in `2X9R4HXF34`.
    public static func validKeyID(_ value: String) -> Bool {
        (1...64).contains(value.count)
            && value.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII }
    }

    /// The key ID in an App Store Connect download's name, `AuthKey_<key id>.p8`, or nil for another name.
    public static func keyID(fromFileName path: String) -> String? {
        let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        guard name.hasPrefix("AuthKey_") else { return nil }
        let id = String(name.dropFirst("AuthKey_".count))
        return validKeyID(id) ? id : nil
    }

    /// Turns a path typed or dropped into the terminal into a file path: trims it, removes surrounding quotes and
    /// the backslashes a dropped path escapes spaces with, and expands `~`.
    public static func expandPath(_ text: String, relativeTo directory: String) -> String {
        var path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.count >= 2, let first = path.first, first == path.last, first == "'" || first == "\"" {
            path = String(path.dropFirst().dropLast())
        } else {
            var unescaped = ""
            var escaping = false
            for character in path {
                if escaping || character != "\\" {
                    unescaped.append(character)
                    escaping = false
                } else {
                    escaping = true
                }
            }
            path = unescaped
        }
        path = (path as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = (directory as NSString).appendingPathComponent(path) }
        return (path as NSString).standardizingPath
    }

    /// Reads the private key from an App Store Connect `.p8` download. Errors never include the file's contents.
    public static func readKeyFile(_ path: String) throws -> P256.Signing.PrivateKey {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw AppError("No key file at \(path)")
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= 16 * 1024, let data = FileManager.default.contents(atPath: path),
            let pem = String(data: data, encoding: .utf8)
        else {
            throw AppError("The key file is unreadable or isn't an App Store Connect key")
        }
        return try CloudCredentials.privateKey(pem: pem)
    }
}

/// Where the saved App Store Connect private key is kept.
public protocol CloudKeyStore: Sendable {
    /// The key's raw P-256 representation, or nil when there's none for `keyID`.
    func read(keyID: String) throws -> Data?
    func write(_ key: Data, keyID: String) throws
    /// Succeeds when there's no key for `keyID`.
    func delete(keyID: String) throws
}

/// Keeps the key as a generic password in the login keychain. Only lazyxcode can read it without the keychain
/// asking first. Each update of an unsigned build counts as another app, so the keychain asks once after it.
public struct KeychainKeyStore: CloudKeyStore {
    public static let service = "lazyxcode App Store Connect API key"
    public init() {}
    private func query(_ keyID: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
            kSecAttrAccount as String: keyID,
        ]
    }
    public func read(keyID: String) throws -> Data? {
        var query = query(keyID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Self.error(status, "read") }
        return data
    }
    public func write(_ key: Data, keyID: String) throws {
        let update = SecItemUpdate(query(keyID) as CFDictionary, [kSecValueData as String: key] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw Self.error(update, "save") }
        var item = query(keyID)
        item[kSecValueData as String] = key
        item[kSecAttrLabel as String] = "lazyxcode: App Store Connect key \(keyID)"
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Self.error(status, "save") }
    }
    public func delete(keyID: String) throws {
        let status = SecItemDelete(query(keyID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.error(status, "delete") }
    }
    private static func error(_ status: OSStatus, _ verb: String) -> AppError {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
        return AppError("Could not \(verb) the App Store Connect key in the keychain: \(message)")
    }
}

/// Thrown when Cloud mode has neither a saved key nor the `LAZYXCODE_ASC_*` environment variables.
public struct CloudNotConfigured: LocalizedError, Sendable {
    public init() {}
    public var errorDescription: String? {
        "Xcode Cloud isn't set up. Press : and choose Set up Xcode Cloud. Local builds need no API key."
    }
}
