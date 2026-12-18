import GoogleAuthKit
import MCP
import Testing

@testable import GooglePlayMCPServer

@Suite("Local Foundation Models assistant")
struct LocalAssistantTests {
    @Test("Questions cannot start a listener or silently fall back to serving")
    func arguments() throws {
        #expect(try LocalAssistant.question(arguments: ["server"]) == nil)
        #expect(try LocalAssistant.question(arguments: ["server", "--ask", "Which tracks?"]) == "Which tracks?")
        for arguments in [["--ask"], ["--ask", " "], ["--ask", "--http"], ["--http", "--ask", "Which tracks?"]] {
            #expect(throws: GoogleAPIError.self) { try LocalAssistant.question(arguments: ["server"] + arguments) }
        }
    }

    #if canImport(FoundationModels)
    @available(macOS 26, *)
    @Test("The model sees only the three selected read tools even with writes enabled")
    func modelCatalog() async throws {
        let server = try await GooglePlayMCP.makeServer(writesEnabled: true, clientProvider: stubClientProvider { _ in (200, "{}") })
        let pair = InMemoryTransport.makePair()
        let client = Client(name: "example", version: "1")
        try await server.start(transport: pair.server)
        _ = try await client.connect(transport: pair.client)
        let tools = try await LocalAssistant.modelTools(client: client)
        #expect(Set(tools.map(\.name)) == ["play_list_tracks", "play_list_bundles", "play_list_apks"])
        await client.disconnect()
        await server.stop()
    }
    #endif
}
