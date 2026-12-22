import Foundation
import GoogleAuthKit
import Testing

@testable import GooglePlayKit

@Suite("Google Play commit outcome", .serialized)
struct GooglePlayCommitOutcomeTests {
    private func run(
        commit: MockHTTPResponse, track: String = #"{"track":"internal"}"#, rejectUnfinished: Bool = false
    ) async throws -> (error: (any Error)?, sessionID: String) {
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(UUID().uuidString).aab")
        try Data("artifact".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let (session, sessionID) = makeMockSession { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/upload/") { return .json(#"{"versionCode":412,"sha256":"abc"}"#) }
            if url.hasSuffix(":commit") { return commit }
            if request.httpMethod == "POST" { return .json(#"{"id":"edit-1"}"#) }
            if request.httpMethod == "DELETE" { return .json("{}") }
            return .json(track)
        }
        let client = GooglePlayClient(tokenProvider: { "test-token" }, session: session)
        do {
            _ = try await GooglePlayUploadService(client: client, packageName: "com.example.app")
                .uploadAndRelease(aabPath: file.path, track: "internal", rejectUnfinishedReleases: rejectUnfinished)
            return (nil, sessionID)
        } catch {
            return (error, sessionID)
        }
    }

    @Test("A commit with no clear answer keeps the edit and says so", arguments: [500, 503, 408])
    func unconfirmed(status: Int) async throws {
        let result = try await run(commit: .error(statusCode: status, body: "unavailable"))

        let error = try #require(result.error as? GooglePlayCommitUnconfirmedError)
        #expect(error.versionCode == 412 && error.editID == "edit-1" && error.track == "internal")
        #expect(!MockURLProtocol.requests(for: result.sessionID).contains { $0.method == "DELETE" })
        #expect(MockURLProtocol.requests(for: result.sessionID).filter { $0.path.hasSuffix(":commit") }.count == 1)
    }

    @Test("A refused commit discards the edit and reports Google's error")
    func refused() async throws {
        let result = try await run(commit: .error(statusCode: 403, body: "forbidden"))

        #expect(result.error is GoogleAPIError)
        #expect(MockURLProtocol.requests(for: result.sessionID).contains { $0.method == "DELETE" })
    }

    @Test("The opt-in check stops before uploading over an unfinished release", arguments: ["draft", "inProgress", "halted"])
    func unfinishedRelease(status: String) async throws {
        let result = try await run(
            commit: .json("{}"),
            track: #"{"track":"internal","releases":[{"versionCodes":["411"],"status":"\#(status)"}]}"#,
            rejectUnfinished: true)

        #expect(result.error?.localizedDescription.contains("411") == true)
        #expect(!MockURLProtocol.requests(for: result.sessionID).contains { $0.path.contains("/upload/") })
    }

    @Test("A completed release does not trip the check")
    func completedRelease() async throws {
        let result = try await run(
            commit: .json(#"{"id":"edit-1"}"#),
            track: #"{"track":"internal","releases":[{"versionCodes":["411"],"status":"completed"}]}"#,
            rejectUnfinished: true)

        #expect(result.error == nil)
    }
}
