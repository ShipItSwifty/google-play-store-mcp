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
        guard case .apiError(let rootStatus, _) = error.googleAPIError else {
            Issue.record("expected an API error at the root, got \(String(describing: error.googleAPIError))")
            return
        }
        #expect(rootStatus == status)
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

        let error = try #require(result.error as? GooglePlayUnfinishedReleaseError)
        #expect(error.packageName == "com.example.app" && error.track == "internal")
        #expect(error.releases.map(\.status.rawValue) == [status])
        #expect(error.releases.first?.versionCodes == ["411"])
        guard case .invalidConfiguration(let reason) = error.googleAPIError else {
            Issue.record("expected invalidConfiguration at the root")
            return
        }
        #expect(
            reason == """
                Google Play: track 'internal' has a release that is not completed: \(status) (version codes 411). \
                Finish or remove it first, or turn the check off. Nothing was uploaded.
                """)
        #expect(error.localizedDescription == "Invalid configuration: \(reason)")
        #expect(!MockURLProtocol.requests(for: result.sessionID).contains { $0.path.contains("/upload/") })
    }

    @Test("Every failure reads as a service error with its API error at the root")
    func serviceErrors() throws {
        let api = GoogleAPIError.apiError(statusCode: 429, body: "slow down")
        let unconfirmed = GooglePlayCommitUnconfirmedError(
            packageName: "com.example.app", track: "internal", versionCode: 412, editID: "edit-1", underlying: api)
        let cancelled = GooglePlayCommitUnconfirmedError(
            packageName: "com.example.app", track: "internal", versionCode: 412, editID: "edit-1",
            underlying: CancellationError())
        let failures: [any GoogleServiceError] = [api, unconfirmed]

        for failure in failures {
            guard case .apiError(let status, _) = failure.googleAPIError else {
                Issue.record("expected an API error at the root of \(failure)")
                continue
            }
            #expect(status == 429)
        }
        #expect(cancelled.googleAPIError == nil)
        #expect(unconfirmed.localizedDescription.contains("not known whether version code 412"))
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
