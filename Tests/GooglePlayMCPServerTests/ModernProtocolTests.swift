import Foundation
import GoogleAuthKit
import GooglePlayKit
import MCP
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
    MetaKey.protocolVersion: .string("2026-07-28"),
    MetaKey.clientCapabilities: .object([:]),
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
    writesEnabled: Bool = false,
    requireApproval: Bool = false,
    _ operation: @Sendable (WireHarness, Server) async throws -> Void
) async throws {
    let pair = InMemoryTransport.makePair()
    let server = try await GooglePlayMCP.makeServer(
        writesEnabled: writesEnabled, requireApproval: requireApproval,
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
    @Test("Only overview tools link the bundled read-only MCP App")
    func dashboard() async throws {
        let names = PlayTools.allSpecs.filter { $0.tool.ui?.resourceURI == PlayDashboard.uri }.map(\.name)
        #expect(Set(names) == ["play_release_overview", "play_vitals_overview"])
        try await withWireServer { wire, _ in
            let response = try await wire.call("resources/read", params: ["uri": .string(PlayDashboard.uri)])
            let file = try #require(response["result"]?.objectValue?["contents"]?.arrayValue?.first?.objectValue)
            #expect(file["text"] == .string(PlayDashboard.html))
            #expect(file["mimeType"]?.stringValue?.contains("text/html") == true)
        }
    }

    @Test("Task-capable clients can poll a background overview for its tool result")
    func taskLifecycle() async throws {
        try await withWireServer { wire, _ in
            var meta = modernMeta
            meta[MetaKey.clientCapabilities] = ["extensions": ["io.modelcontextprotocol/tasks": [:]]]
            let created = try await wire.call(
                "tools/call",
                params: [
                    "_meta": .object(meta), "name": "play_release_overview", "arguments": ["packageName": "invalid"],
                ])
            let id = try #require(created["result"]?.objectValue?["taskId"])
            try await withinDeadline { [meta] in
                while true {
                    let response = try await wire.call("tasks/get", params: ["_meta": .object(meta), "taskId": id])
                    let task = try #require(response["result"]?.objectValue)
                    if task["status"] != .string("working") {
                        #expect(task["status"] == .string("completed"))
                        #expect(task["result"]?.objectValue?["isError"] == .bool(true))
                        return
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
        }
    }

    @Test("Write approval requires an explicit response and cannot be replayed")
    func approval() async throws {
        try await withWireServer(writesEnabled: true, requireApproval: true) { wire, _ in
            var args: [String: Value] = ["name": "play_manage_order", "arguments": ["packageName": "com.example.app"]]
            let unavailable = try await wire.call("tools/call", params: args)
            #expect(unavailable["result"]?.objectValue?["isError"] == .bool(true))
            var meta = modernMeta
            meta[MetaKey.clientCapabilities] = ["elicitation": ["form": [:]]]
            args["_meta"] = .object(meta)
            let challenge = try await wire.call("tools/call", params: args)
            let state = try #require(challenge["result"]?.objectValue?["requestState"])
            args["requestState"] = state
            args["inputResponses"] = ["approval": ["action": "accept", "content": ["approve": true]]]
            let accepted = try await wire.call("tools/call", params: args)
            let text = accepted["result"]?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue
            #expect(text?.contains("action") == true || text?.contains("orderId") == true || text?.contains("confirm") == true)
            let replay = try await wire.call("tools/call", params: args)
            #expect(replay["error"]?.objectValue?["code"] == .int(-32_602))
        }
    }

    @Test("The approval form a client receives shows the tracks being promoted between")
    func approvalPromptOnTheWire() async throws {
        try await withWireServer(writesEnabled: true, requireApproval: true) { wire, _ in
            var meta = modernMeta
            meta[MetaKey.clientCapabilities] = ["elicitation": ["form": [:]]]
            let challenge = try await wire.call(
                "tools/call",
                params: [
                    "_meta": .object(meta), "name": "play_promote_release",
                    "arguments": ["packageName": "com.example.app", "fromTrack": "beta", "toTrack": "production"],
                ])
            let request = challenge["result"]?.objectValue?["inputRequests"]?.objectValue?["approval"]?.objectValue
            let message = try #require(request?["params"]?.objectValue?["message"]?.stringValue)
            #expect(message.contains(#"fromTrack = "beta""#) && message.contains(#"toTrack = "production""#))
        }
    }

    @Test(
        "A declined or unticked approval runs nothing",
        arguments: [
            Value.object(["action": "decline"]),
            Value.object(["action": "cancel"]),
            Value.object(["action": "accept", "content": ["approve": false]]),
            Value.object(["action": "accept", "content": [:]]),
        ])
    func approvalRefused(answer: Value) async throws {
        try await withWireServer(writesEnabled: true, requireApproval: true) { wire, _ in
            var meta = modernMeta
            meta[MetaKey.clientCapabilities] = ["elicitation": ["form": [:]]]
            var args: [String: Value] = [
                "_meta": .object(meta), "name": "play_manage_order", "arguments": ["packageName": "com.example.app"],
            ]
            let challenge = try await wire.call("tools/call", params: args)
            args["requestState"] = try #require(challenge["result"]?.objectValue?["requestState"])
            args["inputResponses"] = ["approval": answer]
            let response = try await wire.call("tools/call", params: args)
            let result = try #require(response["result"]?.objectValue)
            #expect(result["isError"] == .bool(true))
            let text = result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue
            #expect(text == "Write was not approved.")
        }
    }

    @Test("An approval cannot be carried over to a call with different arguments")
    func approvalBoundToArguments() async throws {
        try await withWireServer(writesEnabled: true, requireApproval: true) { wire, _ in
            var meta = modernMeta
            meta[MetaKey.clientCapabilities] = ["elicitation": ["form": [:]]]
            var args: [String: Value] = [
                "_meta": .object(meta), "name": "play_manage_order", "arguments": ["packageName": "com.example.app"],
            ]
            let challenge = try await wire.call("tools/call", params: args)
            args["requestState"] = try #require(challenge["result"]?.objectValue?["requestState"])
            args["inputResponses"] = ["approval": ["action": "accept", "content": ["approve": true]]]
            args["arguments"] = ["packageName": "com.example.other"]
            let response = try await wire.call("tools/call", params: args)
            #expect(response["error"]?.objectValue?["code"] == .int(-32_602))
        }
    }

    @Test("A read tool is never held for approval")
    func approvalSkipsReads() async throws {
        try await withWireServer(writesEnabled: true, requireApproval: true) { wire, _ in
            let response = try await wire.call(
                "tools/call", params: ["name": "play_list_reviews", "arguments": ["packageName": "com.example.app"]])
            let result = try #require(response["result"]?.objectValue)
            #expect(result["requestState"] == nil)
            #expect(result["inputRequests"] == nil)
        }
    }

    @Test("Progress is ordered and echoes only the requesting token")
    func progress() async throws {
        try await withWireServer { wire, _ in
            var meta = modernMeta
            meta["progressToken"] = .string("progress-test")
            let data = try requestData(
                "tools/call",
                params: [
                    "_meta": .object(meta), "name": .string("play_list_reviews"),
                    "arguments": .object(["packageName": .string("com.example.app")]),
                ])
            try await wire.transport.send(data)
            try await withinDeadline {
                var iterator = wire.responses.makeAsyncIterator()
                for value in [0, 100] {
                    let bytes = try #require(await iterator.next())
                    let message = try JSONDecoder().decode(Value.self, from: bytes).objectValue
                    #expect(message?["method"] == .string("notifications/progress"))
                    let params = message?["params"]?.objectValue
                    #expect(params?["progressToken"] == .string("progress-test"))
                    #expect(params?["progress"] == .int(value))
                }
                let result = try #require(await iterator.next())
                #expect(try JSONDecoder().decode(Value.self, from: result).objectValue?["result"] != nil)
            }
        }
    }

    @Test("Bundled skills are discoverable and readable without credentials")
    func bundledSkills() async throws {
        try await withWireServer { wire, _ in
            let list = try await wire.call("skills/list")
            #expect(list["result"]?.objectValue?["ttlMs"] == .int(300_000))
            let entries = try #require(list["result"]?.objectValue?["skills"]?.arrayValue)
            #expect(entries.count == 3)
            for name in ["play-release-check", "play-review-triage", "play-rollout"] {
                let file = try await wire.call("resources/read", params: ["uri": .string("skill://\(name)/SKILL.md")])
                let text = file["result"]?.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"]?.stringValue
                #expect(text == embeddedSkills[name])
            }
        }
    }

    @Test("Cancelled handlers that return a result do not emit a late stdio response")
    func cancellationWithSwallowedError() async throws {
        try await withWireServer { wire, server in
            let started = AsyncStream<Void>.makeStream()
            let cancelled = AsyncStream<Void>.makeStream()
            await server.setHandler(for: ContextProbe.self) { _, _ in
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
            try await wire.transport.send(JSONEncoder().encode(CancelledNotification.message(.init(requestID: .number(1)))))
            try await withinDeadline {
                var iterator = cancelled.stream.makeAsyncIterator()
                _ = try #require(await iterator.next())
            }
            await server.setHandler(for: ContextProbe.self) { _, _ in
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
            let serverInfo = result["_meta"]?.objectValue?[MetaKey.serverInfo]?.objectValue
            #expect(serverInfo?["name"] == .string("google-play-store-mcp"))
            #expect(serverInfo?["title"] == .string("Google Play"))
            #expect(result["instructions"]?.stringValue?.contains("play_release_overview") == true)
            #expect(result["ttlMs"] == .int(0))
            #expect(result["cacheScope"] == .string("private"))
            #expect(result["capabilities"]?.objectValue?["tools"] != nil)
            #expect(result["capabilities"]?.objectValue?["resources"] != nil)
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
            #expect(result["ttlMs"] == .int(60_000))
            #expect(result["cacheScope"] == .string("private"))

            let tool = try await wire.call(
                "tools/call",
                params: [
                    "name": .string("play_list_reviews"),
                    "arguments": .object(["packageName": .string("com.example.app")]),
                ])
            let called = try #require(tool["result"]?.objectValue)
            let payload = try #require(called["structuredContent"]?.objectValue)
            let schema = try #require(ToolOutputSchema.output(for: "play_list_reviews")?.objectValue)
            #expect(Set(schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []) == Set(payload.keys))
            #expect(payload["reviews"]?.arrayValue != nil)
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
        try await withWireServer(writesEnabled: true) { wire, _ in
            let list = try await wire.call("tools/list")
            let names = list["result"]?.objectValue?["tools"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue }
            #expect(names == PlayTools.allSpecs.map(\.name))
        }
    }

    @Test("The write gate holds on the wire for purchase and account writes too", arguments: [false, true])
    func purchaseAndAccountWriteGate(writesEnabled: Bool) async throws {
        try await withWireServer(writesEnabled: writesEnabled) { wire, _ in
            let list = try await wire.call("tools/list")
            let names = list["result"]?.objectValue?["tools"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue }
            #expect(names?.contains("play_manage_order") == writesEnabled)
            #expect(names?.contains("play_manage_user") == writesEnabled)
            #expect(names?.contains("play_manage_app_signing") == writesEnabled)
            #expect(names?.contains("play_get_orders") == true)
            #expect(names?.contains("play_list_users") == true)

            let calls: [(String, [String: Value])] = [
                (
                    "play_manage_order",
                    [
                        "packageName": .string("com.example.app"), "action": .string("refund"),
                        "orderId": .string("GPA.1234-5678-9012-34567"),
                    ]
                ),
                (
                    "play_manage_user",
                    [
                        "developerId": .string("1234567890123456789"), "action": .string("remove"),
                        "email": .string("user@example.com"),
                    ]
                ),
            ]
            for (name, arguments) in calls {
                let response = try await wire.call(
                    "tools/call", params: ["name": .string(name), "arguments": .object(arguments)])
                let result = try #require(response["result"]?.objectValue)
                #expect(result["isError"] == .bool(true))
                let text = try #require(result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
                #expect(text.contains("Tool '\(name)'") == !writesEnabled, "\(name): \(text)")
                #expect(text.contains("GOOGLE_PLAY_ENABLE_WRITES") == !writesEnabled, "\(name): \(text)")
                // With writes on the call reaches the tool, which still refuses without confirm.
                #expect(text.contains("Pass confirm: true") == writesEnabled, "\(name): \(text)")
                #expect(!text.contains("GPA.1234-5678-9012-34567"))
            }
        }
    }

    @Test("Unsupported versions return structured protocol errors")
    func versionMismatch() async throws {
        try await withWireServer { wire, _ in
            var meta = modernMeta
            meta[MetaKey.protocolVersion] = .string("2099-01-01")
            let response = try await wire.call("tools/list", params: ["_meta": .object(meta)])
            let error = try #require(response["error"]?.objectValue)
            #expect(error["code"] == .int(-32_022))
            #expect(error["data"]?.objectValue?["requested"] == .string("2099-01-01"))
            #expect(error["data"]?.objectValue?["supported"]?.arrayValue?.contains(.string("2026-07-28")) == true)
        }
    }

    @Test("Strict mode rejects uninitialized legacy requests and malformed modern parameters")
    func malformedRequests() async throws {
        try await withWireServer { wire, _ in
            let malformedMetadata: [[String: Value]] = [
                [MetaKey.protocolVersion: .string("2026-07-28")],
                [MetaKey.protocolVersion: .int(2), MetaKey.clientCapabilities: .object([:])],
            ]
            for meta in malformedMetadata {
                let response = try await wire.call("server/discover", params: ["_meta": .object(meta)])
                #expect(response["error"]?.objectValue?["code"] == .int(-32_602))
            }
            let empty = try await wire.call("server/discover", params: ["_meta": .object([:])])
            let missing = try await wire.call("tools/list", modern: false)
            #expect(empty["error"]?.objectValue?["code"] == .int(-32_601))
            let error = try #require(missing["error"]?.objectValue)
            #expect(error["code"] == .int(-32_600))
            #expect(error["message"]?.stringValue?.contains("not initialized") == true)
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
            await server.setHandler(for: ContextProbe.self) { _, context in
                return .object(["hasRoots": .bool(context.clientCapabilities?.roots != nil)])
            }
            var meta = modernMeta
            meta[MetaKey.clientCapabilities] = .object(["roots": .object([:])])
            let withRoots = try await wire.call(ContextProbe.name, params: ["_meta": .object(meta)])
            let withoutRoots = try await wire.call(ContextProbe.name)
            #expect(withRoots["result"]?.objectValue?["hasRoots"] == .bool(true))
            #expect(withoutRoots["result"]?.objectValue?["hasRoots"] == .bool(false))
        }
    }

    @Test("Every structured tool declares its required output fields")
    func outputSchemas() throws {
        for spec in PlayTools.allSpecs {
            if spec.name == "play_api_get" {
                #expect(spec.tool.outputSchema == nil)
                continue
            }
            let schema = try #require(spec.tool.outputSchema?.objectValue, "\(spec.name)")
            #expect(schema["type"] == .string("object"))
            let fields = try #require(schema["properties"]?.objectValue)
            let required = try #require(schema["required"]?.arrayValue)
            #expect(!required.isEmpty)
            for key in required {
                #expect(fields[key.stringValue ?? ""] != nil)
            }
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

private enum ContextProbe: MCP.Method {
    static let name = "test/context"
    typealias Parameters = Value
    typealias Result = Value
}
