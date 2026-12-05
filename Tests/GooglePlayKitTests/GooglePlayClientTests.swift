import Foundation
import GoogleAuthKit
import Synchronization
import Testing

@testable import GooglePlayKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Builds a client backed by a mock session and a canned token, skipping RSA signing and OAuth2.
private func makeClient(
    handler: @escaping MockURLProtocol.Handler
) -> (client: GooglePlayClient, sessionID: String) {
    let (session, sessionID) = makeMockSession(handler: handler)
    return (GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .immediate), sessionID)
}

private struct Echo: Codable, Sendable, Equatable {
    let value: String
}

/// Exercises the HTTP primitives on `GooglePlayClient` directly — most are only reached
/// indirectly through `GooglePlayReadAPI`/`GooglePlayUploadService`, which don't touch every
/// verb (`patch`) or helper (`authorized(_:)`) that downstream consumers rely on directly.
@Suite("Google Play client HTTP primitives", .serialized)
struct GooglePlayClientTests {

    @Test("token-provider failures use the library error type")
    func tokenProviderFailure() async throws {
        let (session, _) = makeMockSession { _ in .empty() }
        let client = GooglePlayClient(tokenProvider: { throw URLError(.timedOut) }, session: session)
        await #expect(throws: GoogleAPIError.self) {
            let _: Echo = try await client.get("/anything")
        }
    }

    @Test("invalid request bodies use the library error type")
    func encodingFailure() async throws {
        let (client, sessionID) = makeClient { _ in .empty() }
        await #expect(throws: GoogleAPIError.self) {
            let _: Echo = try await client.post("/anything", body: ["fraction": Double.nan])
        }
        #expect(MockURLProtocol.requests(for: sessionID).isEmpty)
    }

    @Test("transport failures use GoogleAPIError for every request kind", arguments: ["get", "delete", "post", "binary", "file"])
    func transportFailure(kind: String) async throws {
        let (client, _) = makeClient { _ in .failure() }
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try Data("payload".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: GoogleAPIError.self) {
            switch kind {
            case "get": let _: Echo = try await client.get("/anything")
            case "delete": try await client.delete("/anything")
            case "post": try await client.postExpectingNoContent("/anything", body: Echo(value: "req"))
            case "binary": _ = try await client.uploadBinary(path: "/anything", data: Data(), contentType: "application/octet-stream")
            default: _ = try await client.uploadFile(path: "/anything", fileURL: file, contentType: "application/octet-stream")
            }
        }
    }

    @Test("GET decodes a 2xx JSON body")
    func getDecodes() async throws {
        let (client, _) = makeClient { _ in .json(#"{"value":"hi"}"#) }
        let result: Echo = try await client.get("/anything")
        #expect(result == Echo(value: "hi"))
    }

    @Test("POST with a body sends JSON and decodes the response")
    func postWithBodySendsJSON() async throws {
        let (client, sessionID) = makeClient { _ in .json(#"{"value":"posted"}"#) }
        let result: Echo = try await client.post("/anything", body: Echo(value: "req"))
        #expect(result == Echo(value: "posted"))

        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.first?.method == "POST")
    }

    @Test("PUT sends JSON and decodes the response")
    func putSendsJSON() async throws {
        let (client, sessionID) = makeClient { _ in .json(#"{"value":"put"}"#) }
        let result: Echo = try await client.put("/anything", body: Echo(value: "req"))
        #expect(result == Echo(value: "put"))
        #expect(MockURLProtocol.requests(for: sessionID).first?.method == "PUT")
    }

    @Test("PATCH sends JSON and decodes the response")
    func patchSendsJSON() async throws {
        let (client, sessionID) = makeClient { _ in .json(#"{"value":"patched"}"#) }
        let result: Echo = try await client.patch("/anything", body: Echo(value: "req"))
        #expect(result == Echo(value: "patched"))
        #expect(MockURLProtocol.requests(for: sessionID).first?.method == "PATCH")
    }

    @Test("postExpectingNoContent succeeds without a body to decode")
    func postExpectingNoContentSucceeds() async throws {
        let (client, sessionID) = makeClient { _ in .empty(statusCode: 200) }
        try await client.postExpectingNoContent("/anything", body: Echo(value: "req"))
        #expect(MockURLProtocol.requests(for: sessionID).first?.method == "POST")
    }

    @Test("postExpectingNoContent surfaces a non-2xx status")
    func postExpectingNoContentFails() async throws {
        let (client, _) = makeClient { _ in .error(statusCode: 400, body: "bad request") }
        await #expect(throws: GoogleAPIError.self) {
            try await client.postExpectingNoContent("/anything", body: Echo(value: "req"))
        }
    }

    @Test("DELETE succeeds with no content")
    func deleteSucceeds() async throws {
        let (client, sessionID) = makeClient { _ in .empty() }
        try await client.delete("/anything")
        #expect(MockURLProtocol.requests(for: sessionID).first?.method == "DELETE")
    }

    @Test("uploadBinary sends the payload and returns the raw response body")
    func uploadBinarySucceeds() async throws {
        let (client, sessionID) = makeClient { _ in .json(#"{"value":"uploaded"}"#) }
        let data = try await client.uploadBinary(
            path: "/anything", data: Data("payload".utf8), contentType: "application/octet-stream")

        #expect(String(data: data, encoding: .utf8) == #"{"value":"uploaded"}"#)
        let request = try #require(MockURLProtocol.requests(for: sessionID).first)
        #expect(request.method == "POST")
        #expect(request.body == Data("payload".utf8))
    }

    @Test("uploadBinary surfaces a non-2xx status as uploadFailed")
    func uploadBinaryFails() async throws {
        let (client, _) = makeClient { _ in .error(statusCode: 500, body: "server error") }
        do {
            _ = try await client.uploadBinary(path: "/anything", data: Data(), contentType: "application/octet-stream")
            Issue.record("Expected uploadBinary to throw")
        } catch let error as GoogleAPIError {
            guard case .uploadFailed(let asset, let reason) = error else {
                Issue.record("Expected .uploadFailed, got \(error)")
                return
            }
            #expect(asset == "/anything")
            #expect(reason.contains("500"))
        }
    }

    @Test("uploadFile streams a file to the media-upload endpoint and returns the response body")
    func uploadFileSucceeds() async throws {
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(UUID().uuidString).aab")
        try Data("payload".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let (client, sessionID) = makeClient { _ in .json(#"{"value":"uploaded"}"#) }

        let data = try await client.uploadFile(path: "/anything", fileURL: file, contentType: "application/octet-stream")

        #expect(String(data: data, encoding: .utf8) == #"{"value":"uploaded"}"#)
        let request = try #require(MockURLProtocol.requests(for: sessionID).first)
        #expect(request.method == "POST")
        #expect(request.path.hasPrefix("/upload/androidpublisher/v3"))
        #expect(request.query?.contains("uploadType=media") == true)
        // Whether a URLProtocol can see a file-backed body differs between Darwin and Linux
        // Foundation, so the bytes are only compared when they are visible.
        if let body = request.body, !body.isEmpty {
            #expect(body == Data("payload".utf8))
        }
    }

    @Test("uploadFile surfaces a non-2xx status as uploadFailed")
    func uploadFileFails() async throws {
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(UUID().uuidString).aab")
        try Data("payload".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let (client, _) = makeClient { _ in .error(statusCode: 413, body: "too large") }

        do {
            _ = try await client.uploadFile(path: "/anything", fileURL: file, contentType: "application/octet-stream")
            Issue.record("Expected uploadFile to throw")
        } catch let error as GoogleAPIError {
            guard case .uploadFailed(_, let reason) = error else {
                Issue.record("Expected .uploadFailed, got \(error)")
                return
            }
            #expect(reason.contains("413"))
        }
    }

    @Test("a non-2xx status is reported with the response body")
    func nonSuccessStatusThrowsAPIError() async throws {
        let (client, _) = makeClient { _ in .error(statusCode: 403, body: #"{"error":{"message":"nope"}}"#) }
        do {
            let _: Echo = try await client.get("/anything")
            Issue.record("Expected a thrown error")
        } catch let error as GoogleAPIError {
            guard case .apiError(let statusCode, let body) = error else {
                Issue.record("Expected .apiError, got \(error)")
                return
            }
            #expect(statusCode == 403)
            #expect(body.contains("nope"))
        }
    }

    @Test("a 401 is sent once and reported with Google's message, not retried or re-authenticated")
    func unauthorizedIsNotRetried() async throws {
        let tokens = Mutex(0)
        let (session, sessionID) = makeMockSession { _ in
            .error(
                statusCode: 401,
                body:
                    #"{"error":{"code":401,"message":"The current user has insufficient permissions to perform the requested operation."}}"#
            )
        }
        let client = GooglePlayClient(
            tokenProvider: {
                tokens.withLock { $0 += 1 }
                return "test-token"
            }, session: session, retryPolicy: .immediate)
        do {
            let _: Echo = try await client.get("/applications/com.example.app/purchases/voidedpurchases")
            Issue.record("Expected a thrown error")
        } catch let error as GoogleAPIError {
            #expect(
                error.localizedDescription
                    == "Google API error (401): The current user has insufficient permissions to perform the requested operation.")
        }
        #expect(MockURLProtocol.requests(for: sessionID).count == 1)
        #expect(tokens.withLock { $0 } == 1)
    }

    @Test("a malformed response body is reported as a decoding failure, not a crash")
    func malformedBodyThrowsDecodingFailed() async throws {
        let (client, _) = makeClient { _ in .json("not json") }
        do {
            let _: Echo = try await client.get("/anything")
            Issue.record("Expected a thrown error")
        } catch let error as GoogleAPIError {
            guard case .decodingFailed(let path, let type, _) = error else {
                Issue.record("Expected .decodingFailed, got \(error)")
                return
            }
            #expect(path.hasSuffix("/anything"))
            #expect(type.contains("Echo"))
        }
    }

    @Test("a blank 2xx body decodes as {} for a type whose fields are all optional", arguments: ["", " \n\t\r "])
    func blankBodyDecodesAsEmptyObject(body: String) async throws {
        let (client, _) = makeClient { _ in MockHTTPResponse(statusCode: 200, body: Data(body.utf8)) }
        let tracks: GooglePlayTracksResponse = try await client.get("/anything")
        #expect(tracks.tracks == nil)
        let posted: GooglePlayTracksResponse = try await client.post("/anything", body: Echo(value: "req"))
        #expect(posted.tracks == nil)
    }

    @Test("a blank 2xx body still fails to decode a type with required fields", arguments: ["", "  \n"])
    func blankBodyStillFailsForRequiredFields(body: String) async throws {
        let (client, _) = makeClient { _ in MockHTTPResponse(statusCode: 200, body: Data(body.utf8)) }
        for method in ["GET", "POST"] {
            do {
                let edit: GooglePlayEdit =
                    method == "GET"
                    ? try await client.get("/applications/com.example.app/edits/e1")
                    : try await client.post("/applications/com.example.app/edits")
                Issue.record("Expected a thrown error, got edit \(edit.id)")
            } catch let error as GoogleAPIError {
                guard case .decodingFailed(let path, let type, _) = error else {
                    Issue.record("Expected .decodingFailed, got \(error)")
                    continue
                }
                #expect(path.hasPrefix("/androidpublisher/v3/applications/com.example.app/edits"))
                #expect(type == "GooglePlayEdit")
            }
        }
    }

    @Test("isBlank accepts only JSON whitespace")
    func blankDetection() {
        #expect(GooglePlayClient.isBlank(Data()))
        #expect(GooglePlayClient.isBlank(Data(" \r\n\t".utf8)))
        #expect(!GooglePlayClient.isBlank(Data("{}".utf8)))
        #expect(!GooglePlayClient.isBlank(Data([0x00])))
        #expect(GooglePlayClient.decodableBody(Data()) == Data("{}".utf8))
        #expect(GooglePlayClient.decodableBody(Data("[1]".utf8)) == Data("[1]".utf8))
    }

    @Test("authorized(_:) sets the bearer token on an arbitrary request")
    func authorizedSetsBearerToken() async throws {
        let (session, _) = makeMockSession(handler: { _ in .empty() })
        let client = GooglePlayClient(tokenProvider: { "test-token" }, session: session)

        let request = URLRequest(url: URL(string: "https://example.com")!)
        let authorized = try await client.authorized(request)

        #expect(authorized.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
    }
}

/// Google answers some list calls on an empty collection with `200` and a body of zero bytes.
/// Each of these reads an empty result from that answer instead of failing to decode it.
@Suite("Empty collections answered with an empty body", .serialized)
struct EmptyListBodyTests {

    static let endpoints = [
        "subscriptions", "subscriptionOffers", "oneTimeProducts", "oneTimeProductOffers", "deviceTierConfigs",
        "trackReleases", "appRecoveries", "systemApkVariants",
    ]

    /// Calls the list method `endpoint` names, returning how many items it read and its next
    /// page token, if it has one.
    private static func list(_ endpoint: String, _ client: GooglePlayClient) async throws -> (Int, String?) {
        let package = "com.example.app"
        switch endpoint {
        case "subscriptions":
            let page = try await client.listSubscriptions(packageName: package)
            return (page.items.count, page.nextPageToken)
        case "subscriptionOffers":
            let page = try await client.listSubscriptionOffers(
                packageName: package, productId: GooglePlayClient.allParents, basePlanId: GooglePlayClient.allParents)
            return (page.items.count, page.nextPageToken)
        case "oneTimeProducts":
            let page = try await client.listOneTimeProducts(packageName: package)
            return (page.items.count, page.nextPageToken)
        case "oneTimeProductOffers":
            let page = try await client.listOneTimeProductOffers(
                packageName: package, productId: GooglePlayClient.allParents, purchaseOptionId: GooglePlayClient.allParents)
            return (page.items.count, page.nextPageToken)
        case "deviceTierConfigs":
            let page = try await client.listDeviceTierConfigs(packageName: package)
            return (page.items.count, page.nextPageToken)
        case "trackReleases":
            return (try await client.listTrackReleases(packageName: package, track: "production").count, nil)
        case "appRecoveries":
            return (try await client.listAppRecoveries(packageName: package, versionCode: 42).count, nil)
        default:
            return (try await client.listSystemApkVariants(packageName: package, versionCode: 42).count, nil)
        }
    }

    @Test("a zero-byte 200 reads as an empty list", arguments: endpoints)
    func zeroByteBodyIsEmpty(endpoint: String) async throws {
        let (session, sessionID) = makeMockSession { _ in .empty(statusCode: 200) }
        let client = GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .immediate)
        let (count, token) = try await Self.list(endpoint, client)
        #expect(count == 0)
        #expect(token == nil)
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.count == 1)
        #expect(requests.first?.method == "GET")
    }
}
