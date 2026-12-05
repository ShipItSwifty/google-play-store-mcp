import Dispatch
import Foundation
import GoogleAuthKit
import Synchronization
import Testing

@testable import GooglePlayKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Resumes a continuation once, from whichever caller gets there first.
private final class FirstResult<Value: Sendable>: Sendable {
    private let continuation = Mutex<CheckedContinuation<Value?, Never>?>(nil)

    init(_ continuation: CheckedContinuation<Value?, Never>) {
        self.continuation.withLock { $0 = continuation }
    }

    func resolve(_ value: Value?) {
        continuation.withLock { $0.take() }?.resume(returning: value)
    }
}

/// The result of `task`, or `nil` when it has not finished within `seconds`, so a hang fails the
/// test instead of holding the suite.
private func result<Success: Sendable>(
    of task: Task<Success, any Error>, withinSeconds seconds: Int
) async -> Result<Success, any Error>? {
    await withCheckedContinuation { continuation in
        let outcome = FirstResult(continuation)
        Task {
            outcome.resolve(await task.result)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(seconds)) {
            outcome.resolve(nil)
        }
    }
}

/// Waits until the mock has received a request on `sessionID` that `matches`.
private func waitForRequest(on sessionID: String, where matches: (RecordedRequest) -> Bool) async throws {
    for _ in 0..<500 where !MockURLProtocol.requests(for: sessionID).contains(where: matches) {
        try await Task.sleep(for: .milliseconds(10))
    }
    let arrived = MockURLProtocol.requests(for: sessionID).contains(where: matches)
    try #require(arrived, "the request never reached the mock")
}

/// Answers edit create, commit, and delete; stalls every request `stalls` matches, so it stays in
/// flight until its task is cancelled.
///
/// The delete is answered after a short delay, so a delete sent from a cancelled task is cancelled
/// before its answer and shows in ``MockURLProtocol/cancelledRequests(for:)``; Apple's
/// `URLSession` can start such a request before abandoning it, so reaching the mock alone does
/// not prove it completed.
private func editServer(stalls: @escaping @Sendable (URLRequest) -> Bool) -> MockURLProtocol.Handler {
    { request in
        let path = request.url?.path ?? ""
        if stalls(request) { return .stall() }
        if request.httpMethod == "POST", path.hasSuffix("/edits") { return .json(#"{"id":"edit-1"}"#) }
        if request.httpMethod == "POST", path.hasSuffix(":commit") { return .json(#"{"id":"edit-1"}"#) }
        if request.httpMethod == "DELETE" {
            var answer = MockHTTPResponse.empty()
            answer.answerAfter = 0.05
            return answer
        }
        return .error(statusCode: 404, body: "unexpected \(request.httpMethod ?? "") \(path)")
    }
}

private func isEditDelete(_ request: RecordedRequest) -> Bool {
    request.method == "DELETE" && request.path.hasSuffix("/edits/edit-1")
}

/// Whether the mock received exactly one delete of the edit and answered it.
private func editDeletedOnce(on sessionID: String) -> Bool {
    MockURLProtocol.requests(for: sessionID).filter(isEditDelete).count == 1
        && !MockURLProtocol.cancelledRequests(for: sessionID).contains(where: isEditDelete)
}

/// Cancels the current task, so whatever it awaits next starts out cancelled.
private func cancelCurrentTask() {
    withUnsafeCurrentTask { $0?.cancel() }
}

/// A cancelled task cannot send a request: swift-corelibs-foundation sends nothing, and Apple's
/// `URLSession` abandons it at once. The edit a cancelled call opened must still be deleted.
@Suite("Edit cleanup after cancellation", .serialized)
struct EditCleanupCancellationTests {

    @Test("a read cancelled while a request is in flight still deletes its edit, once, and throws")
    func readOnlyEditCancelledInFlight() async throws {
        let (session, sessionID) = makeMockSession(handler: editServer { $0.httpMethod == "GET" })
        defer { MockURLProtocol.unregister(sessionID: sessionID) }
        let client = GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .immediate)

        let task = Task { try await client.listTracks(packageName: "com.example.app") }
        try await waitForRequest(on: sessionID) { $0.method == "GET" }
        task.cancel()

        let outcome = try #require(await result(of: task, withinSeconds: 10), "the cancelled read never finished")
        #expect(throws: (any Error).self) { try outcome.get() }
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(editDeletedOnce(on: sessionID))
        #expect(!requests.contains { $0.path.contains(":commit") })
    }

    @Test("a write cancelled while a request is in flight deletes its edit, once, and never commits")
    func committedEditCancelledInFlight() async throws {
        let (session, sessionID) = makeMockSession(handler: editServer { $0.httpMethod == "PUT" })
        defer { MockURLProtocol.unregister(sessionID: sessionID) }
        let client = GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .immediate)

        let task = Task {
            try await client.withCommittedEdit(packageName: "com.example.app") { editId in
                try await client.setTrack(
                    packageName: "com.example.app", editId: editId,
                    track: GooglePlayTrack(track: "internal", releases: [GooglePlayRelease(versionCodes: ["7"], status: .completed)]))
            }
        }
        try await waitForRequest(on: sessionID) { $0.method == "PUT" }
        task.cancel()

        let outcome = try #require(await result(of: task, withinSeconds: 10), "the cancelled write never finished")
        #expect(throws: (any Error).self) { try outcome.get() }
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(editDeletedOnce(on: sessionID))
        #expect(!requests.contains { $0.path.contains(":commit") })
    }

    @Test("an upload cancelled while the artifact is in flight deletes its edit, once, and never commits")
    func uploadCancelledInFlight() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let artifact = directory.appendingPathComponent("app-release.aab")
        try Data("artifact".utf8).write(to: artifact)
        let (session, sessionID) = makeMockSession(
            handler: editServer { $0.url?.absoluteString.contains("/upload/") == true })
        defer { MockURLProtocol.unregister(sessionID: sessionID) }
        let client = GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .immediate)
        let uploader = GooglePlayUploadService(client: client, packageName: "com.example.app")

        let task = Task { try await uploader.uploadAndRelease(aabPath: artifact.path, track: "internal") }
        try await waitForRequest(on: sessionID) { $0.path.contains("/bundles") }
        task.cancel()

        let outcome = try #require(await result(of: task, withinSeconds: 10), "the cancelled upload never finished")
        #expect(throws: (any Error).self) { try outcome.get() }
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(editDeletedOnce(on: sessionID))
        #expect(!requests.contains { $0.path.contains(":commit") })
    }

    @Test("a read whose task is cancelled as it fails deletes its edit and throws the original error")
    func readOnlyEditCancelledThenFails() async throws {
        let (session, sessionID) = makeMockSession(handler: editServer { _ in false })
        defer { MockURLProtocol.unregister(sessionID: sessionID) }
        let client = GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .immediate)

        let task = Task {
            try await client.withReadOnlyEdit(packageName: "com.example.app") { _ -> Int in
                cancelCurrentTask()
                throw CancellationError()
            }
        }
        let outcome = try #require(await result(of: task, withinSeconds: 10), "the cancelled read never finished")
        #expect(throws: CancellationError.self) { try outcome.get() }
        #expect(editDeletedOnce(on: sessionID))
    }

    @Test("a read that succeeds after its task is cancelled still deletes its edit and returns")
    func readOnlyEditCancelledThenSucceeds() async throws {
        let (session, sessionID) = makeMockSession(handler: editServer { _ in false })
        defer { MockURLProtocol.unregister(sessionID: sessionID) }
        let client = GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .immediate)

        let task = Task {
            try await client.withReadOnlyEdit(packageName: "com.example.app") { _ -> Int in
                cancelCurrentTask()
                return 7
            }
        }
        let outcome = try #require(await result(of: task, withinSeconds: 10), "the cancelled read never finished")
        #expect(try outcome.get() == 7)
        #expect(editDeletedOnce(on: sessionID))
    }
}
