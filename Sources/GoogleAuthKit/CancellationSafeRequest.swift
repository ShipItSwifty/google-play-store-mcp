import Dispatch
import Foundation
import Synchronization

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Runs a `URLSession` request so that cancelling the awaiting task cannot deadlock.
///
/// swift-corelibs-foundation's async `URLSession` methods install a cancellation handler that
/// calls `URLSessionTask.cancel()`, which waits synchronously on the session's work queue. The
/// Swift runtime runs cancellation handlers while holding the task's status lock, and the work
/// queue resumes the same task's continuation, which needs that lock. A task cancelled while its
/// response is being delivered (an `async let` sibling of a request that threw, a task group
/// child, a cancelled tool call) therefore hangs both threads.
///
/// `run(_:)` instead creates the task with a completion handler, resumes the continuation from
/// that handler only, and hands `cancel()` to a Dispatch queue so it never runs under the lock.
/// On swift-corelibs-foundation every request in this package goes through it, via
/// `URLSession.cancellationSafeData(for:)` and `URLSession.cancellationSafeUpload(for:fromFile:)`.
///
/// It does not make a session with a concurrent delegate queue safe there: such a session can
/// complete a task twice when it is cancelled as it completes, and swift-corelibs-foundation 6.3
/// then traps on its own, whatever the completion handler does. Use a serial delegate queue.
package enum CancellationSafeRequest {

    /// The completion handler a `URLSession` task factory receives.
    package typealias Completion = @Sendable (Data?, URLResponse?, (any Error)?) -> Void

    /// Creates a task with `makeTask`, resumes it, and returns its body and response.
    ///
    /// The continuation is resumed exactly once, from the task's first completion, except when
    /// the awaiting task is already cancelled before any task is created: then no request is sent
    /// and `URLError(.cancelled)` is thrown. A later completion is dropped, so the continuation is
    /// never resumed twice. A session whose delegate queue runs operations concurrently can
    /// deliver one when a task is cancelled as it completes, and on swift-corelibs-foundation 6.3
    /// Foundation then traps on its own (its task registry no longer holds the task), so dropping
    /// it does not make such a session safe there: a session used on Linux needs a serial delegate
    /// queue. The task is resumed before it is recorded, so a cancellation can never reach
    /// it before `resume()`; one that arrives while the request runs cancels the `URLSessionTask`
    /// off the runtime's lock, and the request then completes with `URLError(.cancelled)` (or with
    /// its response, if that was already on its way). A cancellation after completion does
    /// nothing.
    ///
    /// - Parameter makeTask: Creates, without resuming, the task for the request, passing the
    ///   given completion handler to `URLSession`. Called at most once.
    /// - Returns: The response body (empty when the session reports none) and the response.
    package static func run(_ makeTask: (@escaping Completion) -> URLSessionTask) async throws -> (Data, URLResponse) {
        let state = RequestState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !state.isCancelled else {
                    continuation.resume(throwing: URLError(.cancelled))
                    return
                }
                let task = makeTask { data, response, error in
                    guard state.finish() else {
                        return
                    }
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let response {
                        continuation.resume(returning: (data ?? Data(), response))
                    } else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                    }
                }
                // Resume first, then record: once recorded, the cancellation handler can take the
                // task and cancel it, and a task cancelled before it is resumed may never complete.
                task.resume()
                if !state.attach(task) {
                    cancel(task)
                }
            }
        } onCancel: {
            if let task = state.cancel() {
                cancel(task)
            }
        }
    }

    /// Cancels `task` on a Dispatch queue rather than on the calling thread.
    ///
    /// Use it from a `withTaskCancellationHandler` `onCancel` closure: on
    /// swift-corelibs-foundation `URLSessionTask.cancel()` waits on the session's work queue, which
    /// must not happen while the runtime holds the cancelled task's status lock.
    ///
    /// - Parameter task: The task to cancel. Cancelling a finished task does nothing.
    package static func cancel(_ task: URLSessionTask) {
        DispatchQueue.global().async {
            task.cancel()
        }
    }
}

/// Where one `CancellationSafeRequest.run(_:)` call is, shared by its body, its completion
/// handler, and its cancellation handler.
private final class RequestState: Sendable {
    private enum Phase {
        /// No `URLSessionTask` is attached yet and nothing has been cancelled.
        case waiting
        /// The task is attached and has not completed.
        case running(URLSessionTask)
        /// The awaiting task was cancelled before the request completed.
        case cancelled
        /// The completion handler ran.
        case finished
    }

    private let phase = Mutex(Phase.waiting)

    /// Whether the awaiting task was cancelled before a request was sent.
    var isCancelled: Bool {
        phase.withLock { phase in
            if case .cancelled = phase { return true }
            return false
        }
    }

    /// Records the task, which the caller has already resumed. Returns `false` when the awaiting
    /// task was cancelled in the meantime, so the caller cancels the task itself. A task that has
    /// already completed is not recorded, and returns `true`: there is nothing left to cancel.
    func attach(_ task: URLSessionTask) -> Bool {
        phase.withLock { phase in
            switch phase {
            case .waiting:
                phase = .running(task)
                return true
            case .cancelled:
                return false
            case .running, .finished:
                return true
            }
        }
    }

    /// Marks the request complete, releasing the task so a later cancellation finds nothing.
    ///
    /// - Returns: `true` for the first completion only. A session whose delegate queue runs
    ///   operations concurrently can complete a task twice, and only the first may resume the
    ///   continuation. On swift-corelibs-foundation 6.3 Foundation itself still traps in that
    ///   case, so this guards the continuation, not the process.
    func finish() -> Bool {
        phase.withLock { phase in
            if case .finished = phase { return false }
            phase = .finished
            return true
        }
    }

    /// Marks the request cancelled and returns the running task to cancel, if there is one.
    func cancel() -> URLSessionTask? {
        phase.withLock { phase in
            switch phase {
            case .waiting:
                phase = .cancelled
                return nil
            case .running(let task):
                phase = .cancelled
                return task
            case .cancelled, .finished:
                return nil
            }
        }
    }
}

extension URLSession {

    /// Loads `request` and returns its body and response, safe to cancel on every platform.
    ///
    /// On swift-corelibs-foundation this goes through `CancellationSafeRequest.run(_:)`, and the
    /// session's delegate queue must be serial; elsewhere it is Foundation's own `data(for:)`,
    /// whose cancellation does not block.
    ///
    /// - Parameter request: The request to send.
    /// - Returns: The response body and the response.
    package func cancellationSafeData(for request: URLRequest) async throws -> (Data, URLResponse) {
        #if canImport(FoundationNetworking)
        try await CancellationSafeRequest.run { completion in
            dataTask(with: request, completionHandler: completion)
        }
        #else
        try await data(for: request)
        #endif
    }

    /// Uploads the file at `fileURL` as the body of `request`, safe to cancel on every platform.
    ///
    /// On swift-corelibs-foundation this goes through `CancellationSafeRequest.run(_:)`, and the
    /// session's delegate queue must be serial; elsewhere it is Foundation's own
    /// `upload(for:fromFile:)`.
    ///
    /// - Parameters:
    ///   - request: The request to send; its body is the file.
    ///   - fileURL: The file streamed as the body.
    /// - Returns: The response body and the response.
    package func cancellationSafeUpload(for request: URLRequest, fromFile fileURL: URL) async throws -> (Data, URLResponse) {
        #if canImport(FoundationNetworking)
        try await CancellationSafeRequest.run { completion in
            uploadTask(with: request, fromFile: fileURL, completionHandler: completion)
        }
        #else
        try await upload(for: request, fromFile: fileURL)
        #endif
    }
}
