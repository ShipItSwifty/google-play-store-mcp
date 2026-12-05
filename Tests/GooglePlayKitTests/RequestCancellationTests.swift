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
private final class FirstOutcome<Value: Sendable>: Sendable {
    private let continuation = Mutex<CheckedContinuation<Value?, Never>?>(nil)

    init(_ continuation: CheckedContinuation<Value?, Never>) {
        self.continuation.withLock { $0 = continuation }
    }

    func resolve(_ value: Value?) {
        continuation.withLock { $0.take() }?.resume(returning: value)
    }
}

/// The value of `work`, or `nil` when it has not finished within `seconds`.
///
/// The work runs in an unstructured task and the limit on a Dispatch timer, so a deadlock inside
/// the work fails the test instead of holding the suite: a structured child that never returns
/// would keep its parent waiting too.
private func value<Value: Sendable>(
    withinSeconds seconds: Int, _ work: @escaping @Sendable () async -> Value
) async -> Value? {
    await withCheckedContinuation { continuation in
        let outcome = FirstOutcome(continuation)
        Task {
            outcome.resolve(await work())
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(seconds)) {
            outcome.resolve(nil)
        }
    }
}

/// A flag the mock handler sets and clears from the URLSession work queue.
private final class Flag: Sendable {
    private let value = Mutex(false)

    func set() {
        value.withLock { $0 = true }
    }

    func take() -> Bool {
        value.withLock { value in
            defer { value = false }
            return value
        }
    }
}

/// Waits until the mock has received a request on `sessionID`.
private func waitForRequest(on sessionID: String) async throws {
    for _ in 0..<500 where MockURLProtocol.requests(for: sessionID).isEmpty {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(!MockURLProtocol.requests(for: sessionID).isEmpty, "the request never reached the mock")
}

/// Cancels the current task, so whatever it awaits next starts out cancelled.
private func cancelCurrentTask() {
    withUnsafeCurrentTask { $0?.cancel() }
}

private func isCancellation(_ error: (any Error)?) -> Bool {
    (error as? URLError)?.code == .cancelled
}

@Suite("Request cancellation", .serialized)
struct RequestCancellationTests {

    /// Iterations of the cancel-while-completing race. About half of them order the requests so
    /// the race is reached, and each of those costs the mock's 2 ms delay.
    static let raceIterations = 300

    private static let url = URL(string: "https://api.example.test/v1/resource")

    /// Two requests in parallel; the first fails, so leaving the `async let` scope cancels the
    /// second while its response is being delivered. swift-corelibs-foundation's async
    /// `URLSession.data(for:)` deadlocks on exactly this: its cancellation handler blocks on the
    /// session's work queue while holding the task's status lock, and the work queue is
    /// resuming that same task.
    @Test("a request cancelled while its response is delivered does not deadlock")
    func cancelWhileCompleting() async throws {
        let failureAnswered = Flag()
        let (session, sessionID) = makeMockSession { request in
            if request.url?.path.hasSuffix("/fails") == true {
                failureAnswered.set()
                return .error(statusCode: 400, body: #"{"error":{"message":"rejected"}}"#)
            }
            // Holding the work queue while the failure reaches the caller makes the
            // cancellation arrive while this response is still being delivered.
            if failureAnswered.take() {
                Thread.sleep(forTimeInterval: 0.002)
            }
            return .json(#"{"value":"ok"}"#)
        }
        defer { MockURLProtocol.unregister(sessionID: sessionID) }
        let client = GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .none)

        let finished = await value(withinSeconds: 30) {
            for _ in 0..<Self.raceIterations {
                async let failing = client.getRaw("/fails")
                async let succeeding = client.getRaw("/succeeds")
                _ = try? await (failing, succeeding)
            }
            return true
        }
        #expect(finished == true, "\(Self.raceIterations) cancelled request pairs did not finish within 30 seconds: a request deadlocked")
    }

    @Test("the helper returns the body and response of a completed request")
    func helperCompletes() async throws {
        let url = try #require(Self.url)
        let (session, sessionID) = makeMockSession { _ in .json(#"{"value":"ok"}"#) }
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let (data, response) = try await CancellationSafeRequest.run { completion in
            session.dataTask(with: URLRequest(url: url), completionHandler: completion)
        }
        #expect(String(decoding: data, as: UTF8.self) == #"{"value":"ok"}"#)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
    }

    @Test("the helper passes a transport error through")
    func helperTransportError() async throws {
        let url = try #require(Self.url)
        let (session, sessionID) = makeMockSession { _ in .failure() }
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let error = await #expect(throws: URLError.self) {
            try await CancellationSafeRequest.run { completion in
                session.dataTask(with: URLRequest(url: url), completionHandler: completion)
            }
        }
        #expect(error?.code == .timedOut)
    }

    @Test("an already cancelled task sends no request and throws URLError.cancelled")
    func helperCancelledBeforeStart() async throws {
        let url = try #require(Self.url)
        let (session, sessionID) = makeMockSession { _ in .json("{}") }
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let result = await Task {
            cancelCurrentTask()
            return try await CancellationSafeRequest.run { completion in
                session.dataTask(with: URLRequest(url: url), completionHandler: completion)
            }
        }.result
        #expect(isCancellation(result.error))
        #expect(MockURLProtocol.requests(for: sessionID).isEmpty)
    }

    @Test("cancelling a request in flight stops it with URLError.cancelled")
    func helperCancelledInFlight() async throws {
        let url = try #require(Self.url)
        let (session, sessionID) = makeMockSession { _ in .stall() }
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let task = Task {
            try await CancellationSafeRequest.run { completion in
                session.dataTask(with: URLRequest(url: url), completionHandler: completion)
            }
        }
        try await waitForRequest(on: sessionID)
        task.cancel()
        let result = await value(withinSeconds: 10) { await task.result }
        let failure = try #require(result, "the cancelled request never finished").error
        #expect(isCancellation(failure))
    }

    @Test("a task completed twice at once resumes the caller once, with the first outcome")
    func helperCompletedTwice() async throws {
        let url = try #require(Self.url)
        let (session, sessionID) = makeMockSession { _ in .stall() }
        defer { MockURLProtocol.unregister(sessionID: sessionID) }
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))

        // A session whose delegate queue runs operations concurrently can deliver a response and a
        // cancellation for one task from two threads. The second must not resume the continuation
        // again, which would kill the process.
        let tasks = Mutex<[URLSessionTask]>([])
        let finished = await value(withinSeconds: 30) {
            var outcomes = 0
            for _ in 0..<200 {
                let result = await Result {
                    try await CancellationSafeRequest.run { completion in
                        let task = session.dataTask(with: URLRequest(url: url))
                        tasks.withLock { $0.append(task) }
                        DispatchQueue.global().async {
                            DispatchQueue.concurrentPerform(iterations: 2) { index in
                                if index == 0 {
                                    completion(Data("ok".utf8), response, nil)
                                } else {
                                    completion(nil, nil, URLError(.cancelled))
                                }
                            }
                        }
                        return task
                    }
                }
                switch result {
                case .success(let (data, _)) where data == Data("ok".utf8): outcomes += 1
                case .failure(let error) where isCancellation(error): outcomes += 1
                default: Issue.record("unexpected outcome: \(result)")
                }
            }
            return outcomes
        }
        #expect(finished == 200, "every run must finish with exactly one of the two completions")

        // The stalled requests stay in flight until cancelled. Wait for every one to end, so none
        // reaches the mock after this session is gone and is recorded against the next test's.
        let started = tasks.withLock { $0 }
        started.forEach { $0.cancel() }
        for _ in 0..<500 where started.contains(where: { $0.state != .completed }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(started.allSatisfy { $0.state == .completed })
    }

    @Test("a cancellation between creating and recording the task cancels the resumed request")
    func helperCancelledBetweenCreateAndRecord() async throws {
        let url = try #require(Self.url)
        let (session, sessionID) = makeMockSession { _ in .stall() }
        defer { MockURLProtocol.unregister(sessionID: sessionID) }

        let result = await value(withinSeconds: 10) {
            await Task {
                try await CancellationSafeRequest.run { completion in
                    let task = session.dataTask(with: URLRequest(url: url), completionHandler: completion)
                    // The task exists but is neither resumed nor recorded yet.
                    cancelCurrentTask()
                    return task
                }
            }.result
        }
        let failure = try #require(result, "the request cancelled before it was recorded never finished").error
        #expect(isCancellation(failure))
    }

    @Test("a cancelled client request fails with the client's error, once", arguments: ["get", "upload"])
    func clientCancelledInFlight(kind: String) async throws {
        let (session, sessionID) = makeMockSession { _ in .stall() }
        defer { MockURLProtocol.unregister(sessionID: sessionID) }
        let client = GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .immediate)
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try Data("payload".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let task = Task {
            if kind == "get" {
                return try await client.getRaw("/anything")
            }
            return try await client.uploadFile(path: "/anything", fileURL: file, contentType: "application/octet-stream")
        }
        try await waitForRequest(on: sessionID)
        task.cancel()
        let result = await value(withinSeconds: 10) { await task.result }
        let failure = try #require(result, "the cancelled request never finished").error
        switch failure as? GoogleAPIError {
        case .apiError(let status, _): #expect(kind == "get" && status == 0)
        case .uploadFailed: #expect(kind == "upload")
        default: Issue.record("unexpected error: \(String(describing: failure))")
        }
        // A cancelled request is not retried, even though a status of zero is transient.
        #expect(MockURLProtocol.requests(for: sessionID).count == 1)
    }

    @Test("a cancelled download stops, throws, and leaves no file", arguments: [false, true])
    func downloadCancelled(beforeStart: Bool) async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (session, sessionID) = makeMockSession { _ in .stall() }
        defer { MockURLProtocol.unregister(sessionID: sessionID) }
        let client = GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .none)
        let target = directory.appendingPathComponent("app.apk").path

        let task = Task {
            if beforeStart {
                cancelCurrentTask()
            }
            return try await client.downloadGeneratedApk(
                packageName: "com.example.app", versionCode: 7, downloadId: "d1", to: target)
        }
        if !beforeStart {
            try await waitForRequest(on: sessionID)
            task.cancel()
        }
        let result = await value(withinSeconds: 10) { await task.result }
        let failure = try #require(result, "the cancelled download never finished").error
        #expect(failure is GoogleAPIError)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test("a download that completes before its continuation is stored still resumes it")
    func downloadCompletesBeforeStart() async throws {
        let url = try #require(Self.url)
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        #expect(FileManager.default.createFile(atPath: file.path, contents: nil))
        defer { try? FileManager.default.removeItem(at: file) }
        let delegate = MediaDownloadDelegate(
            original: url, handle: try FileHandle(forWritingTo: file), maxBytes: 16, path: "/resource")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: url)

        delegate.urlSession(session, task: task, didCompleteWithError: URLError(.cancelled))
        let result = await value(withinSeconds: 10) { () async -> Result<MediaTransfer, any Error> in
            do {
                return .success(try await withCheckedThrowingContinuation { delegate.start($0) })
            } catch {
                return .failure(error)
            }
        }
        let failure = try #require(result, "the continuation was never resumed").error
        #expect(failure is GoogleAPIError)
    }
}

extension Result where Failure == any Error {
    /// The outcome of `body`.
    fileprivate init(catching body: () async throws -> Success) async {
        do {
            self = .success(try await body())
        } catch {
            self = .failure(error)
        }
    }
}

extension Result {
    /// The error of a failed result, or `nil`.
    fileprivate var error: Failure? {
        guard case .failure(let error) = self else { return nil }
        return error
    }
}
