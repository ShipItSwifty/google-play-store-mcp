import Foundation
import GoogleAuthKit
import Logging
import MCP
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1
@preconcurrency import NIOPosix
import Synchronization

/// The loopback Streamable HTTP listener behind `--http`.
struct LocalHTTP: Sendable {
    /// The most bytes of request body the listener buffers before answering 413.
    static let maximumBodyBytes = 4 * 1024 * 1024

    let port: Int

    /// How long a client has to deliver a complete request, counted from when it connects.
    ///
    /// The deadline ends when the request has arrived, so a tool call that runs for minutes is
    /// never cut short; it only stops a connection that opens and then says nothing, or trickles.
    var requestTimeout: TimeAmount = .seconds(30)

    /// How many connections the listener holds open at once; further ones are closed on arrival.
    var maximumConnections = 64

    private let authorization: String

    init(environment: [String: String]) throws {
        guard let token = environment["GOOGLE_PLAY_HTTP_TOKEN"], token.utf8.count >= 32,
            token.utf8.allSatisfy({ (33...126).contains($0) })
        else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Set GOOGLE_PLAY_HTTP_TOKEN to at least 32 random printable ASCII characters without spaces.")
        }
        guard let port = Int(environment["GOOGLE_PLAY_HTTP_PORT"] ?? "8765"), (1...65535).contains(port) else {
            throw GoogleAPIError.invalidConfiguration(reason: "GOOGLE_PLAY_HTTP_PORT must be in 1...65535.")
        }
        self.port = port
        authorization = "Bearer " + token
    }

    func rejection(for request: HTTPRequestHead) -> Int? {
        guard request.uri == "/mcp" else { return 404 }
        guard request.method == .POST else { return 405 }
        guard request.headers["host"] == ["127.0.0.1:\(port)"], request.headers["origin"].isEmpty else { return 403 }
        let credentials = request.headers["authorization"]
        guard credentials.count == 1, let supplied = credentials.first, supplied.utf8.count == authorization.utf8.count,
            zip(supplied.utf8, authorization.utf8).reduce(UInt8.zero, { $0 | ($1.0 ^ $1.1) }) == 0
        else { return 401 }
        guard request.headers["mcp-protocol-version"] == ["2026-07-28"] else { return 400 }
        return nil
    }

    static func serve(server: Server, configuration: LocalHTTP, logger: Logger) async throws {
        let listener = try await listen(server: server, configuration: configuration)
        logger.info("google-play-store-mcp listening on http://127.0.0.1:\(configuration.port)/mcp")
        do {
            try await listener.closeFuture.get()
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    /// Starts the server on a stateless transport and binds the loopback listener.
    ///
    /// Stops the server again when the port cannot be bound, so a failed start leaves nothing
    /// running. The caller owns the returned channel and the server's lifetime after a success.
    ///
    /// - Parameters:
    ///   - server: The MCP server to serve.
    ///   - configuration: The validated listener settings.
    ///   - limiter: Counts open connections; by default one allowing the configuration's
    ///     `maximumConnections`. Tests pass their own to wait for the host to admit or release
    ///     a connection.
    static func listen(
        server: Server, configuration: LocalHTTP, limiter: ConnectionLimiter? = nil
    ) async throws -> Channel {
        let transport = StatelessHTTPServerTransport()
        let limiter = limiter ?? ConnectionLimiter(maximum: configuration.maximumConnections)
        try await server.start(transport: transport)
        do {
            return try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { channel in
                    guard limiter.acquire() else {
                        return channel.eventLoop.makeFailedFuture(ConnectionLimitReached())
                    }
                    channel.closeFuture.whenComplete { _ in limiter.release() }
                    // Pipelining assistance stops reading the socket while a response is pending, so a
                    // client that hangs up mid-call would go unnoticed and its tool call would run on.
                    // Every connection serves one request and closes, so nothing needs the assistance.
                    return channel.pipeline.configureHTTPServerPipeline(withPipeliningAssistance: false).flatMap {
                        channel.pipeline.addHandler(HTTPConnection(configuration: configuration, transport: transport))
                    }
                }.bind(host: "127.0.0.1", port: configuration.port).get()
        } catch {
            await server.stop()
            throw error
        }
    }
}

struct ConnectionLimitReached: Error {}

/// Counts open connections so the listener can refuse the ones past its limit.
final class ConnectionLimiter: Sendable {
    private let count = Mutex(0)
    private let maximum: Int

    /// The connections admitted and not yet closed.
    var open: Int { count.withLock { $0 } }

    init(maximum: Int) {
        self.maximum = maximum
    }

    func acquire() -> Bool {
        count.withLock { count in
            guard count < maximum else { return false }
            count += 1
            return true
        }
    }

    func release() {
        count.withLock { $0 -= 1 }
    }
}

/// A request body that refuses to grow past ``LocalHTTP/maximumBodyBytes``.
struct BoundedBody {
    private(set) var data = Data()

    /// Appends `chunk`, or returns `false` and keeps what it had when that would pass the limit.
    mutating func append(_ chunk: some Collection<UInt8>) -> Bool {
        guard chunk.count <= LocalHTTP.maximumBodyBytes - data.count else { return false }
        data.append(contentsOf: chunk)
        return true
    }
}

private final class HTTPConnection: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let configuration: LocalHTTP
    private let transport: StatelessHTTPServerTransport
    private var head: HTTPRequestHead?
    private var body = BoundedBody()
    private var work: Task<Void, Never>?
    private var deadline: Scheduled<Void>?

    init(configuration: LocalHTTP, transport: StatelessHTTPServerTransport) {
        self.configuration = configuration
        self.transport = transport
    }

    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        deadline = context.eventLoop.scheduleTask(in: configuration.requestTimeout) {
            channel.close(promise: nil)
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard work == nil else { return }
        switch unwrapInboundIn(data) {
        case .head(let head):
            if let status = configuration.rejection(for: head) {
                deadline?.cancel()
                respond(on: context.channel, status: status)
                return
            }
            self.head = head
        case .body(let chunk):
            guard body.append(chunk.readableBytesView) else {
                deadline?.cancel()
                respond(on: context.channel, status: 413)
                return
            }
        case .end:
            guard let head else { return }
            deadline?.cancel()
            let request = HTTPRequest(method: "POST", headerFields: Array(head.headers), body: body.data, path: head.uri)
            let channel = context.channel
            work = Task { [transport] in
                let response = await transport.handleRequest(request)
                await Self.send(response, on: channel)
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        deadline?.cancel()
        work?.cancel()
        context.fireChannelInactive()
    }

    private func respond(on channel: Channel, status: Int) {
        work = Task {
            await Self.send(.error(statusCode: status, .invalidRequest("Request rejected")), on: channel)
        }
    }

    private static func send(_ response: HTTPResponse, on channel: Channel) async {
        var headers = HTTPHeaders(response.headers.map { ($0.key, $0.value) })
        headers.replaceOrAdd(name: "Connection", value: "close")
        headers.replaceOrAdd(name: "Cache-Control", value: "no-store")
        let head = HTTPResponseHead(version: .http1_1, status: .init(statusCode: response.statusCode), headers: headers)
        do {
            try await channel.writeAndFlush(HTTPServerResponsePart.head(head))
            switch response.body {
            case .empty: break
            case .data(let data):
                try await channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: data))))
            case .stream(let events):
                for try await event in events {
                    try await channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: event))))
                }
            }
            try await channel.writeAndFlush(HTTPServerResponsePart.end(nil))
        } catch {
            try? await channel.close()
            return
        }
        try? await channel.close()
    }
}
