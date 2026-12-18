import Foundation
import GoogleAuthKit
import GooglePlayKit
import MCP
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1
@preconcurrency import NIOPosix
import Synchronization
import Testing

@testable import GooglePlayMCPServer

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let token = String(repeating: "t", count: 40)

private func configuration(port: Int = 8765) throws -> LocalHTTP {
    try LocalHTTP(environment: ["GOOGLE_PLAY_HTTP_TOKEN": token, "GOOGLE_PLAY_HTTP_PORT": String(port)])
}

private func head(
    method: HTTPMethod = .POST,
    uri: String = "/mcp",
    port: Int = 8765,
    overriding overrides: [(String, String?)] = []
) -> HTTPRequestHead {
    var headers = HTTPHeaders([
        ("Host", "127.0.0.1:\(port)"),
        ("Authorization", "Bearer " + token),
        ("MCP-Protocol-Version", "2026-07-28"),
    ])
    for (name, value) in overrides {
        headers.remove(name: name)
        if let value { headers.add(name: name, value: value) }
    }
    return HTTPRequestHead(version: .http1_1, method: method, uri: uri, headers: headers)
}

private func freePort() async throws -> Int {
    let probe = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .bind(host: "127.0.0.1", port: 0).get()
    let port = try #require(probe.localAddress?.port)
    try await probe.close()
    return port
}

private let toolsListBody = Data(
    #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
        .utf8)

private func post(
    port: Int,
    headers overrides: [String: String?] = [:],
    body: Data = toolsListBody
) async throws -> (status: Int, body: Data) {
    var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/mcp")))
    request.httpMethod = "POST"
    request.httpBody = body
    let headers: [String: String] = [
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
        "MCP-Protocol-Version": "2026-07-28",
        "Mcp-Method": "tools/list",
        "Authorization": "Bearer " + token,
    ]
    for (name, value) in headers.merging(overrides.compactMapValues { $0 }, uniquingKeysWith: { $1 }) {
        request.setValue(value, forHTTPHeaderField: name)
    }
    for (name, value) in overrides where value == nil {
        request.setValue(nil, forHTTPHeaderField: name)
    }
    let (data, response) = try await URLSession(configuration: .ephemeral).cancellationSafeData(for: request)
    return (try #require(response as? HTTPURLResponse).statusCode, data)
}

/// A `URLProtocol` that accepts every request and never answers it, so a tool call stays in
/// flight until something cancels it. `stopLoading` is how URLSession reports that cancellation.
private final class HangingURLProtocol: URLProtocol, @unchecked Sendable {
    static let started = Atomic<Int>(0)
    static let stopped = Atomic<Int>(0)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.started.add(1, ordering: .sequentiallyConsistent)
    }

    override func stopLoading() {
        Self.stopped.add(1, ordering: .sequentiallyConsistent)
    }
}

private func hangingClientProvider() -> PlayTools.ClientProvider {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [HangingURLProtocol.self]
    let session = URLSession(configuration: configuration)
    return {
        GooglePlayClient(
            tokenProvider: { "test-token" }, session: session,
            retryPolicy: GooglePlayRetryPolicy(maxAttempts: 3, baseDelay: .zero, maxDelay: .zero))
    }
}

private func sendToolCall(on channel: Channel, port: Int) async throws {
    let body =
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"play_list_tracks","arguments":{"packageName":"com.example.app"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
    let headers = [
        "POST /mcp HTTP/1.1",
        "Host: 127.0.0.1:\(port)",
        "Authorization: Bearer \(token)",
        "MCP-Protocol-Version: 2026-07-28",
        "Mcp-Method: tools/call",
        "Mcp-Name: play_list_tracks",
        "Content-Type: application/json",
        "Accept: application/json, text/event-stream",
        "Content-Length: \(body.utf8.count)",
    ]
    let request = headers.joined(separator: "\r\n") + "\r\n\r\n" + body
    try await channel.writeAndFlush(ByteBuffer(string: request))
}

private func eventually(timeout: Duration = .seconds(15), _ condition: @Sendable () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

private func withLoopbackServer(
    port requestedPort: Int? = nil,
    requestTimeout: TimeAmount? = nil,
    limiter: ConnectionLimiter? = nil,
    clientProvider: PlayTools.ClientProvider? = nil,
    _ operation: @Sendable (Int) async throws -> Void
) async throws {
    let port: Int
    if let requestedPort {
        port = requestedPort
    } else {
        port = try await freePort()
    }
    let server = try await GooglePlayMCP.makeServer(
        writesEnabled: false, clientProvider: clientProvider ?? stubClientProvider { _ in (200, "{}") })
    var settings = try configuration(port: port)
    if let requestTimeout { settings.requestTimeout = requestTimeout }
    let listener = try await LocalHTTP.listen(server: server, configuration: settings, limiter: limiter)
    do {
        try await operation(port)
    } catch {
        try? await listener.close()
        await server.stop()
        throw error
    }
    try? await listener.close()
    await server.stop()
}

private func connect(to port: Int) async throws -> Channel {
    try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .connect(host: "127.0.0.1", port: port).get()
}

private let refusalCases: [(HTTPRequestHead, Int)] = [
    (head(uri: "/"), 404),
    (head(uri: "/mcp/server-card"), 404),
    (head(uri: "/mcp?x=1"), 404),
    (head(method: .GET), 405),
    (head(method: .DELETE), 405),
    (head(overriding: [("Host", "localhost:8765")]), 403),
    (head(overriding: [("Host", "127.0.0.1:9999")]), 403),
    (head(overriding: [("Host", "127.0.0.1")]), 403),
    (head(overriding: [("Host", nil)]), 403),
    (head(overriding: [("Origin", "http://127.0.0.1:8765")]), 403),
    (head(overriding: [("Origin", "https://example.test")]), 403),
    (head(overriding: [("Authorization", nil)]), 401),
    (head(overriding: [("Authorization", "Bearer " + String(repeating: "x", count: 40))]), 401),
    (head(overriding: [("Authorization", "Bearer " + String(repeating: "t", count: 39))]), 401),
    (head(overriding: [("Authorization", "Bearer " + String(repeating: "t", count: 41))]), 401),
    (head(overriding: [("Authorization", token)]), 401),
    (head(overriding: [("Authorization", "bearer " + token)]), 401),
    (head(overriding: [("MCP-Protocol-Version", nil)]), 400),
    (head(overriding: [("MCP-Protocol-Version", "2025-11-25")]), 400),
]

@Suite("Loopback HTTP transport", .serialized)
struct LocalHTTPTests {
    @Test("A well-formed request passes every check")
    func accepted() throws {
        #expect(try configuration().rejection(for: head()) == nil)
    }

    @Test(
        "A request is refused with the status of the first check it fails",
        arguments: refusalCases)
    func rejected(request: HTTPRequestHead, status: Int) throws {
        #expect(try configuration().rejection(for: request) == status)
    }

    @Test("Two Authorization headers are refused even when one is correct")
    func duplicateAuthorization() throws {
        var request = head()
        request.headers.add(name: "Authorization", value: "Bearer " + token)
        #expect(try configuration().rejection(for: request) == 401)
    }

    @Test("A path or method failure is reported before credentials are looked at")
    func checkOrder() throws {
        #expect(try configuration().rejection(for: head(method: .GET, overriding: [("Authorization", nil)])) == 405)
        #expect(try configuration().rejection(for: head(uri: "/x", overriding: [("Host", "evil.test")])) == 404)
        #expect(try configuration().rejection(for: head(overriding: [("Host", "evil.test"), ("Authorization", nil)])) == 403)
    }

    @Test("An authenticated request is served the tool catalog over a real loopback socket")
    func listsTools() async throws {
        try await withLoopbackServer { port in
            let (status, body) = try await post(port: port)
            #expect(status == 200)
            let result = try #require(try JSONDecoder().decode(Value.self, from: body).objectValue?["result"]?.objectValue)
            let names = Set(try #require(result["tools"]?.arrayValue).compactMap { $0.objectValue?["name"]?.stringValue })
            #expect(names.contains("play_release_overview"))
            #expect(!names.contains("play_manage_order"))
        }
    }

    @Test("The listener refuses a bad token and never reaches the server")
    func refusesBadToken() async throws {
        try await withLoopbackServer { port in
            let wrong = try await post(port: port, headers: ["Authorization": "Bearer " + String(repeating: "x", count: 40)])
            #expect(wrong.status == 401)
            let missing = try await post(port: port, headers: ["Authorization": nil])
            #expect(missing.status == 401)
            #expect(!String(decoding: wrong.body, as: UTF8.self).contains("tools"))
        }
    }

    @Test("The listener answers a cross-origin browser request with 403")
    func refusesBrowserOrigin() async throws {
        try await withLoopbackServer { port in
            let result = try await post(port: port, headers: ["Origin": "https://example.test"])
            #expect(result.status == 403)
        }
    }

    @Test("The listener refuses a handshake-era client, which this endpoint does not serve")
    func refusesHandshakeEra() async throws {
        try await withLoopbackServer { port in
            let result = try await post(port: port, headers: ["MCP-Protocol-Version": "2025-11-25"])
            #expect(result.status == 400)
        }
    }

    @Test("A malformed JSON body is answered with an error, not a hang or a crash")
    func malformedBody() async throws {
        try await withLoopbackServer { port in
            let result = try await post(port: port, body: Data("{not json".utf8))
            #expect((400..<500).contains(result.status))
        }
    }

    @Test("Binding a port that is already taken fails and stops the server it started")
    func portInUse() async throws {
        let port = try await freePort()
        let holder = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: port).get()
        defer { Task { try? await holder.close() } }
        let server = try await GooglePlayMCP.makeServer(
            writesEnabled: false, clientProvider: stubClientProvider { _ in (200, "{}") })
        await #expect(throws: (any Error).self) {
            _ = try await LocalHTTP.listen(server: server, configuration: configuration(port: port))
        }
    }

    @Test("A body is accepted up to the limit and refused one byte past it")
    func bodyLimit() {
        var body = BoundedBody()
        let nearlyFull = body.append(Data(count: LocalHTTP.maximumBodyBytes - 1))
        let full = body.append(Data(count: 1))
        let overflow = body.append(Data(count: 1))
        #expect(nearlyFull)
        #expect(full)
        #expect(!overflow)
        #expect(body.data.count == LocalHTTP.maximumBodyBytes)
    }

    @Test("One oversized chunk is refused whole")
    func oversizedChunk() {
        var body = BoundedBody()
        let accepted = body.append(Data(count: LocalHTTP.maximumBodyBytes + 1))
        #expect(!accepted)
        #expect(body.data.isEmpty)
    }

    @Test("A connection that never sends a request is closed after the deadline", .timeLimit(.minutes(1)))
    func silentConnectionClosed() async throws {
        try await withLoopbackServer(requestTimeout: .milliseconds(200)) { port in
            let silent = try await connect(to: port)
            try await silent.closeFuture.get()
            let served = try await post(port: port)
            #expect(served.status == 200)
        }
    }

    @Test("Connections past the limit are closed on arrival, and a freed slot is reused", .timeLimit(.minutes(1)))
    func connectionLimit() async throws {
        let limiter = ConnectionLimiter(maximum: 2)
        try await withLoopbackServer(limiter: limiter) { port in
            let first = try await connect(to: port)
            let second = try await connect(to: port)
            #expect(try await eventually { limiter.open == 2 })
            let third = try await connect(to: port)
            try await third.closeFuture.get()
            #expect(first.isActive)
            #expect(second.isActive)
            #expect(limiter.open == 2)
            try await first.close()
            #expect(try await eventually { limiter.open == 1 })
            let served = try await post(port: port)
            #expect(served.status == 200)
            try await second.close()
        }
    }

    @Test("The port can be bound again right after a served request, with no wait for TIME_WAIT")
    func rebindAfterServing() async throws {
        let port = try await freePort()
        try await withLoopbackServer(port: port) { port in
            let served = try await post(port: port)
            #expect(served.status == 200)
        }
        try await withLoopbackServer(port: port) { port in
            let served = try await post(port: port)
            #expect(served.status == 200)
        }
    }

    @Test("A client that disconnects mid-call cancels the tool call", .timeLimit(.minutes(1)))
    func disconnectCancelsInFlightCall() async throws {
        let startedBefore = HangingURLProtocol.started.load(ordering: .sequentiallyConsistent)
        let stoppedBefore = HangingURLProtocol.stopped.load(ordering: .sequentiallyConsistent)
        try await withLoopbackServer(clientProvider: hangingClientProvider()) { port in
            let channel = try await connect(to: port)
            try await sendToolCall(on: channel, port: port)
            let reachedGoogle = try await eventually {
                HangingURLProtocol.started.load(ordering: .sequentiallyConsistent) > startedBefore
            }
            #expect(reachedGoogle, "the tool call never reached the Google request")
            let stillRunning = HangingURLProtocol.stopped.load(ordering: .sequentiallyConsistent) == stoppedBefore
            #expect(stillRunning, "the call ended before the client disconnected")
            try await channel.close()
            let cancelled = try await eventually {
                HangingURLProtocol.stopped.load(ordering: .sequentiallyConsistent) > stoppedBefore
            }
            #expect(cancelled, "the in-flight Google request was not cancelled after the client disconnected")
        }
    }
}
