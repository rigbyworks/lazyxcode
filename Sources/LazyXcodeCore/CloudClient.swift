import CryptoKit
import Foundation

public struct CloudCredentials: Sendable {
    public var issuer: String
    public var keyID: String
    public var privateKey: P256.Signing.PrivateKey
    public var warning: String?
    public init(issuer: String, keyID: String, privateKey: P256.Signing.PrivateKey, warning: String? = nil) {
        self.issuer = issuer
        self.keyID = keyID
        self.privateKey = privateKey
        self.warning = warning
    }
    public static let environmentNames = [
        "LAZYXCODE_ASC_ISSUER_ID", "LAZYXCODE_ASC_KEY_ID", "LAZYXCODE_ASC_PRIVATE_KEY_PATH",
    ]
    /// Whether any `LAZYXCODE_ASC_*` variable is set, so the environment overrides the saved account.
    public static func environmentOverrides(_ environment: [String: String]) -> Bool {
        environmentNames.contains { !(environment[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty }
    }
    /// The key named by the `LAZYXCODE_ASC_*` variables when any is set, for CI and scripts, or else the account the
    /// setup form saved. Throws `CloudNotConfigured` when there's neither.
    public static func load(
        environment: [String: String] = ProcessInfo.processInfo.environment, root: URL = Store.stateRoot,
        keys: any CloudKeyStore = KeychainKeyStore()
    ) throws -> CloudCredentials {
        if environmentOverrides(environment) { return try load(environment: environment) }
        guard let account = try CloudAccount.load(root: root) else { throw CloudNotConfigured() }
        guard let raw = try keys.read(keyID: account.keyID) else {
            throw AppError("The saved App Store Connect key is missing from the keychain. Set up Xcode Cloud again.")
        }
        guard let key = try? P256.Signing.PrivateKey(rawRepresentation: raw) else {
            throw AppError("The saved App Store Connect key is damaged. Set up Xcode Cloud again.")
        }
        return CloudCredentials(issuer: account.issuerID, keyID: account.keyID, privateKey: key)
    }
    private static func load(environment: [String: String]) throws -> CloudCredentials {
        let values = environmentNames.map { environment[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        guard values.allSatisfy({ !$0.isEmpty }) else {
            throw AppError(
                "Set all of \(environmentNames.joined(separator: ", ")), or unset them to use the saved key.")
        }
        guard let data = FileManager.default.contents(atPath: values[2]), let pem = String(data: data, encoding: .utf8)
        else {
            throw AppError("App Store Connect private key is unreadable")
        }
        let key = try privateKey(pem: pem)
        let attributes = try FileManager.default.attributesOfItem(atPath: values[2])
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        return CloudCredentials(
            issuer: values[0], keyID: values[1], privateKey: key,
            warning: mode & 0o077 != 0 ? "Private key is readable by other users. Set its permissions to 600." : nil)
    }
    static func privateKey(pem: String) throws -> P256.Signing.PrivateKey {
        guard let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) else {
            throw AppError("App Store Connect private key must be a PEM encoded P-256 key")
        }
        return key
    }
    public func token(now: Date = Date()) throws -> String {
        func encoded(_ value: JSONValue) throws -> String { try JSONEncoder().encode(value).base64URL }
        let header = try encoded(.object(["alg": .string("ES256"), "kid": .string(keyID), "typ": .string("JWT")]))
        let claims = try encoded(
            .object([
                "iss": .string(issuer), "iat": .number(floor(now.timeIntervalSince1970)),
                "exp": .number(floor(now.timeIntervalSince1970) + 600), "aud": .string("appstoreconnect-v1"),
            ]))
        let message = header + "." + claims
        return try message + "." + privateKey.signature(for: Data(message.utf8)).rawRepresentation.base64URL
    }
}

extension Data {
    fileprivate var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

public struct CloudResource: Identifiable, Sendable, Equatable {
    public var value: JSONValue
    public var id: String { value["id"].string }
    public var attributes: JSONValue { value["attributes"] }
    public var name: String {
        let name = attributes["name"].string
        return name.isEmpty ? attributes["fileName"].string : name
    }
    public var active: Bool { ["PENDING", "RUNNING"].contains(attributes["executionProgress"].string) }
    public var status: String {
        let complete = attributes["completionStatus"].string
        return complete.isEmpty ? attributes["executionProgress"].string : complete
    }
    public init(_ value: JSONValue) { self.value = value }
}

public struct CloudPage: Sendable {
    public var items: [CloudResource]
    public var included: [CloudResource]
    public var next: String
    public var hasOlderPages = false
    public init(items: [CloudResource], included: [CloudResource], next: String) {
        self.items = items
        self.included = included
        self.next = next
    }
    public func related(_ resource: CloudResource, _ relationship: String) -> CloudResource? {
        let reference = resource.value["relationships"][relationship]["data"]
        return included.first { $0.id == reference["id"].string && $0.value["type"] == reference["type"] }
    }
}

/// One of a run's actions, with what App Store Connect has for it so far.
public struct CloudActionDetails: Sendable {
    public var action: CloudResource
    public var issues: [CloudResource] = []
    public var tests: [CloudResource] = []
    public var artifacts: [CloudResource] = []
    /// Whether App Store Connect had more issues or tests than lazyxcode reads.
    public var moreIssues = false
    public var moreTests = false
    /// What couldn't be loaded. The rest of the action still shows.
    public var problems: [String] = []
    /// False until its issues, tests, and artifacts have been requested.
    public var loaded = false
    public init(action: CloudResource, artifacts: [CloudResource] = [], loaded: Bool = false) {
        self.action = action
        self.artifacts = artifacts
        self.loaded = loaded
    }
    public var isTest: Bool { action.attributes["actionType"].string == "TEST" }
    /// Whether the action hasn't started, or ended without starting. It has no resources of its own, and App Store
    /// Connect can answer a request for its artifacts with page after page from unrelated builds.
    var neverStarted: Bool {
        let attributes = action.attributes
        if ["PENDING", "NOT_STARTED"].contains(attributes["executionProgress"].string) { return true }
        return ["CANCELED", "SKIPPED"].contains(attributes["completionStatus"].string)
            && attributes["startedDate"].string.isEmpty
    }
}

public struct CloudDetails: Sendable {
    /// The run as it was when these were requested.
    public var run: CloudResource
    public var actions: [CloudActionDetails]
    public var loadedAt: Date
    public init(run: CloudResource, actions: [CloudActionDetails], loadedAt: Date = Date()) {
        self.run = run
        self.actions = actions
        self.loadedAt = loadedAt
    }
    public var complete: Bool { actions.allSatisfy(\.loaded) }
    public var artifacts: [CloudResource] { actions.flatMap(\.artifacts) }
    /// The result bundles of the run's test actions. Builds and archives have result bundles too, without tests.
    public var testResultBundles: [CloudResource] {
        actions.filter(\.isTest).flatMap(\.artifacts).filter(\.isResultBundle)
    }
}

private final class CloudRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    let api: Bool
    init(api: Bool) { self.api = api }
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url, url.scheme == "https", url.user == nil, url.password == nil,
            !api || CloudClient.isAPIURL(url)
        else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

public actor CloudClient {
    public let credentials: CloudCredentials
    private let apiSession: URLSession
    private let downloadSession: URLSession
    public init(credentials: CloudCredentials, apiSession: URLSession? = nil, downloadSession: URLSession? = nil) {
        self.credentials = credentials
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        let apiConfiguration = URLSessionConfiguration.ephemeral
        apiConfiguration.timeoutIntervalForRequest = 30
        // A response that trickles in never reaches the request timeout.
        apiConfiguration.timeoutIntervalForResource = 120
        self.apiSession =
            apiSession
            ?? URLSession(
                configuration: apiConfiguration, delegate: CloudRedirectPolicy(api: true), delegateQueue: nil)
        self.downloadSession =
            downloadSession
            ?? URLSession(configuration: configuration, delegate: CloudRedirectPolicy(api: false), delegateQueue: nil)
    }
    public static func isAPIURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "api.appstoreconnect.apple.com" && (url.port == nil || url.port == 443)
            && url.user == nil && url.password == nil && url.path.hasPrefix("/v1/")
    }
    public static func route(_ type: String, id: String, relationship: String? = nil) throws -> String {
        guard !id.isEmpty,
            id.unicodeScalars.allSatisfy({
                CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).contains($0)
            })
        else { throw AppError("Invalid Cloud resource ID") }
        return "/v1/\(type)/\(id)" + (relationship.map { "/" + $0 } ?? "")
    }
    public func page(_ path: String) async throws -> CloudPage {
        guard
            let url = URL(string: path, relativeTo: URL(string: "https://api.appstoreconnect.apple.com"))?.absoluteURL,
            Self.isAPIURL(url)
        else { throw AppError("Refusing an untrusted App Store Connect URL") }
        for attempt in 0..<4 {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Bearer \(try credentials.token())", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let data: Data
            let response: URLResponse
            do {
                let (bytes, receivedResponse) = try await apiSession.bytes(for: request)
                response = receivedResponse
                let limit = 32 * 1024 * 1024
                guard response.expectedContentLength <= limit else {
                    bytes.task.cancel()
                    throw AppError("App Store Connect response exceeded 32 MiB")
                }
                var body = Data()
                for try await byte in bytes {
                    guard body.count < limit else {
                        bytes.task.cancel()
                        throw AppError("App Store Connect response exceeded 32 MiB")
                    }
                    body.append(byte)
                }
                data = body
            } catch let error as AppError { throw error } catch {
                try Task.checkCancellation()
                if attempt < 3 {
                    try await Task.sleep(for: .seconds(1 << attempt))
                    continue
                }
                throw AppError("App Store Connect connection failed")
            }
            guard let http = response as? HTTPURLResponse else { throw AppError("Invalid App Store Connect response") }
            if (http.statusCode == 429 || http.statusCode >= 500) && attempt < 3 {
                let retry = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? Double(1 << attempt)
                // Report a long wait instead of looking stuck. The next refresh tries again.
                if retry <= 10 {
                    try await Task.sleep(for: .seconds(max(1, retry)))
                    continue
                }
            }
            guard (200..<300).contains(http.statusCode) else {
                let message =
                    http.statusCode == 401
                    ? "Check the issuer, key ID, and private key."
                    : http.statusCode == 403
                        ? "The API key cannot read this Xcode Cloud resource."
                        : http.statusCode == 429 ? "Too many requests. Retry later." : "Retry later."
                throw AppError("App Store Connect HTTP \(http.statusCode). \(message)")
            }
            let document = try JSONValue.decode(data)
            let resources =
                document["data"].array.isEmpty && document["data"].object["id"] != nil
                ? [document["data"]] : document["data"].array
            return CloudPage(
                items: resources.map(CloudResource.init), included: document["included"].array.map(CloudResource.init),
                next: document["links"]["next"].string)
        }
        throw AppError("App Store Connect retry limit reached")
    }
    /// The first `pages` pages of an action's resources, and whether it has more.
    private func first(_ pages: Int, of action: String, _ relationship: String)
        async throws -> (items: [CloudResource], more: Bool)
    {
        var items: [CloudResource] = []
        var next = try Self.route("ciBuildActions", id: action, relationship: relationship) + "?limit=200"
        for _ in 0..<pages where !next.isEmpty {
            let page = try await page(next)
            items += page.items
            next = page.next
        }
        return (items, !next.isEmpty)
    }
    public func all(_ path: String) async throws -> [CloudResource] {
        var next = path
        var visited = Set<String>()
        var items: [CloudResource] = []
        while !next.isEmpty {
            guard visited.insert(next).inserted, visited.count <= 1000 else {
                throw AppError("Invalid Cloud pagination")
            }
            let page = try await page(next)
            items += page.items
            next = page.next
        }
        return items
    }
    public func products() async throws -> [CloudResource] { try await all("/v1/ciProducts?limit=200") }
    public func workflows(_ product: String) async throws -> [CloudResource] {
        try await all(Self.route("ciProducts", id: product, relationship: "workflows") + "?limit=200")
    }
    public func runs(product: String, workflow: String, cursor: String = "") async throws -> CloudPage {
        let route = try Self.route(
            workflow.isEmpty ? "ciProducts" : "ciWorkflows", id: workflow.isEmpty ? product : workflow,
            relationship: "buildRuns")
        return try await page(
            cursor.isEmpty ? route + "?sort=-number&limit=25&include=" + Self.runIncludes : cursor)
    }
    /// One run, for refreshing a run that's no longer on the first page.
    public func run(_ id: String) async throws -> CloudPage {
        try await page(Self.route("ciBuildRuns", id: id) + "?include=" + Self.runIncludes)
    }
    private static let runIncludes = "workflow,sourceBranchOrTag,destinationBranch"
    /// Loads a run's actions, then each action's issues, tests, and artifacts. `update` receives the actions as soon as
    /// they're known and again as each one fills in. Something that can't be loaded is noted on its action. Throws only
    /// if the actions can't be listed.
    public func details(_ run: CloudResource, update: @Sendable (CloudDetails) async -> Void = { _ in })
        async throws -> CloudDetails
    {
        let actions = try await all(Self.route("ciBuildRuns", id: run.id, relationship: "actions") + "?limit=200")
        var details = CloudDetails(run: run, actions: actions.map { CloudActionDetails(action: $0) })
        await update(details)
        try await withThrowingTaskGroup(of: (Int, CloudActionDetails).self) { group in
            var waiting = details.actions.enumerated().makeIterator()
            func startNext() {
                guard let (index, action) = waiting.next() else { return }
                group.addTask { (index, try await self.load(action)) }
            }
            for _ in 0..<4 { startNext() }
            while let (index, action) = try await group.next() {
                details.actions[index] = action
                await update(details)
                startNext()
            }
        }
        details.loadedAt = Date()
        return details
    }
    private func load(_ pending: CloudActionDetails) async throws -> CloudActionDetails {
        var details = pending
        details.loaded = true
        if details.neverStarted { return details }
        let id = details.action.id
        do {
            let (artifacts, more) = try await first(1, of: id, "artifacts")
            // An action has a handful of artifacts, so a longer list is the unrelated one App Store Connect can send.
            guard !more else { throw AppError("App Store Connect listed artifacts from other builds") }
            details.artifacts = artifacts
        } catch { details.problems.append(try Self.problem("artifacts", error)) }
        do {
            (details.issues, details.moreIssues) = try await first(5, of: id, "issues")
        } catch { details.problems.append(try Self.problem("issues", error)) }
        if details.isTest {
            do {
                (details.tests, details.moreTests) = try await first(50, of: id, "testResults")
            } catch { details.problems.append(try Self.problem("test results", error)) }
        }
        return details
    }
    private static func problem(_ name: String, _ error: any Error) throws -> String {
        try Task.checkCancellation()
        return "Could not load \(name): \(error.localizedDescription)"
    }
    /// Downloads an artifact, renewing its link if it has expired.
    public func download(_ artifact: CloudResource, to destination: URL) async throws -> URL {
        do { return try await fetch(artifact, to: destination) } catch is ExpiredArtifactURL {
            guard let fresh = try await page(Self.route("ciArtifacts", id: artifact.id)).items.first else {
                throw AppError("Artifact is no longer available")
            }
            do { return try await fetch(fresh, to: destination) } catch is ExpiredArtifactURL {
                throw AppError("App Store Connect refused the artifact download")
            }
        }
    }
    private func fetch(_ artifact: CloudResource, to destination: URL) async throws -> URL {
        guard let url = URL(string: artifact.attributes["downloadUrl"].string), url.scheme == "https",
            url.host != nil, url.user == nil, url.password == nil
        else { throw AppError("Artifact has no valid HTTPS download URL") }
        let expected = Int64(artifact.attributes["fileSize"].number)
        if let size = try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize, expected > 0,
            Int64(size) == expected
        {
            return destination
        }
        let temporary: URL
        let response: URLResponse
        // This session never receives the App Store Connect bearer token.
        do { (temporary, response) = try await downloadSession.download(from: url) } catch {
            try Task.checkCancellation()
            throw AppError("Artifact download failed")
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse else { throw AppError("Invalid artifact download response") }
        if [400, 403, 410].contains(http.statusCode) { throw ExpiredArtifactURL() }
        guard (200..<300).contains(http.statusCode) else {
            throw AppError("Artifact download returned HTTP \(http.statusCode)")
        }
        let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard expected <= 0 || Int64(size) == expected else {
            throw AppError("Artifact size does not match Apple's metadata")
        }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".download-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: temporary, to: staging)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
        } else {
            try FileManager.default.moveItem(at: staging, to: destination)
        }
        return destination
    }
}
