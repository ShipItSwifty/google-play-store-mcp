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

private func text(of result: CallTool.Result) throws -> String {
    let content = try #require(result.content.first)
    guard case .text(let value, _, _) = content else {
        throw GoogleAPIError.invalidConfiguration(reason: "expected a text content block")
    }
    return value
}

private func structured<Output: Decodable>(_ type: Output.Type, of result: CallTool.Result) throws -> Output {
    let value = try #require(result.structuredContent)
    return try JSONDecoder().decode(type, from: JSONEncoder().encode(value))
}

private func arguments(_ json: String) throws -> ToolArguments {
    ToolArguments(try JSONDecoder().decode([String: Value].self, from: Data(json.utf8)))
}

/// The message of the error a call throws, or `nil` if it succeeds.
private func failure(
    _ name: String, _ arguments: [String: Value], provider: @escaping PlayTools.ClientProvider
) async -> String? {
    do {
        _ = try await PlayTools.call(name: name, arguments: arguments, writesEnabled: true, clientProvider: provider)
        return nil
    } catch {
        return error.localizedDescription
    }
}

/// A provider that fails the test if a tool reaches for the network.
private let unusedClient: PlayTools.ClientProvider = {
    Issue.record("the tool must not reach the network")
    throw GoogleAPIError.invalidConfiguration(reason: "client should not be constructed in this test")
}

@Suite("Numeric arguments cannot crash the server")
struct NumericArgumentHardeningTests {

    @Test("a clamped integer clamps values far outside Int's range instead of trapping")
    func clampedIntegerExtremes() throws {
        #expect(try arguments(#"{"maxResults": 1e300}"#).int("maxResults", default: 50) == 100)
        #expect(try arguments(#"{"maxResults": -1e300}"#).int("maxResults", default: 50) == 1)
        #expect(try arguments(#"{"maxResults": 9223372036854775807}"#).int("maxResults", default: 50) == 100)
        #expect(try arguments(#"{"maxResults": "1e300"}"#).int("maxResults", default: 50) == 100)
        #expect(try arguments(#"{"maxResults": 7.9}"#).int("maxResults", default: 50) == 7)
        #expect(try arguments(#"{}"#).int("maxResults", default: 50) == 50)
    }

    @Test(
        "a non-finite or malformed number is refused, not read as absent",
        arguments: [#""nan""#, #""NaN""#, #""inf""#, #""-infinity""#, #""lots""#])
    func nonFiniteRefused(raw: String) throws {
        let parsed = try arguments(#"{"maxResults": \#(raw), "userFraction": \#(raw)}"#)
        #expect(throws: GoogleAPIError.self) { _ = try parsed.int("maxResults", default: 50) }
        #expect(throws: GoogleAPIError.self) { _ = try parsed.double("userFraction") }
        #expect(throws: GoogleAPIError.self) { _ = try parsed.optionalInt("maxResults") }
    }

    @Test("play_list_reviews with maxResults 1e300 answers instead of killing the process")
    func reviewsWithHugeMaxResults() async throws {
        let queries = Mutex<[String]>([])
        let provider = stubClientProvider { request in
            queries.withLock { $0.append(request.url?.query ?? "") }
            return (200, #"{"reviews":[]}"#)
        }
        let result = try await PlayTools.call(
            name: "play_list_reviews", arguments: ["packageName": "com.example.app", "maxResults": .double(1e300)],
            writesEnabled: false, clientProvider: provider)
        #expect(try text(of: result).contains("com.example.app"))
        #expect(queries.withLock { $0 }.allSatisfy { !$0.contains("maxResults=0") })
        let refused = await failure("play_list_reviews", ["packageName": "com.example.app", "maxResults": "nan"], provider: provider)
        #expect(refused?.contains("must be a number") == true)
    }

    @Test(
        "a partial external refund too large for Int64 micros is refused, not added with overflow",
        arguments: ["9223372036854.999999", "9223372036854.775808", "999999999999999999", "999999999999999999.5"])
    func refundAmountOverflow(amount: String) throws {
        let parsed = ToolArguments([
            "refundType": "partial", "refundId": "r-1", "refundAmount": .string(amount), "currency": "USD",
        ])
        let error = try #require(throws: GoogleAPIError.self) { _ = try PlayTools.externalRefund(parsed) }
        #expect(error.localizedDescription.contains("too large"))
    }

    @Test("the largest partial refund that fits is sent exactly")
    func refundAmountAtTheLimit() throws {
        let parsed = ToolArguments([
            "refundType": "partial", "refundId": "r-1", "refundAmount": "9223372036854.775807", "currency": "USD",
        ])
        guard case .partial(_, let amount) = try PlayTools.externalRefund(parsed) else {
            Issue.record("expected a partial refund")
            return
        }
        #expect(amount.priceMicros == "9223372036854775807")
    }

    @Test("a release fraction Google sends out of range renders instead of trapping")
    func outOfRangeFractionRenders() {
        let release = GooglePlayRelease(versionCodes: ["7"], status: .inProgress, userFraction: 1e300)
        let output = PlayTools.render(tracks: [GooglePlayTrack(track: "beta", releases: [release])], packageName: "com.example.app")
        #expect(output.contains("rollout="))
    }
}

@Suite("Package names")
struct PackageNameValidationTests {

    @Test(
        "a value that is not an Android application ID is refused",
        arguments: [
            ".", "..", "...", ".com", "com.", "com..x", "1com.example", "com.1example", "com", "com.exa-mple",
            "com.example/app", "com.example.app?x", "com._example", "com.éxample", "",
        ])
    func invalid(value: String) {
        #expect(!ToolArguments.isValidPackageName(value))
        #expect(throws: GoogleAPIError.self) { _ = try ToolArguments(["packageName": .string(value)]).packageName() }
    }

    @Test("an Android application ID passes", arguments: ["com.example.app", "com.example.app_2", "a.b", "Com.Example.App"])
    func valid(value: String) throws {
        #expect(ToolArguments.isValidPackageName(value))
        #expect(try ToolArguments(["packageName": .string(value)]).packageName() == value)
    }

    @Test("the configured default goes through the same check, and the refusal names the variable")
    func invalidDefault() {
        for value in ["..", "com", "com..x"] {
            let error = #expect(throws: GoogleAPIError.self) {
                _ = try ToolArguments([:], defaultPackageName: value).packageName()
            }
            #expect(error?.localizedDescription.contains("GOOGLE_PLAY_PACKAGE_NAME") == true)
        }
    }

    @Test("the server instructions repeat only a valid default")
    func instructionsSkipInvalidDefault() {
        let valid = GooglePlayMCP.instructions(writesEnabled: false, defaultPackageName: "com.example.app")
        #expect(valid.contains("defaults to com.example.app"))
        let invalid = GooglePlayMCP.instructions(writesEnabled: false, defaultPackageName: "../x")
        #expect(!invalid.contains("../x"))
        #expect(invalid.contains("not a valid package name"))
    }

    @Test("play_manage_user_grant still takes a draft app's numeric id in place of a package name")
    func grantTakesDraftAppId() async throws {
        let paths = Mutex<[String]>([])
        let provider = stubClientProvider { request in
            let path = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath } ?? ""
            paths.withLock { $0.append(path) }
            return (200, "")
        }
        let result = try await PlayTools.call(
            name: "play_manage_user_grant",
            arguments: [
                "developerId": "1234567890", "email": "user@example.com", "action": "revoke",
                "packageName": "4975000000000000001", "confirm": true,
            ],
            writesEnabled: true, clientProvider: provider)
        #expect(try text(of: result).contains("4975000000000000001"))
        #expect(paths.withLock { $0 } == ["/androidpublisher/v3/developers/1234567890/users/user@example.com/grants/4975000000000000001"])
    }
}

@Suite("play_api_get spellings")
struct RawGetSpellingTests {

    @Test(
        "a path spelled to slip past a guard is refused",
        arguments: [
            ("/androidpublisher/v3/applications/com.example.app/generatedApks/412/downloads/d1:download/", "end with '/'"),
            ("/androidpublisher/v3/applications/com.example.app/generatedApks/412/downloads/d1:DOWNLOAD", ":download"),
            ("/androidpublisher/v3/applications/com.example.app/x:download/y", ":download"),
            ("/androidpublisher/v3/applications/com.example.app//reviews", "empty segments"),
            ("/androidpublisher/v3/applications/com.example.app/reviews?x=1;alt=media", "';'"),
            ("/androidpublisher/v3/applications/com.example.app/reviews;alt=media", "';'"),
            ("/androidpublisher/v3/applications/a/purchases/subscriptionsv2/%74okens/secret", "percent-encodes 't'"),
            ("/androidpublisher/v3/applications/com.example.app/%2e%2e/edits", "percent-encodes '.'"),
            ("/androidpublisher/v3/applications/com.example.app/revi%65ws", "percent-encodes 'e'"),
            ("/androidpublisher/v3/applications/com/reviews", "not a valid Android package name"),
            ("/androidpublisher/v3/applications/1com.example/reviews", "not a valid Android package name"),
        ])
    func refused(path: String, expected: String) {
        let error = #expect(throws: GoogleAPIError.self) {
            _ = try RawGetRequest(path: path, api: .publisher, packageName: nil)
        }
        #expect(error?.localizedDescription.contains(expected) == true, "\(String(describing: error))")
    }

    @Test(
        "documented shapes still pass",
        arguments: [
            "/androidpublisher/v3/applications/com.example.app/reviews?maxResults=10",
            "/androidpublisher/v3/developers/1234567890/users/user%40example.com/grants",
            "/androidpublisher/v3/applications/com.example.app/purchases/subscriptionsv2/tokens/abc-DEF_1.2~3",
            "/androidpublisher/v3/applications/com.example.app/edits/{editId}/listings",
            "/androidpublisher/v3/applications/com.example.app/orders:batchGet?orderIds=GPA.1%2CGPA.2",
        ])
    func accepted(path: String) throws {
        _ = try RawGetRequest(path: path, api: .publisher, packageName: nil)
    }

    @Test("the reporting API's apps/{name}:method segments are not read as package names")
    func reportingPathsUnaffected() throws {
        _ = try RawGetRequest(path: "/v1beta1/apps/com.example.app:fetchReleaseFilterOptions", api: .reporting, packageName: nil)
    }
}

@Suite("play_manage_app_signing confirmation", .serialized)
struct AppSigningConfirmationOrderTests {

    private static let kmsKey = "projects/example-project/locations/global/keyRings/signing/cryptoKeys/app/cryptoKeyVersions/1"

    /// The refusal for `paths` without `confirm`.
    private func refusal(_ action: [String: Value]) async throws -> String {
        var arguments: [String: Value] = ["packageName": "com.example.app", "cryptoKeyVersionResource": .string(Self.kmsKey)]
        arguments.merge(action) { $1 }
        return try #require(await failure("play_manage_app_signing", arguments, provider: unusedClient))
    }

    @Test("without confirm, a missing file and an existing one give the same refusal, before any file is read")
    func refusalDoesNotDependOnFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let existing = directory.appendingPathComponent("signing.pem").path
        try Data("-----BEGIN CERTIFICATE-----\nAA==\n-----END CERTIFICATE-----\n".utf8).write(to: URL(fileURLWithPath: existing))
        let oversized = directory.appendingPathComponent("big.pem").path
        try Data(count: 1_000_000).write(to: URL(fileURLWithPath: oversized))
        let missing = directory.appendingPathComponent("missing.pem").path
        let folder = directory.appendingPathComponent("folder").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)

        // The same path text is passed each time; only what is on disk at it differs.
        let named = directory.appendingPathComponent("cert.pem").path
        var refusals: [String] = []
        for source in [existing, oversized, missing, folder] {
            try? FileManager.default.removeItem(atPath: named)
            if source != missing {
                try FileManager.default.copyItem(atPath: source, toPath: named)
            }
            refusals.append(
                try await refusal([
                    "action": "rotateAppSigningKey", "certificatePath": .string(named), "lineagePath": .string(named),
                    "keyRotationReason": "OTHER",
                ]))
            refusals.append(
                try await refusal([
                    "action": "enrollApp", "enrollment": "newApp", "certificatePath": .string(named),
                    "uploadCertificatePath": .string(named),
                ]))
        }
        #expect(Set(refusals.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)).count == 1)
        #expect(Set(refusals.enumerated().filter { $0.offset % 2 == 1 }.map(\.element)).count == 1)
        #expect(refusals.allSatisfy { $0.contains("Refused") && $0.contains(named) })
    }
}

@Suite("Deletes answered 404 on a retry", .serialized)
struct DeleteNotFoundOnRetryToolTests {

    /// A provider whose DELETE answers each status in `deleteStatuses` in turn, and 200 `{}` to
    /// everything else (edit creates and commits included).
    private func provider(deleteStatuses: [Int]) -> PlayTools.ClientProvider {
        let remaining = Mutex(deleteStatuses)
        return stubClientProvider { request in
            guard request.httpMethod == "DELETE" else {
                return (200, #"{"id":"e1"}"#)
            }
            let status = remaining.withLock { $0.isEmpty ? 204 : $0.removeFirst() }
            return (status, status == 404 ? #"{"error":{"message":"not found"}}"# : "")
        }
    }

    private let deleteSubscription: [String: Value] = [
        "packageName": "com.example.app", "action": "delete", "productId": "premium", "confirmDelete": true,
    ]

    @Test("a 503 then a 404 does not claim a deletion, in text or structured content")
    func cautiousAfterRetry() async throws {
        let result = try await PlayTools.call(
            name: "play_manage_subscription", arguments: deleteSubscription, writesEnabled: true,
            clientProvider: provider(deleteStatuses: [503, 404]))
        let output = try text(of: result)
        #expect(!output.contains("Deleted subscription"))
        #expect(output.contains("was not found on a retry after a transient error"))
        #expect(output.contains("either deleted by the first attempt or did not exist"))
        #expect(try structured(ToolOutput.CatalogWrite.self, of: result).deleteOutcome == .notFoundOnRetry)
    }

    @Test("a clean 2xx reports the ordinary deletion")
    func ordinaryDeletion() async throws {
        let result = try await PlayTools.call(
            name: "play_manage_subscription", arguments: deleteSubscription, writesEnabled: true,
            clientProvider: provider(deleteStatuses: [204]))
        #expect(try text(of: result).contains("Deleted subscription premium of com.example.app."))
        #expect(try structured(ToolOutput.CatalogWrite.self, of: result).deleteOutcome == .deleted)
    }

    @Test("a 404 on the first attempt is still an error")
    func firstAttemptNotFound() async {
        let message = await failure("play_manage_subscription", deleteSubscription, provider: provider(deleteStatuses: [404]))
        #expect(message != nil)
    }

    @Test("account removals say the same")
    func accountRemoval() async throws {
        let result = try await PlayTools.call(
            name: "play_manage_user",
            arguments: ["developerId": "1234567890", "email": "user@example.com", "action": "remove", "confirm": true],
            writesEnabled: true, clientProvider: provider(deleteStatuses: [503, 404]))
        #expect(try text(of: result).contains("was not found on a retry after a transient error"))
        #expect(!(try text(of: result).contains("Removed user@example.com")))
        #expect(try structured(ToolOutput.AccountWrite.self, of: result).deleteOutcome == .notFoundOnRetry)
    }

    @Test("a listing delete names only the language whose retry found nothing")
    func listingDeletion() async throws {
        let result = try await PlayTools.call(
            name: "play_delete_listings",
            arguments: ["packageName": "com.example.app", "languages": .array([.string("fr-FR"), .string("de-DE")])],
            writesEnabled: true, clientProvider: provider(deleteStatuses: [204, 503, 404]))
        #expect(try text(of: result).contains("The store listing of de-DE was not found on a retry"))
        #expect(try structured(ToolOutput.ListingsDeletion.self, of: result).notFoundOnRetry == ["de-DE"])
    }

    @Test("an image delete names only the image whose retry found nothing")
    func imageDeletion() async throws {
        let result = try await PlayTools.call(
            name: "play_delete_images",
            arguments: [
                "packageName": "com.example.app", "language": "en-US", "imageType": "phoneScreenshots",
                "imageIds": .array([.string("img-1"), .string("img-2")]),
            ],
            writesEnabled: true, clientProvider: provider(deleteStatuses: [503, 404, 204]))
        #expect(try text(of: result).contains("Image img-1 was not found on a retry"))
        #expect(try structured(ToolOutput.ImagesDeletion.self, of: result).notFoundOnRetry == ["img-1"])
    }
}

@Suite("Tool declarations")
struct ToolDeclarationTests {

    @Test("every non-read-only tool is advertised only with the write switch, and the default catalog has none")
    func everyWriteIsGated() {
        let readOnlyCatalog = Set(PlayTools.specs(writesEnabled: false).map(\.name))
        let fullCatalog = Set(PlayTools.specs(writesEnabled: true).map(\.name))
        for spec in PlayTools.allSpecs where !spec.isReadOnly {
            #expect(!readOnlyCatalog.contains(spec.name), "\(spec.name) is a write advertised without the write switch")
            #expect(fullCatalog.contains(spec.name), "\(spec.name) is missing with the write switch on")
        }
        #expect(PlayTools.specs(writesEnabled: false).allSatisfy { $0.isReadOnly })
    }
}
