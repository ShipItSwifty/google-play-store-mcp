import Foundation
import GoogleAuthKit
import MCP
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1
@preconcurrency import NIOPosix

struct LocalHTTP: Sendable {
    let port: Int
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

    static func serve(server: Server, environment: [String: String]) async throws {
        let configuration = try LocalHTTP(environment: environment)
        let transport = StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        do {
            let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .childChannelInitializer { channel in
                    channel.pipeline.configureHTTPServerPipeline().flatMap {
                        channel.pipeline.addHandler(HTTPConnection(configuration: configuration, transport: transport))
                    }
                }.bind(host: "127.0.0.1", port: configuration.port).get()
            try await listener.closeFuture.get()
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }
}

private final class HTTPConnection: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let configuration: LocalHTTP
    private let transport: StatelessHTTPServerTransport
    private var head: HTTPRequestHead?
    private var body = Data()
    private var work: Task<Void, Never>?

    init(configuration: LocalHTTP, transport: StatelessHTTPServerTransport) {
        self.configuration = configuration
        self.transport = transport
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard work == nil else { return }
        switch unwrapInboundIn(data) {
        case .head(let head):
            if let status = configuration.rejection(for: head) {
                respond(on: context.channel, status: status)
                return
            }
            self.head = head
        case .body(let chunk):
            guard chunk.readableBytes <= 4 * 1024 * 1024 - body.count else {
                respond(on: context.channel, status: 413)
                return
            }
            body.append(contentsOf: chunk.readableBytesView)
        case .end:
            guard let head else { return }
            let request = HTTPRequest(method: "POST", headerFields: Array(head.headers), body: body, path: head.uri)
            let channel = context.channel
            work = Task { [transport] in
                let response = await transport.handleRequest(request)
                await Self.send(response, on: channel)
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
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
