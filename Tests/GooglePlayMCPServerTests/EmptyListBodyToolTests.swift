import Foundation
import GoogleAuthKit
import GooglePlayKit
import GooglePlayMCPSDK
import Synchronization
import Testing

@testable import GooglePlayMCPServer

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One list tool, the arguments it needs besides the package, the text it shows for an empty
/// result, and the key of the list in its `structuredContent`.
struct EmptyListCase: Sendable, CustomTestStringConvertible {
    let tool: String
    let arguments: [String: Value]
    let emptyText: String
    let listKey: String

    var testDescription: String { tool }
}

/// Google answers some list calls on an empty collection with `200` and a body of zero bytes. Each
/// tool here must read that as nothing to list, say so, and still return its structured payload.
@Suite("List tools on an empty body", .serialized)
struct EmptyListBodyToolTests {

    static let cases = [
        EmptyListCase(
            tool: "play_list_subscriptions", arguments: [:], emptyText: "No subscriptions.", listKey: "subscriptions"),
        EmptyListCase(
            tool: "play_list_subscription_offers", arguments: [:], emptyText: "No offers.", listKey: "offers"),
        EmptyListCase(
            tool: "play_list_one_time_products", arguments: [:], emptyText: "No one-time products.",
            listKey: "oneTimeProducts"),
        EmptyListCase(
            tool: "play_list_one_time_product_offers", arguments: [:], emptyText: "No offers.", listKey: "offers"),
        EmptyListCase(
            tool: "play_list_device_tier_configs", arguments: [:],
            emptyText: "No device tier configs for com.example.app.", listKey: "deviceTierConfigs"),
        EmptyListCase(
            tool: "play_list_track_releases", arguments: ["track": .string("production")],
            emptyText: "Track 'production' of com.example.app has no current releases.", listKey: "releases"),
        EmptyListCase(
            tool: "play_list_app_recoveries", arguments: ["versionCode": .int(42)],
            emptyText: "No app recovery actions target version 42 of com.example.app.", listKey: "recoveryActions"),
        EmptyListCase(
            tool: "play_list_system_apk_variants", arguments: ["versionCode": .int(42)],
            emptyText: "No system APK variants for version 42 of com.example.app.", listKey: "variants"),
    ]

    @Test("a zero-byte 200 reads as an empty list, not a decoding failure", arguments: cases)
    func zeroByteBody(_ testCase: EmptyListCase) async throws {
        let paths = Mutex<[String]>([])
        let provider = stubClientProvider { request in
            let path = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath } ?? ""
            paths.withLock { $0.append("\(request.httpMethod ?? "GET") \(path)") }
            return (200, "")
        }
        var arguments = testCase.arguments
        arguments["packageName"] = .string("com.example.app")
        let result = try await PlayTools.call(
            name: testCase.tool, arguments: arguments, writesEnabled: false, clientProvider: provider)

        #expect(result.isError != true)
        let content = try #require(result.content.first)
        guard case .text(let text, _, _) = content else {
            Issue.record("expected a text content block")
            return
        }
        #expect(text.contains(testCase.emptyText))
        #expect(!text.contains("decode"))

        let structured = try #require(result.structuredContent)
        let object = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(structured)) as? [String: Any])
        let list = try #require(object[testCase.listKey] as? [Any])
        #expect(list.isEmpty)
        #expect(object["nextPageToken"] == nil)
        #expect(paths.withLock { $0 }.allSatisfy { $0.hasPrefix("GET ") })
    }
}
