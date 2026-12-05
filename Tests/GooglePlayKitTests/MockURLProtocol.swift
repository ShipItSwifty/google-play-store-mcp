import Dispatch
import Foundation
import GooglePlayKit
import Synchronization

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A canned HTTP response for ``MockURLProtocol``.
struct MockHTTPResponse: Sendable {
    let statusCode: Int
    let body: Data
    var transportError: URLError? = nil
    var headers: [String: String] = [:]
    /// When set, the request is answered with a `302` to this URL instead of `statusCode`/`body`.
    var redirect: URL? = nil
    /// When set, the request is never answered: it ends only when its task is cancelled.
    var stalls = false
    /// When set, the answer is sent this many seconds after the request arrives, unless the task
    /// is cancelled first; ``MockURLProtocol/cancelledRequests(for:)`` then lists it.
    var answerAfter: TimeInterval? = nil

    static func json(_ json: String, statusCode: Int = 200) -> MockHTTPResponse {
        MockHTTPResponse(statusCode: statusCode, body: Data(json.utf8))
    }

    static func failure() -> MockHTTPResponse {
        MockHTTPResponse(statusCode: 0, body: Data(), transportError: URLError(.timedOut))
    }

    /// A request that stays in flight until cancelled.
    static func stall() -> MockHTTPResponse {
        MockHTTPResponse(statusCode: 0, body: Data(), stalls: true)
    }

    static func empty(statusCode: Int = 204) -> MockHTTPResponse {
        MockHTTPResponse(statusCode: statusCode, body: Data())
    }

    static func error(statusCode: Int, body: String = "") -> MockHTTPResponse {
        MockHTTPResponse(statusCode: statusCode, body: Data(body.utf8))
    }
}

/// One recorded request, so a test can assert on method and path as well as the response.
struct RecordedRequest: Sendable {
    let method: String
    /// The path with percent-escapes decoded, as `URL.path` gives it.
    let path: String
    let query: String?
    let body: Data?
    /// The path exactly as sent, percent-escapes intact, for asserting on encoding.
    var encodedPath: String = ""
    var contentType: String? = nil
    var host: String? = nil
    /// The `Authorization` header as sent.
    var authorization: String? = nil
}

/// A `URLProtocol` that answers requests from a per-session handler.
///
/// Handlers are keyed by a session id carried in a request header. On Linux,
/// `httpAdditionalHeaders` is not reliably visible to the protocol, so a request can arrive with
/// no session id at all; the most recently registered session is used as the fallback. A request
/// whose session id names a session no longer registered fails instead. That
/// fallback is only sound while one session is live at a time, which is why every suite using
/// this type is `.serialized` and CI runs `swift test --no-parallel`.
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> MockHTTPResponse

    private static let state = Mutex<State>(State())

    private struct State {
        var handlers: [String: Handler] = [:]
        var recorded: [String: [RecordedRequest]] = [:]
        var cancelled: [String: [RecordedRequest]] = [:]
        var latestSessionID: String?
    }

    static let sessionHeader = "X-Mock-Session-ID"

    static func register(sessionID: String, handler: @escaping Handler) {
        state.withLock {
            $0.handlers[sessionID] = handler
            $0.recorded[sessionID] = []
            $0.latestSessionID = sessionID
        }
    }

    static func requests(for sessionID: String) -> [RecordedRequest] {
        state.withLock { $0.recorded[sessionID] ?? [] }
    }

    /// The requests whose task was cancelled before the mock answered them, in order.
    static func cancelledRequests(for sessionID: String) -> [RecordedRequest] {
        state.withLock { $0.cancelled[sessionID] ?? [] }
    }

    static func unregister(sessionID: String) {
        state.withLock {
            $0.handlers.removeValue(forKey: sessionID)
            $0.recorded.removeValue(forKey: sessionID)
            $0.cancelled.removeValue(forKey: sessionID)
            if $0.latestSessionID == sessionID { $0.latestSessionID = nil }
        }
    }

    /// Whether this request has been answered or stopped, and what it recorded, so a delayed
    /// answer and a cancellation can tell which came first.
    private struct Progress {
        var ended = false
        var sessionID: String?
        var recorded: RecordedRequest?
    }

    private let progress = Mutex(Progress())

    /// Marks the request ended. Returns `false` when it already was.
    private func end() -> Bool {
        progress.withLock { progress in
            defer { progress.ended = true }
            return !progress.ended
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let header = request.value(forHTTPHeaderField: Self.sessionHeader)
        let resolved: (id: String, handler: Handler)? = Self.state.withLock { state in
            if let header {
                // A request from a session that has been unregistered (a stalled request a
                // finished test left behind) must not be recorded against the next test's session.
                return state.handlers[header].map { (header, $0) }
            }
            guard let latest = state.latestSessionID, let handler = state.handlers[latest] else { return nil }
            return (latest, handler)
        }
        guard let (sessionID, handler) = resolved else {
            client?.urlProtocol(
                self,
                didFailWithError: NSError(
                    domain: "MockURLProtocol", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "No handler registered for this session"]))
            return
        }

        // `httpBody` is nil once URLSession has turned the request into a stream, so read the
        // stream back when that happens — otherwise body assertions silently see nothing.
        let body =
            request.httpBody
            ?? request.httpBodyStream.map { stream in
                stream.open()
                defer { stream.close() }
                var data = Data()
                let bufferSize = 4096
                let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
                defer { buffer.deallocate() }
                while stream.hasBytesAvailable {
                    let read = stream.read(buffer, maxLength: bufferSize)
                    if read <= 0 { break }
                    data.append(buffer, count: read)
                }
                return data
            }

        let recorded = RecordedRequest(
            method: request.httpMethod ?? "GET",
            path: request.url?.path ?? "",
            query: request.url?.query,
            body: body,
            encodedPath: request.url.flatMap {
                URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath
            } ?? "",
            contentType: request.value(forHTTPHeaderField: "Content-Type"),
            host: request.url?.host,
            authorization: request.value(forHTTPHeaderField: "Authorization")
        )
        Self.state.withLock { $0.recorded[sessionID, default: []].append(recorded) }
        progress.withLock {
            $0.sessionID = sessionID
            $0.recorded = recorded
        }

        let mock = handler(request)
        if mock.stalls {
            return
        }
        if let delay = mock.answerAfter {
            let loader = DelayedLoader(instance: self)
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                guard loader.instance.end() else { return }
                loader.instance.answer(mock)
            }
            return
        }
        _ = end()
        answer(mock)
    }

    /// Sends `mock` to the client.
    private func answer(_ mock: MockHTTPResponse) {
        if let error = mock.transportError {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        if let target = mock.redirect {
            let redirect = HTTPURLResponse(
                url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
            var next = request
            next.url = target
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: redirect)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: mock.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"].merging(mock.headers) { _, new in new }
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: mock.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        guard end() else { return }
        let (sessionID, recorded) = progress.withLock { ($0.sessionID, $0.recorded) }
        if let sessionID, let recorded {
            Self.state.withLock { $0.cancelled[sessionID, default: []].append(recorded) }
        }
    }
}

/// Creates a `URLSession` whose requests are answered by `handler`, plus the session id needed
/// to read back the requests it recorded.
func makeMockSession(
    handler: @escaping MockURLProtocol.Handler
) -> (session: URLSession, sessionID: String) {
    let sessionID = UUID().uuidString
    MockURLProtocol.register(sessionID: sessionID, handler: handler)

    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [MockURLProtocol.self]
    configuration.httpAdditionalHeaders = [MockURLProtocol.sessionHeader: sessionID]
    return (URLSession(configuration: configuration), sessionID)
}

extension GooglePlayRetryPolicy {
    /// The default attempt count with no waiting, so retry paths run without slowing the suite.
    static let immediate = GooglePlayRetryPolicy(maxAttempts: 3, baseDelay: .zero, maxDelay: .zero)
}

/// Carries a ``MockURLProtocol`` into a `@Sendable` closure. swift-corelibs-foundation marks
/// `URLProtocol` unavailable for `Sendable`, so the class's own `@unchecked Sendable` does not
/// apply there; the instance guards its state with locks either way.
private struct DelayedLoader: @unchecked Sendable {
    let instance: MockURLProtocol
}
