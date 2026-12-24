import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import LazyXcodeCore

private final class CloudProtocol: URLProtocol, @unchecked Sendable {
    struct State {
        var requests: [URLRequest] = []
        var forbidden = false
        var oversized = false
        var responses: [String: String]?
        var expired: Set<String> = []
    }
    static let state = Mutex(State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (forbidden, responses) = Self.state.withLock { state in
            state.requests.append(request)
            return (state.forbidden || state.expired.contains(request.url!.path), state.responses)
        }
        let body: String
        if let responses {
            body = responses[request.url!.path] ?? #"{"data":[]}"#
        } else if request.url?.query == "page=2" {
            body = #"{"data":[{"type":"ciProducts","id":"two","attributes":{"name":"Second"}}],"links":{}}"#
        } else {
            body =
                #"{"data":[{"type":"ciProducts","id":"one","attributes":{"name":"First"}}],"links":{"next":"https://api.appstoreconnect.apple.com/v1/ciProducts?page=2"}}"#
        }
        let oversized = Self.state.withLock { $0.oversized }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: forbidden ? 403 : 200, httpVersion: "HTTP/1.1",
            headerFields: oversized
                ? ["Content-Type": "application/json", "Content-Length": "40000000"]
                : ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct CloudTransportTests {
    private func client() -> CloudClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudProtocol.self]
        return CloudClient(
            credentials: CloudCredentials(issuer: "fixture", keyID: "fixture", privateKey: P256.Signing.PrivateKey()),
            apiSession: URLSession(configuration: configuration),
            downloadSession: URLSession(configuration: configuration))
    }
    @Test func productsFollowPaginationUsingOnlyAuthenticatedGETs() async throws {
        CloudProtocol.state.withLock { $0 = CloudProtocol.State() }
        let products = try await client().products()
        #expect(products.map(\.name) == ["First", "Second"])
        let requests = CloudProtocol.state.withLock { $0.requests }
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.httpMethod == "GET" })
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true })
    }
    @Test func forbiddenResponsesDoNotRetry() async throws {
        CloudProtocol.state.withLock { $0 = CloudProtocol.State(forbidden: true) }
        do {
            _ = try await client().products()
            Issue.record("Expected forbidden response")
        } catch { #expect(error.localizedDescription.contains("403")) }
        #expect(CloudProtocol.state.withLock { $0.requests.count } == 1)
    }
    @Test func pendingActionsStayInTheSummaryWithoutFetchingUnrelatedArtifacts() async throws {
        let run = CloudResource(.object(["id": "run", "attributes": .object(["number": 704])]))
        let page = CloudPage(items: [run], included: [], next: "")
        CloudProtocol.state.withLock {
            $0 = CloudProtocol.State(responses: [
                "/v1/ciBuildRuns/run/actions": """
                {"data":[
                    {"id":"archive","attributes":{"name":"Archive","executionProgress":"RUNNING"}},
                    {"id":"test","attributes":{"name":"Tests","actionType":"TEST","executionProgress":"PENDING"}}
                ]}
                """,
                "/v1/ciBuildActions/archive/artifacts":
                    #"{"data":[{"id":"current","attributes":{"fileName":"Build 704.zip"}}]}"#,
                "/v1/ciBuildActions/test/artifacts":
                    #"{"data":[{"id":"unrelated","attributes":{"fileName":"Build 408.zip"}}]}"#,
            ])
        }
        let details = try await client().details(run)
        #expect(details.text(run: run, page: page).contains("Tests  WAIT"))
        #expect(details.artifacts.map(\.id) == ["current"])
        let paths = CloudProtocol.state.withLock { $0.requests.compactMap { $0.url?.path } }
        #expect(!paths.contains { $0.hasPrefix("/v1/ciBuildActions/test/") })
    }
    @Test func anActionThatNeverRanOrFailsToLoadDoesNotHoldBackTheRest() async throws {
        let run = CloudResource(.object(["id": "run", "attributes": .object(["number": 704])]))
        CloudProtocol.state.withLock {
            $0 = CloudProtocol.State(responses: [
                "/v1/ciBuildRuns/run/actions": """
                {"data":[
                    {"id":"cancelled","attributes":{"name":"Archive","executionProgress":"COMPLETE",
                        "completionStatus":"CANCELED"}},
                    {"id":"unfiltered","attributes":{"name":"Build","startedDate":"2026-12-24T08:00:00Z",
                        "executionProgress":"COMPLETE","completionStatus":"SUCCEEDED"}},
                    {"id":"test","attributes":{"name":"Tests","actionType":"TEST","executionProgress":"COMPLETE",
                        "startedDate":"2026-12-24T08:00:00Z","completionStatus":"SUCCEEDED"}}
                ]}
                """,
                "/v1/ciBuildActions/unfiltered/artifacts": """
                {"data":[{"id":"unrelated"}],
                 "links":{"next":"https://api.appstoreconnect.apple.com/v1/ciBuildActions/unfiltered/artifacts?cursor=2"}}
                """,
                "/v1/ciBuildActions/test/issues": "not JSON",
                "/v1/ciBuildActions/test/artifacts":
                    #"{"data":[{"id":"bundle","attributes":{"fileName":"Tests.zip","fileType":"RESULT_BUNDLE"}}]}"#,
                "/v1/ciBuildActions/test/testResults": """
                {"data":[
                    {"id":"1","attributes":{"name":"ok()","status":"SUCCESS"}},
                    {"id":"2","attributes":{"name":"known()","status":"EXPECTED_FAILURE"}},
                    {"id":"3","attributes":{"className":"Suite","name":"bad()","status":"FAILURE",
                        "destinationTestResults":[{"duration":1.5},{"duration":2.5}]}}
                ]}
                """,
            ])
        }
        let updates = Mutex<[CloudDetails]>([])
        let details = try await client().details(run) { update in updates.withLock { $0.append(update) } }
        #expect(updates.withLock { $0.first?.complete } == false)
        #expect(updates.withLock { $0.first?.actions.count } == 3)
        #expect(details.complete)
        #expect(details.artifacts.map(\.id) == ["bundle"])
        #expect(details.testResultBundles.map(\.id) == ["bundle"])
        let text = details.text(run: run, page: CloudPage(items: [run], included: [], next: ""))
        #expect(text.contains("listed artifacts from other builds"))
        #expect(text.contains("Could not load issues"))
        #expect(text.contains("1 passed, 1 failed, 0 skipped, 1 failed as expected"))
        #expect(text.contains("✗ Suite.bad()  2.5s"))
        #expect(!details.settled(for: run))
        let paths = CloudProtocol.state.withLock { $0.requests.compactMap { $0.url?.path } }
        #expect(!paths.contains { $0.hasPrefix("/v1/ciBuildActions/cancelled/") })
        #expect(paths.filter { $0 == "/v1/ciBuildActions/unfiltered/artifacts" }.count == 1)
    }
    @Test func expiredArtifactLinksAreRenewedFromTheArtifactAlone() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        CloudProtocol.state.withLock {
            $0 = CloudProtocol.State(responses: [
                "/v1/ciArtifacts/file":
                    #"{"data":{"id":"file","attributes":{"downloadUrl":"https://example.com/fresh"}}}"#,
                "/fresh": "contents",
            ])
            $0.expired = ["/old"]
        }
        let artifact = CloudResource(
            .object(["id": "file", "attributes": .object(["downloadUrl": "https://example.com/old"])]))
        let file = try await client().download(artifact, to: directory.appendingPathComponent("file.txt"))
        #expect(try String(contentsOf: file, encoding: .utf8) == "contents")
        let requests = CloudProtocol.state.withLock { $0.requests }
        #expect(requests.compactMap { $0.url?.path } == ["/old", "/v1/ciArtifacts/file", "/fresh"])
        // Only App Store Connect gets the token.
        #expect(requests.map { $0.value(forHTTPHeaderField: "Authorization") != nil } == [false, true, false])
    }
    @Test func finishedRunsSettleOnceTheirResultsHaveHadTimeToArrive() throws {
        func run(_ progress: String) -> CloudResource {
            CloudResource(
                .object([
                    "id": "run",
                    "attributes": .object([
                        "executionProgress": .string(progress), "finishedDate": "2026-12-24T08:00:00Z",
                    ]),
                ]))
        }
        let finished = try #require(run("COMPLETE").date("finishedDate"))
        func details(_ progress: String, after seconds: TimeInterval) -> CloudDetails {
            CloudDetails(run: run(progress), actions: [], loadedAt: finished.addingTimeInterval(seconds))
        }
        #expect(!details("COMPLETE", after: 60).settled(for: run("COMPLETE")))
        #expect(details("COMPLETE", after: 600).settled(for: run("COMPLETE")))
        #expect(!details("RUNNING", after: 600).settled(for: run("RUNNING")))
        #expect(!details("RUNNING", after: 600).settled(for: run("COMPLETE")))
    }
    @Test func oversizedAPIResponsesAreRejectedWithoutRetry() async throws {
        CloudProtocol.state.withLock { $0 = CloudProtocol.State(oversized: true) }
        do {
            _ = try await client().products()
            Issue.record("Oversized response accepted")
        } catch { #expect(error.localizedDescription.contains("32 MiB")) }
        #expect(CloudProtocol.state.withLock { $0.requests.count } == 1)
    }

}
