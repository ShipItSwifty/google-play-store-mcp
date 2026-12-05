import Foundation
import GoogleAuthKit
import GooglePlayKit
import GooglePlayMCPSDK
import Testing

@testable import GooglePlayMCPServer

private enum WireTimeout: Error { case expired }

private func withinDeadline<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: .seconds(5))
            throw WireTimeout.expired
        }
        defer { group.cancelAll() }
        return try await #require(group.next())
    }
}

private let modernMeta: [String: Value] = [
    ProtocolMetadataKey.protocolVersion: .string("2026-07-28"),
    ProtocolMetadataKey.clientCapabilities: .object([:]),
]

private func requestData(_ method: String, id: Value = .int(1), params: [String: Value] = [:], modern: Bool = true) throws -> Data {
    var params = params
    if modern { params["_meta"] = params["_meta"] ?? .object(modernMeta) }
    return try JSONEncoder().encode(
        Value.object([
            "jsonrpc": .string("2.0"), "id": id, "method": .string(method), "params": .object(params),
        ]))
}

private struct WireHarness: Sendable {
    let transport: InMemoryTransport
    let responses: AsyncThrowingStream<Data, any Error>

    func call(_ method: String, params: [String: Value] = [:], modern: Bool = true) async throws -> [String: Value] {
        let data = try requestData(method, params: params, modern: modern)
        return try await withinDeadline {
            try await transport.send(data)
            var iterator = responses.makeAsyncIterator()
            let response = try await #require(iterator.next())
            return try #require(JSONDecoder().decode(Value.self, from: response).objectValue)
        }
    }
}

private func withWireServer(
    capabilities: Set<PlayTools.Capability> = [],
    _ operation: @Sendable (WireHarness, Server) async throws -> Void
) async throws {
    let pair = await InMemoryTransport.createConnectedPair()
    let server = await GooglePlayMCP.makeServer(
        capabilities: capabilities,
        clientProvider: stubClientProvider { _ in (200, #"{"reviews":[]}"#) }
    )
    try await server.start(transport: pair.server)
    try await pair.client.connect()
    let harness = WireHarness(transport: pair.client, responses: await pair.client.receive())
    do {
        try await operation(harness, server)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Suite("Modern and legacy MCP wire protocol", .serialized)
struct ModernProtocolTests {
    @Test("Cancelled handlers that return a result do not emit a late stdio response")
    func cancellationWithSwallowedError() async throws {
        try await withWireServer { wire, server in
            let started = AsyncStream<Void>.makeStream()
            let cancelled = AsyncStream<Void>.makeStream()
            await server.withMethodHandler(ContextProbe.self) { _ in
                started.continuation.yield(())
                do { try await Task.sleep(for: .seconds(30)) } catch {
                    cancelled.continuation.yield(())
                }
                return .object([:])
            }
            try await wire.transport.send(requestData(ContextProbe.name))
            try await withinDeadline {
                var iterator = started.stream.makeAsyncIterator()
                _ = try #require(await iterator.next())
            }
            try await wire.transport.send(JSONEncoder().encode(CancelledNotification.message(.init(requestId: .number(1)))))
            try await withinDeadline {
                var iterator = cancelled.stream.makeAsyncIterator()
                _ = try #require(await iterator.next())
            }
            await server.withMethodHandler(ContextProbe.self) { _ in
                try await Task.sleep(for: .milliseconds(30))
                return .object([:])
            }
            try await wire.transport.send(requestData(ContextProbe.name, id: .int(2)))
            let response = try await withinDeadline {
                var iterator = wire.responses.makeAsyncIterator()
                return try #require(await iterator.next())
            }
            #expect(try JSONDecoder().decode(Value.self, from: response).objectValue?["id"] == .int(2))
        }
    }

    @Test("Modern discovery is complete and does not select a legacy session")
    func discoveryAndLegacy() async throws {
        try await withWireServer { wire, _ in
            let discover = try await wire.call("server/discover")
            let result = try #require(discover["result"]?.objectValue)
            #expect(result["resultType"] == .string("complete"))
            #expect(result["supportedVersions"]?.arrayValue?.contains(.string("2026-07-28")) == true)
            let serverInfo = result["_meta"]?.objectValue?[ProtocolMetadataKey.serverInfo]?.objectValue
            #expect(serverInfo?["name"] == .string("google-play-store-mcp"))
            #expect(serverInfo?["title"] == .string("Google Play"))
            #expect(result["instructions"]?.stringValue?.contains("play_release_overview") == true)
            #expect(result["ttlMs"] == .int(0))
            #expect(result["cacheScope"] == .string("private"))
            #expect(result["capabilities"]?.objectValue?["tools"] != nil)
            #expect(result["capabilities"]?.objectValue?["resources"] == nil)
            #expect(result["capabilities"]?.objectValue?["prompts"] == nil)

            let initialized = try await wire.call(
                "initialize",
                params: [
                    "protocolVersion": .string("2025-11-25"), "capabilities": .object([:]),
                    "clientInfo": .object(["name": .string("legacy"), "version": .string("1")]),
                ], modern: false)
            #expect(initialized["result"]?.objectValue?["protocolVersion"] == .string("2025-11-25"))
            #expect(initialized["result"]?.objectValue?["resultType"] == nil)
            let tools = try await wire.call("tools/list", modern: false)
            #expect(tools["result"]?.objectValue?["tools"]?.arrayValue?.isEmpty == false)
            #expect(tools["result"]?.objectValue?["resultType"] == nil)
            #expect(tools["result"]?.objectValue?["ttlMs"] == nil)

            let modernTools = try await wire.call("tools/list")
            #expect(modernTools["result"]?.objectValue?["resultType"] == .string("complete"))
        }
    }

    @Test("A legacy client that advertises object-valued experimental capabilities can initialize")
    func legacyInitializationWithExperimentalObjects() async throws {
        try await withWireServer { wire, _ in
            let initialized = try await wire.call(
                "initialize",
                params: [
                    "protocolVersion": .string("2025-06-18"),
                    "capabilities": .object([
                        "experimental": .object(["codex/auth-change": .object([:])]),
                        "elicitation": .object(["form": .object([:]), "url": .object([:])]),
                    ]),
                    "clientInfo": .object(["name": .string("codex-mcp-client"), "version": .string("0.154.0")]),
                ], modern: false)
            #expect(initialized["error"] == nil)
            #expect(initialized["result"]?.objectValue?["serverInfo"]?.objectValue?["name"] == .string("google-play-store-mcp"))
        }
    }

    @Test("Lists and tool calls work without discovery or initialization")
    func inlineRequests() async throws {
        try await withWireServer { wire, _ in
            let list = try await wire.call("tools/list")
            let result = try #require(list["result"]?.objectValue)
            #expect(result["resultType"] == .string("complete"))
            #expect(result["ttlMs"] == .int(0))
            #expect(result["cacheScope"] == .string("private"))

            let tool = try await wire.call(
                "tools/call",
                params: [
                    "name": .string("play_list_reviews"),
                    "arguments": .object(["packageName": .string("com.example.app")]),
                ])
            let called = try #require(tool["result"]?.objectValue)
            #expect(called["resultType"] == .string("complete"))
            #expect(called["isError"] != .bool(true))
            #expect(called["structuredContent"]?.objectValue?["packageName"] == .string("com.example.app"))
        }
    }

    @Test("The write gate holds on the wire: a default server lists and serves read-only tools only")
    func writeGate() async throws {
        try await withWireServer { wire, _ in
            let list = try await wire.call("tools/list")
            let tools = try #require(list["result"]?.objectValue?["tools"]?.arrayValue)
            #expect(!tools.isEmpty)
            for tool in tools {
                #expect(tool.objectValue?["annotations"]?.objectValue?["readOnlyHint"] == .bool(true))
            }
            let names = tools.compactMap { $0.objectValue?["name"]?.stringValue }
            #expect(!names.contains("play_halt_rollout"))

            let refused = try await wire.call(
                "tools/call",
                params: [
                    "name": .string("play_halt_rollout"),
                    "arguments": .object(["packageName": .string("com.example.app"), "track": .string("production")]),
                ])
            let result = try #require(refused["result"]?.objectValue)
            #expect(result["isError"] == .bool(true))
            let text = result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue
            #expect(text?.contains("GOOGLE_PLAY_ENABLE_WRITES") == true)
        }
        try await withWireServer(capabilities: [.writes]) { wire, _ in
            let list = try await wire.call("tools/list")
            let names = list["result"]?.objectValue?["tools"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue }
            #expect(names?.contains("play_halt_rollout") == true)
        }
    }

    @Test(
        "The purchase write gate holds on the wire for every combination of the two switches",
        arguments: [
            ([], false), ([.writes], false), ([.purchaseWrites], false), ([.writes, .purchaseWrites], true),
        ] as [(Set<PlayTools.Capability>, Bool)])
    func purchaseWriteGate(capabilities: Set<PlayTools.Capability>, open: Bool) async throws {
        try await withWireServer(capabilities: capabilities) { wire, _ in
            let list = try await wire.call("tools/list")
            let names = list["result"]?.objectValue?["tools"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue }
            #expect(names?.contains("play_manage_order") == open)
            #expect(names?.contains("play_get_orders") == true)
            #expect(names?.contains("play_halt_rollout") == capabilities.contains(.writes))

            let response = try await wire.call(
                "tools/call",
                params: [
                    "name": .string("play_manage_order"),
                    "arguments": .object([
                        "packageName": .string("com.example.app"), "action": .string("refund"),
                        "orderId": .string("GPA.1234-5678-9012-34567"),
                    ]),
                ])
            let result = try #require(response["result"]?.objectValue)
            #expect(result["isError"] == .bool(true))
            let text = try #require(result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
            #expect(text.contains("GOOGLE_PLAY_ENABLE_WRITES") == !capabilities.contains(.writes))
            #expect(text.contains("GOOGLE_PLAY_ENABLE_PURCHASE_WRITES") == !capabilities.contains(.purchaseWrites))
            // With both switches on the call reaches the tool, which still refuses without confirm.
            #expect(text.contains("Pass confirm: true") == open)
            #expect(!text.contains("GPA.1234-5678-9012-34567"))
        }
    }

    @Test(
        "The account administration gate holds on the wire, independent of the purchase switch",
        arguments: [
            ([], false), ([.writes], false), ([.accountAdmin], false), ([.writes, .purchaseWrites], false),
            ([.writes, .accountAdmin], true), ([.writes, .purchaseWrites, .accountAdmin], true),
        ] as [(Set<PlayTools.Capability>, Bool)])
    func accountAdminGate(capabilities: Set<PlayTools.Capability>, open: Bool) async throws {
        try await withWireServer(capabilities: capabilities) { wire, _ in
            let list = try await wire.call("tools/list")
            let names = list["result"]?.objectValue?["tools"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue }
            #expect(names?.contains("play_manage_user") == open)
            #expect(names?.contains("play_manage_app_signing") == open)
            #expect(names?.contains("play_list_users") == true)

            let response = try await wire.call(
                "tools/call",
                params: [
                    "name": .string("play_manage_user"),
                    "arguments": .object([
                        "developerId": .string("1234567890123456789"), "action": .string("remove"),
                        "email": .string("user@example.com"),
                    ]),
                ])
            let result = try #require(response["result"]?.objectValue)
            #expect(result["isError"] == .bool(true))
            let text = try #require(result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
            #expect(text.contains("GOOGLE_PLAY_ENABLE_WRITES") == !capabilities.contains(.writes))
            #expect(text.contains("GOOGLE_PLAY_ENABLE_ACCOUNT_ADMIN") == !capabilities.contains(.accountAdmin))
            #expect(!text.contains("GOOGLE_PLAY_ENABLE_PURCHASE_WRITES"))
            // With both switches on the call reaches the tool, which still refuses without confirm.
            #expect(text.contains("Pass confirm: true") == open)
        }
    }

    @Test("Unsupported versions return structured protocol errors")
    func versionMismatch() async throws {
        try await withWireServer { wire, _ in
            var meta = modernMeta
            meta[ProtocolMetadataKey.protocolVersion] = .string("2099-01-01")
            let response = try await wire.call("tools/list", params: ["_meta": .object(meta)])
            let error = try #require(response["error"]?.objectValue)
            #expect(error["code"] == .int(-32_022))
            #expect(error["data"]?.objectValue?["requested"] == .string("2099-01-01"))
            #expect(error["data"]?.objectValue?["supported"]?.arrayValue?.contains(.string("2026-07-28")) == true)
        }
    }

    @Test("Missing metadata and malformed parameters are invalid params, never silent or internal errors")
    func malformedRequests() async throws {
        try await withWireServer { wire, _ in
            let malformedMetadata: [[String: Value]] = [
                [:], [ProtocolMetadataKey.protocolVersion: .string("2026-07-28")],
                [ProtocolMetadataKey.protocolVersion: .int(2), ProtocolMetadataKey.clientCapabilities: .object([:])],
            ]
            for meta in malformedMetadata {
                let response = try await wire.call("server/discover", params: ["_meta": .object(meta)])
                #expect(response["error"]?.objectValue?["code"] == .int(-32_602))
            }
            let missing = try await wire.call("tools/list", modern: false)
            #expect(missing["error"]?.objectValue?["code"] == .int(-32_602))
            // Before any handshake the error names both ways forward, not just the modern one.
            let message = try #require(missing["error"]?.objectValue?["message"]?.stringValue)
            #expect(message.contains("send initialize first"))
            #expect(message.contains("params._meta"))
            let malformed = try await wire.call("tools/call", params: ["name": .int(7)])
            #expect(malformed["error"]?.objectValue?["code"] == .int(-32_602))
            // Processing continues after errors.
            let response = try await wire.call("tools/list")
            #expect(response["result"] != nil)
        }
    }

    @Test("Removed methods cannot execute under modern semantics")
    func removedMethods() async throws {
        try await withWireServer { wire, _ in
            for method in ["initialize", "ping", "logging/setLevel", "resources/subscribe", "resources/unsubscribe"] {
                let response = try await wire.call(method)
                #expect(response["error"]?.objectValue?["code"] == .int(-32_601))
            }
        }
    }

    @Test("Per-request client capabilities remain independent on the same process")
    func independentCapabilities() async throws {
        try await withWireServer { wire, server in
            await server.withMethodHandler(ContextProbe.self) { _ in
                let metadata = try #require(Server.currentHandlerContext?.protocolMetadata)
                return .object(["hasRoots": .bool(metadata.clientCapabilities.roots != nil)])
            }
            var meta = modernMeta
            meta[ProtocolMetadataKey.clientCapabilities] = .object(["roots": .object([:])])
            let withRoots = try await wire.call(ContextProbe.name, params: ["_meta": .object(meta)])
            let withoutRoots = try await wire.call(ContextProbe.name)
            #expect(withRoots["result"]?.objectValue?["hasRoots"] == .bool(true))
            #expect(withoutRoots["result"]?.objectValue?["hasRoots"] == .bool(false))
        }
    }

    @Test("Every tool has a title and the appropriate review hints")
    func toolReviewMetadata() {
        for spec in PlayTools.allSpecs {
            #expect(spec.tool.title?.isEmpty == false)
            #expect(spec.tool.annotations.title == spec.tool.title)
            #expect(spec.tool.annotations.readOnlyHint == spec.isReadOnly)
            #expect(spec.tool.annotations.destructiveHint == !spec.isReadOnly)
            #expect(spec.tool.name.count <= 64)
        }
    }

    @Test(
        "Titles are derived from the tool name",
        arguments: [
            ("play_list_apks", "List APKs"),
            ("play_release_overview", "Release Overview"),
            ("play_upload_and_release", "Upload and Release"),
            ("play_reply_to_review", "Reply to Review"),
        ])
    func derivedTitles(name: String, expected: String) {
        #expect(ToolSpec.derivedTitle(from: name) == expected)
    }
}

private enum ContextProbe: GooglePlayMCPSDK.Method {
    static let name = "test/context"
    typealias Parameters = Value
    typealias Result = Value
}
