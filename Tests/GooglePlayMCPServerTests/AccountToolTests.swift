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

private let developer = "1234567890123456789"
private let email = "user@example.com"
private let developers = "/androidpublisher/v3/developers/\(developer)"
private let kmsKey = "projects/example-project/locations/global/keyRings/signing/cryptoKeys/app/cryptoKeyVersions/1"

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

private func bodyText(_ request: URLRequest) -> String? {
    if let body = request.httpBody { return String(data: body, encoding: .utf8) }
    guard let stream = request.httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let read = stream.read(&buffer, maxLength: buffer.count)
        if read <= 0 { break }
        data.append(buffer, count: read)
    }
    return String(data: data, encoding: .utf8)
}

private struct AccountRequest: Sendable {
    let method: String
    let path: String
    let query: String?
    let body: String?

    func json() throws -> [String: Any] {
        let data = Data(try #require(body).utf8)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private final class AccountLog: Sendable {
    private let entries = Mutex<[AccountRequest]>([])

    func record(_ request: URLRequest) -> AccountRequest {
        let path = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath } ?? ""
        let entry = AccountRequest(method: request.httpMethod ?? "GET", path: path, query: request.url?.query, body: bodyText(request))
        entries.withLock { $0.append(entry) }
        return entry
    }

    var all: [AccountRequest] { entries.withLock { $0 } }
    var last: AccountRequest? { all.last }
}

private let userJSON = """
    {"name":"developers/1234567890123456789/users/user@example.com","email":"user@example.com",
     "accessState":"ACCESS_GRANTED","expirationTime":"2027-06-30T00:00:00Z",
     "developerAccountPermissions":["CAN_VIEW_NON_FINANCIAL_DATA_GLOBAL"],
     "grants":[{"name":"developers/1234567890123456789/users/user@example.com/grants/com.example.app",
       "packageName":"com.example.app","appLevelPermissions":["CAN_REPLY_TO_REVIEWS","CAN_VIEW_APP_QUALITY"]}]}
    """

/// Answers the account endpoints with fictional resources, logging every request. `override`
/// answers first when it returns a response.
private func accountProvider(
    _ log: AccountLog,
    override: @escaping @Sendable (AccountRequest) -> (Int, String)? = { _ in nil }
) -> PlayTools.ClientProvider {
    stubClientProvider { request in
        let entry = log.record(request)
        if let answer = override(entry) { return answer }
        switch entry.method {
        case "GET" where entry.path.hasSuffix("/users"):
            return (
                200,
                #"{"users":[\#(userJSON),{"name":"developers/1234567890123456789/users/owner@example.com","email":"owner@example.com","#
                    + #""accessState":"ACCESS_GRANTED","developerAccountPermissions":["CAN_MANAGE_PERMISSIONS_GLOBAL"],"partial":true}],"#
                    + #""nextPageToken":"next-1"}"#
            )
        case "POST" where entry.path.hasSuffix("/grants"), "PATCH" where entry.path.contains("/grants/"):
            return (200, #"{"packageName":"com.example.app","appLevelPermissions":["CAN_VIEW_APP_QUALITY"]}"#)
        case "POST" where entry.path.hasSuffix(":enrollApp"):
            return (
                200, #"{"signingCertificate":{"certificateHashSha256":"94:49:C7"},"uploadCertificate":{"certificateHashSha256":"AA:BB"}}"#
            )
        case "POST" where entry.path.hasSuffix(":rotateAppSigningKey"):
            return (200, #"{"rotatedKeyCertificate":{"certificateHashSha256":"AB:CD"}}"#)
        case "POST", "PATCH":
            return (200, userJSON)
        case "DELETE":
            return (200, "")
        default:
            return (404, #"{"error":{"message":"unexpected \#(entry.method) \#(entry.path)"}}"#)
        }
    }
}

private func call(
    _ name: String, _ arguments: [String: Value],
    capabilities: Set<PlayTools.Capability> = [.writes, .accountAdmin],
    provider: @escaping PlayTools.ClientProvider
) async throws -> CallTool.Result {
    try await PlayTools.call(name: name, arguments: arguments, capabilities: capabilities, clientProvider: provider)
}

/// The message of the error a call throws, or `nil` if it succeeds.
private func failure(
    _ name: String, _ arguments: [String: Value], provider: @escaping PlayTools.ClientProvider
) async -> String? {
    do {
        _ = try await call(name, arguments, provider: provider)
        return nil
    } catch {
        return error.localizedDescription
    }
}

/// A temporary file holding `contents`, for the signing tool's paths.
private func temporaryFile(_ contents: Data, name: String) throws -> String {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(name)
    try contents.write(to: url)
    return url.path
}

private let pem = Data("-----BEGIN CERTIFICATE-----\nMIIBexample\n-----END CERTIFICATE-----\n".utf8)

private func futureTime() -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: Date().addingTimeInterval(86_400 * 30))
}

/// Arguments that pass every check of each account write except `confirm`.
private func validWrites() throws -> [(String, [String: Value])] {
    let certificate = try temporaryFile(pem, name: "cert.pem")
    let lineage = try temporaryFile(Data([0x01, 0x02]), name: "lineage")
    let user: [String: Value] = ["developerId": .string(developer), "email": .string(email)]
    let app: [String: Value] = ["packageName": "com.example.app", "cryptoKeyVersionResource": .string(kmsKey)]
    return [
        ("play_manage_user", user.merging(["action": "invite", "developerAccountPermissions": ["CAN_REPLY_TO_REVIEWS_GLOBAL"]]) { $1 }),
        ("play_manage_user", user.merging(["action": "update", "expirationTime": .string(futureTime())]) { $1 }),
        ("play_manage_user", user.merging(["action": "remove"]) { $1 }),
        (
            "play_manage_user_grant",
            user.merging(["action": "grant", "packageName": "com.example.app", "appLevelPermissions": ["CAN_VIEW_APP_QUALITY"]]) { $1 }
        ),
        (
            "play_manage_user_grant",
            user.merging(["action": "update", "packageName": "com.example.app", "appLevelPermissions": ["CAN_REPLY_TO_REVIEWS"]]) { $1 }
        ),
        ("play_manage_user_grant", user.merging(["action": "revoke", "packageName": "com.example.app"]) { $1 }),
        ("play_manage_app_signing", app.merging(["action": "enrollApp", "enrollment": "existingApp"]) { $1 }),
        (
            "play_manage_app_signing",
            app.merging(["action": "enrollApp", "enrollment": "newApp", "certificatePath": .string(certificate)]) { $1 }
        ),
        (
            "play_manage_app_signing",
            app.merging([
                "action": "rotateAppSigningKey", "certificatePath": .string(certificate), "lineagePath": .string(lineage),
                "keyRotationReason": "USE_STRONGER_KEY",
            ]) { $1 }
        ),
    ]
}

/// Every combination of the three switches.
private let combinations: [Set<PlayTools.Capability>] = {
    let all = PlayTools.Capability.allCases
    return (0..<(1 << all.count)).map { mask in Set(all.enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element)) }
}()

@Suite("Account tools", .serialized)
struct AccountToolTests {

    @Test("play_list_users lists users with account-wide and per-app permissions, and pages")
    func listUsers() async throws {
        let log = AccountLog()
        let result = try await call(
            "play_list_users", ["developerId": .string(developer), "pageSize": 25, "pageToken": "page-2"], capabilities: [],
            provider: accountProvider(log))
        let rendered = try text(of: result)
        #expect(rendered.contains("Users of developer account \(developer) (2 on this page)"))
        #expect(rendered.contains("- user@example.com  ACCESS_GRANTED  expires 2027-06-30T00:00:00Z"))
        #expect(rendered.contains("account-wide: CAN_VIEW_NON_FINANCIAL_DATA_GLOBAL"))
        #expect(rendered.contains("com.example.app: CAN_REPLY_TO_REVIEWS, CAN_VIEW_APP_QUALITY"))
        #expect(rendered.contains("owner@example.com  ACCESS_GRANTED  (partial"))
        #expect(rendered.contains("pageToken next-1"))
        let output = try structured(ToolOutput.Users.self, of: result)
        #expect(output.developerId == developer)
        #expect(output.users.count == 2)
        #expect(output.users.first?.grants?.first?.appLevelPermissions == ["CAN_REPLY_TO_REVIEWS", "CAN_VIEW_APP_QUALITY"])
        #expect(output.nextPageToken == "next-1")
        #expect(log.last?.method == "GET")
        #expect(log.last?.path == "\(developers)/users")
        #expect(log.last?.query == "pageSize=25&pageToken=page-2")
    }

    @Test("play_list_users caps the grants shown per user and says how many more there are")
    func listUsersCapsGrants() async throws {
        let grants = (0..<25).map { #"{"packageName":"com.example.app\#($0)","appLevelPermissions":["CAN_VIEW_APP_QUALITY"]}"# }
        let provider = accountProvider(AccountLog()) { _ in
            (200, #"{"users":[{"email":"user@example.com","grants":[\#(grants.joined(separator: ","))]}]}"#)
        }
        let result = try await call("play_list_users", ["developerId": .string(developer)], capabilities: [], provider: provider)
        let rendered = try text(of: result)
        #expect(rendered.contains("+5 more apps"))
        #expect(rendered.contains("account-wide: none"))
        #expect(!rendered.contains("pageToken"))
        #expect(try structured(ToolOutput.Users.self, of: result).users.first?.grants?.count == 25)
        let empty = try await call(
            "play_list_users", ["developerId": .string(developer)], capabilities: [],
            provider: accountProvider(AccountLog()) { _ in (200, "{}") })
        #expect(try text(of: empty).contains("No users returned"))
    }

    @Test("play_list_users refuses a non-numeric developer id or an out-of-range page size before any request")
    func listUsersValidation() async throws {
        let log = AccountLog()
        for arguments: [String: Value] in [
            ["developerId": "12/../34"], ["developerId": "abc"], [:], ["developerId": .string(developer), "pageSize": 0],
            ["developerId": .string(developer), "pageSize": 1_001], ["developerId": .string(developer), "pageSize": "many"],
        ] {
            await #expect(throws: GoogleAPIError.self, "\(arguments)") {
                _ = try await call("play_list_users", arguments, capabilities: [], provider: accountProvider(log))
            }
        }
        #expect(log.all.isEmpty)
    }

    @Test("a Google error naming the user shows only the abbreviated address")
    func errorRedaction() async throws {
        let provider = accountProvider(AccountLog()) { _ in
            (403, #"{"error":{"message":"The caller cannot manage user@example.com","status":"PERMISSION_DENIED"}}"#)
        }
        let message = await failure(
            "play_manage_user",
            ["developerId": .string(developer), "email": .string(email), "action": "remove", "confirm": true], provider: provider)
        let text = try #require(message)
        #expect(text.contains("403"))
        #expect(!text.contains(email))
        #expect(text.contains("u…@example.com"))
    }

    @Test("play_manage_user invite sends the permissions and expiry, and refuses without confirm naming the person and change")
    func invite() async throws {
        let log = AccountLog()
        let expiry = futureTime()
        var arguments: [String: Value] = [
            "developerId": .string(developer), "email": .string(email), "action": "invite",
            "developerAccountPermissions": ["CAN_MANAGE_PERMISSIONS_GLOBAL", "CAN_REPLY_TO_REVIEWS_GLOBAL"],
            "expirationTime": .string(expiry),
        ]
        let refusal = try #require(await failure("play_manage_user", arguments, provider: accountProvider(log)))
        #expect(refusal.contains("invites user@example.com to developer account \(developer)"))
        #expect(refusal.contains("[CAN_MANAGE_PERMISSIONS_GLOBAL, CAN_REPLY_TO_REVIEWS_GLOBAL]"))
        #expect(refusal.contains("admin"))
        #expect(refusal.contains(expiry))
        #expect(refusal.contains("Pass confirm: true"))
        #expect(log.all.isEmpty)

        arguments["confirm"] = true
        let result = try await call("play_manage_user", arguments, provider: accountProvider(log))
        #expect(try text(of: result).contains("Invited user@example.com"))
        let output = try structured(ToolOutput.AccountWrite.self, of: result)
        #expect(output.resource == "user" && output.action == "invite" && output.email == email)
        #expect(output.user?.accessState == "ACCESS_GRANTED")
        #expect(log.all.count == 1)
        #expect(log.last?.method == "POST")
        #expect(log.last?.path == "\(developers)/users")
        let body = try #require(try log.last?.json())
        #expect(body["developerAccountPermissions"] as? [String] == ["CAN_MANAGE_PERMISSIONS_GLOBAL", "CAN_REPLY_TO_REVIEWS_GLOBAL"])
        #expect(body["expirationTime"] as? String == expiry)
    }

    @Test("play_manage_user update patches permissions or expiry with the right mask")
    func update() async throws {
        let log = AccountLog()
        let base: [String: Value] = ["developerId": .string(developer), "email": .string(email), "action": "update", "confirm": true]
        _ = try await call(
            "play_manage_user", base.merging(["clearDeveloperAccountPermissions": true, "removeExpiration": true]) { $1 },
            provider: accountProvider(log))
        #expect(log.last?.method == "PATCH")
        #expect(log.last?.path == "\(developers)/users/\(email)")
        #expect(log.last?.query == "updateMask=developerAccountPermissions%2CexpirationTime")
        let body = try #require(try log.last?.json())
        #expect(body["developerAccountPermissions"] as? [String] == [])
        #expect(body["expirationTime"] == nil)

        var unconfirmed = base
        unconfirmed.removeValue(forKey: "confirm")
        unconfirmed["developerAccountPermissions"] = ["CAN_VIEW_APP_QUALITY_GLOBAL"]
        let refusal = try #require(await failure("play_manage_user", unconfirmed, provider: accountProvider(log)))
        #expect(refusal.contains("replaces the account-wide permissions of user@example.com"))
        #expect(refusal.contains("[CAN_VIEW_APP_QUALITY_GLOBAL]"))
        #expect(log.all.count == 1)
    }

    @Test("play_manage_user remove deletes the user after a confirmation naming them")
    func remove() async throws {
        let log = AccountLog()
        let arguments: [String: Value] = ["developerId": .string(developer), "email": .string(email), "action": "remove"]
        let refusal = try #require(await failure("play_manage_user", arguments, provider: accountProvider(log)))
        #expect(refusal.contains("removes user@example.com from developer account \(developer)"))
        #expect(log.all.isEmpty)
        let result = try await call("play_manage_user", arguments.merging(["confirm": true]) { $1 }, provider: accountProvider(log))
        #expect(try text(of: result).contains("Removed user@example.com"))
        #expect(log.all.map(\.method) == ["DELETE"])
        #expect(log.last?.path == "\(developers)/users/\(email)")
    }

    @Test(
        "play_manage_user refuses bad arguments before any request",
        arguments: [
            (["action": "invite", "developerAccountPermissions": ["CAN_DO_EVERYTHING"]], "cannot be granted"),
            (["action": "invite", "developerAccountPermissions": ["CAN_SEE_ALL_APPS"]], "cannot be granted"),
            (
                ["action": "invite", "developerAccountPermissions": ["CAN_REPLY_TO_REVIEWS_GLOBAL", "CAN_REPLY_TO_REVIEWS_GLOBAL"]],
                "more than once"
            ),
            (["action": "invite", "expirationTime": "2020-01-01T00:00:00Z"], "not in the future"),
            (["action": "invite", "expirationTime": "tomorrow"], "RFC 3339"),
            (["action": "invite", "removeExpiration": true], "does not take removeExpiration"),
            (["action": "update"], "Nothing to update"),
            (
                [
                    "action": "update", "developerAccountPermissions": ["CAN_REPLY_TO_REVIEWS_GLOBAL"],
                    "clearDeveloperAccountPermissions": true,
                ], "not both"
            ),
            (["action": "update", "removeExpiration": true, "expirationTime": "2099-01-01T00:00:00Z"], "not both"),
            (
                ["action": "remove", "developerAccountPermissions": ["CAN_REPLY_TO_REVIEWS_GLOBAL"]],
                "does not take developerAccountPermissions"
            ),
            (["action": "remove", "packageName": "com.example.app"], "takes no packageName"),
            (["action": "delete"], "Invalid action"),
            (["action": "remove", "email": "not-an-email"], "not an email address"),
            (["action": "remove", "email": "a/b@example.com"], "not an email address"),
            (["action": "remove", "developerId": "dev-1"], "numeric id"),
        ] as [([String: Value], String)])
    func userValidation(extra: [String: Value], expected: String) async throws {
        let log = AccountLog()
        var arguments: [String: Value] = ["developerId": .string(developer), "email": .string(email), "confirm": true]
        arguments.merge(extra) { $1 }
        let message = try #require(await failure("play_manage_user", arguments, provider: accountProvider(log)))
        #expect(message.contains(expected), "\(message)")
        #expect(log.all.isEmpty)
    }

    @Test("play_manage_user_grant grants, updates, and revokes one app's permissions")
    func grants() async throws {
        let log = AccountLog()
        let base: [String: Value] = [
            "developerId": .string(developer), "email": .string(email), "packageName": "com.example.app", "confirm": true,
        ]
        let granted = try await call(
            "play_manage_user_grant", base.merging(["action": "grant", "appLevelPermissions": ["CAN_VIEW_APP_QUALITY"]]) { $1 },
            provider: accountProvider(log))
        #expect(try text(of: granted).contains("Granted user@example.com on com.example.app: [CAN_VIEW_APP_QUALITY]"))
        let output = try structured(ToolOutput.AccountWrite.self, of: granted)
        #expect(output.resource == "grant" && output.packageName == "com.example.app")
        #expect(output.grant?.appLevelPermissions == ["CAN_VIEW_APP_QUALITY"])
        #expect(log.last?.method == "POST")
        #expect(log.last?.path == "\(developers)/users/\(email)/grants")
        let body = try #require(try log.last?.json())
        #expect(body["packageName"] as? String == "com.example.app")

        _ = try await call(
            "play_manage_user_grant",
            base.merging(["action": "update", "appLevelPermissions": "CAN_REPLY_TO_REVIEWS,CAN_VIEW_APP_QUALITY"]) { $1 },
            provider: accountProvider(log))
        #expect(log.last?.method == "PATCH")
        #expect(log.last?.path == "\(developers)/users/\(email)/grants/com.example.app")
        #expect(log.last?.query == "updateMask=appLevelPermissions")

        _ = try await call("play_manage_user_grant", base.merging(["action": "revoke"]) { $1 }, provider: accountProvider(log))
        #expect(log.last?.method == "DELETE")
        #expect(log.last?.path == "\(developers)/users/\(email)/grants/com.example.app")
        #expect(log.all.count == 3)
    }

    @Test("play_manage_user_grant names the person, app, and permissions when refusing, and validates permissions")
    func grantRefusals() async throws {
        let log = AccountLog()
        let base: [String: Value] = ["developerId": .string(developer), "email": .string(email), "packageName": "com.example.app"]
        let refusal = try #require(
            await failure(
                "play_manage_user_grant", base.merging(["action": "grant", "appLevelPermissions": ["CAN_MANAGE_PERMISSIONS"]]) { $1 },
                provider: accountProvider(log)))
        #expect(refusal.contains("gives user@example.com these permissions on com.example.app"))
        #expect(refusal.contains("[CAN_MANAGE_PERMISSIONS]"))
        #expect(refusal.contains("admin on the app"))
        let revoke = try #require(
            await failure("play_manage_user_grant", base.merging(["action": "revoke"]) { $1 }, provider: accountProvider(log)))
        #expect(revoke.contains("removes all access user@example.com has to com.example.app"))
        for (extra, expected) in [
            (["action": "grant", "confirm": true] as [String: Value], "Missing required argument 'appLevelPermissions'"),
            (["action": "grant", "appLevelPermissions": ["CAN_ACCESS_APP"], "confirm": true], "cannot be granted"),
            (["action": "update", "appLevelPermissions": ["CAN_VIEW_APP_QUALITY_GLOBAL"], "confirm": true], "cannot be granted"),
            (["action": "revoke", "appLevelPermissions": ["CAN_VIEW_APP_QUALITY"], "confirm": true], "does not take appLevelPermissions"),
            (["action": "revoke", "packageName": "com/example", "confirm": true], "not a valid Android package name"),
        ] {
            let message = try #require(
                await failure("play_manage_user_grant", base.merging(extra) { $1 }, provider: accountProvider(log)))
            #expect(message.contains(expected), "\(message)")
        }
        #expect(log.all.isEmpty)
    }

    @Test("play_manage_app_signing enrolls an existing or new app and rotates a key, each in one POST")
    func appSigning() async throws {
        let certificate = try temporaryFile(pem, name: "cert.pem")
        let lineage = try temporaryFile(Data([0x01, 0x02]), name: "lineage")
        let log = AccountLog()
        let base: [String: Value] = ["packageName": "com.example.app", "cryptoKeyVersionResource": .string(kmsKey), "confirm": true]

        let existing = try await call(
            "play_manage_app_signing",
            base.merging(["action": "enrollApp", "enrollment": "existingApp", "uploadCertificatePath": .string(certificate)]) { $1 },
            provider: accountProvider(log))
        #expect(try text(of: existing).contains("Signing certificate SHA-256: 94:49:C7"))
        #expect(try text(of: existing).contains("Upload certificate SHA-256: AA:BB"))
        #expect(try text(of: existing).contains("cannot be undone through this server"))
        let output = try structured(ToolOutput.AppSigningWrite.self, of: existing)
        #expect(output.signingCertificate?.certificateHashSha256 == "94:49:C7")
        #expect(output.cryptoKeyVersionResource == kmsKey)
        #expect(log.last?.path == "/androidpublisher/v3/applications/com.example.app/appSigning:enrollApp")
        var body = try #require(try log.last?.json())
        #expect(body["enrollExistingApp"] != nil)
        #expect(body["pemUploadCertificate"] as? String == pem.base64EncodedString())

        _ = try await call(
            "play_manage_app_signing",
            base.merging(["action": "enrollApp", "enrollment": "newApp", "certificatePath": .string(certificate)]) { $1 },
            provider: accountProvider(log))
        body = try #require(try log.last?.json())
        #expect(body["enrollNewApp"] != nil)

        let rotated = try await call(
            "play_manage_app_signing",
            base.merging([
                "action": "rotateAppSigningKey", "certificatePath": .string(certificate), "lineagePath": .string(lineage),
                "keyRotationReason": "COMPROMISED_KEY",
            ]) { $1 },
            provider: accountProvider(log))
        #expect(try text(of: rotated).contains("New key certificate SHA-256: AB:CD"))
        #expect(try structured(ToolOutput.AppSigningWrite.self, of: rotated).rotatedKeyCertificate?.certificateHashSha256 == "AB:CD")
        #expect(log.last?.path == "/androidpublisher/v3/applications/com.example.app/appSigning:rotateAppSigningKey")
        body = try #require(try log.last?.json())
        #expect(body["keyRotationReason"] as? String == "COMPROMISED_KEY")
        #expect(log.all.map(\.method) == ["POST", "POST", "POST"])
    }

    @Test("play_manage_app_signing checks its key, files, and arguments, and names the change when refusing")
    func appSigningRefusals() async throws {
        let certificate = try temporaryFile(pem, name: "cert.pem")
        let notPEM = try temporaryFile(Data("hello".utf8), name: "cert.pem")
        let log = AccountLog()
        let base: [String: Value] = ["packageName": "com.example.app", "cryptoKeyVersionResource": .string(kmsKey)]
        let refusal = try #require(
            await failure(
                "play_manage_app_signing", base.merging(["action": "enrollApp", "enrollment": "existingApp"]) { $1 },
                provider: accountProvider(log)))
        #expect(refusal.contains("enrolls com.example.app (existingApp) in Play App Signing"))
        #expect(refusal.contains(kmsKey))
        #expect(refusal.contains("cannot be undone through this server"))
        let rotation = try #require(
            await failure(
                "play_manage_app_signing",
                base.merging([
                    "action": "rotateAppSigningKey", "certificatePath": .string(certificate), "lineagePath": .string(certificate),
                    "keyRotationReason": "OTHER",
                ]) { $1 }, provider: accountProvider(log)))
        #expect(rotation.contains("rotates the app signing key of com.example.app"))
        #expect(rotation.contains("(OTHER)"))
        for (extra, expected) in [
            (["action": "enrollApp"] as [String: Value], "'enrollment'"),
            (["action": "enrollApp", "enrollment": "newApp"], "'certificatePath'"),
            (
                ["action": "enrollApp", "enrollment": "existingApp", "certificatePath": .string(certificate)],
                "does not take certificatePath"
            ),
            (["action": "enrollApp", "enrollment": "newApp", "certificatePath": .string(notPEM)], "not a PEM certificate"),
            (["action": "enrollApp", "enrollment": "newApp", "certificatePath": "relative/cert.pem"], "absolute path"),
            (
                ["action": "enrollApp", "enrollment": "existingApp", "cryptoKeyVersionResource": "projects/p"],
                "not a Cloud KMS key version"
            ),
            (
                ["action": "rotateAppSigningKey", "certificatePath": .string(certificate), "lineagePath": .string(certificate)],
                "keyRotationReason"
            ),
            (
                [
                    "action": "rotateAppSigningKey", "certificatePath": .string(certificate),
                    "keyRotationReason": "KEY_ROTATION_REASON_UNSPECIFIED",
                    "lineagePath": .string(certificate),
                ],
                "Invalid keyRotationReason"
            ),
            (["action": "rotateAppSigningKey", "keyRotationReason": "OTHER", "certificatePath": .string(certificate)], "'lineagePath'"),
            (["action": "rotateAppSigningKey", "keyRotationReason": "OTHER", "enrollment": "newApp"], "does not take enrollment"),
        ] {
            var arguments = base.merging(extra) { $1 }
            arguments["confirm"] = true
            let message = try #require(await failure("play_manage_app_signing", arguments, provider: accountProvider(log)))
            #expect(message.contains(expected), "\(message)")
        }
        #expect(log.all.isEmpty)
    }

    @Test("account tools are not edit-scoped, repeat Google's signing warning, and tell the agent to act only on request")
    func descriptions() throws {
        for tool in ["play_manage_user", "play_manage_user_grant", "play_manage_app_signing"] {
            let spec = try #require(PlayTools.allSpecs.first { $0.name == tool })
            #expect(!spec.isReadOnly)
            #expect(spec.requiredCapabilities == [.writes, .accountAdmin])
            #expect(Set(spec.arguments.map(\.name)).isDisjoint(with: PlayTools.commitArguments.map(\.name)))
            #expect(spec.description.contains("explicitly asks"))
            #expect(spec.arguments.contains { $0.name == "confirm" })
        }
        let signing = try #require(PlayTools.allSpecs.first { $0.name == "play_manage_app_signing" })
        #expect(signing.description.contains("NOT for standard Play App Signing"))
        #expect(signing.description.contains("self-hosted Google Cloud KMS key"))
        #expect(signing.description.contains("cannot be undone through this server"))
        let list = try #require(PlayTools.allSpecs.first { $0.name == "play_list_users" })
        #expect(list.isReadOnly && list.requiredCapabilities.isEmpty)
        let user = try #require(PlayTools.allSpecs.first { $0.name == "play_manage_user" })
        let schema = try #require(user.tool.inputSchema.objectValue?["properties"]?.objectValue)
        let items = schema["developerAccountPermissions"]?.objectValue?["items"]?.objectValue
        #expect(items?["enum"]?.arrayValue?.count == GooglePlayDeveloperAccountPermission.grantable.count)
    }
}

@Suite("Account administration gate", .serialized)
struct AccountToolGateTests {

    static let accountWrites = ["play_manage_user", "play_manage_user_grant", "play_manage_app_signing"]
    static let purchaseWrites = [
        "play_manage_order", "play_manage_product_purchase", "play_manage_subscription_purchase", "play_manage_subscriber_plan",
        "play_manage_external_transaction",
    ]

    @Test("every combination of the three switches advertises exactly the tools whose switches are all on", arguments: combinations)
    func advertised(capabilities: Set<PlayTools.Capability>) {
        let names = Set(PlayTools.specs(enabled: capabilities).map(\.name))
        let writes = capabilities.contains(.writes)
        for tool in Self.accountWrites {
            #expect(names.contains(tool) == (writes && capabilities.contains(.accountAdmin)), "\(tool) with \(capabilities)")
        }
        for tool in Self.purchaseWrites {
            #expect(names.contains(tool) == (writes && capabilities.contains(.purchaseWrites)), "\(tool) with \(capabilities)")
        }
        #expect(names.contains("play_list_users"))
        for spec in PlayTools.writeSpecs where spec.requiredCapabilities == [.writes] {
            #expect(names.contains(spec.name) == writes, "\(spec.name) with \(capabilities)")
        }
        for spec in PlayTools.readSpecs {
            #expect(names.contains(spec.name))
        }
        let legacy = Set(PlayTools.specs(writesEnabled: writes).map(\.name))
        #expect(legacy == names.subtracting(Self.accountWrites).subtracting(Self.purchaseWrites))
    }

    @Test(
        "a direct call to an account write is refused, naming each missing variable, unless both switches are on",
        arguments: combinations)
    func directCalls(capabilities: Set<PlayTools.Capability>) async throws {
        let open = capabilities.contains(.writes) && capabilities.contains(.accountAdmin)
        for (tool, arguments) in try validWrites() {
            let log = AccountLog()
            do {
                _ = try await call(tool, arguments, capabilities: capabilities, provider: accountProvider(log))
                Issue.record("\(tool) should be refused (no confirm, or gated)")
            } catch let error as GoogleAPIError {
                let message = error.localizedDescription
                #expect(message.contains("GOOGLE_PLAY_ENABLE_WRITES") == !capabilities.contains(.writes), "\(tool): \(message)")
                #expect(
                    message.contains("GOOGLE_PLAY_ENABLE_ACCOUNT_ADMIN") == !capabilities.contains(.accountAdmin), "\(tool): \(message)")
                #expect(!message.contains("GOOGLE_PLAY_ENABLE_PURCHASE_WRITES"), "\(tool): \(message)")
                #expect(message.contains("Pass confirm: true") == open, "\(tool): \(message)")
            }
            #expect(log.all.isEmpty)
        }
    }

    @Test("with both switches and confirm, each account write sends exactly one request")
    func confirmedWritesSendOneRequest() async throws {
        for (tool, arguments) in try validWrites() {
            let log = AccountLog()
            var confirmed = arguments
            confirmed["confirm"] = true
            _ = try await call(tool, confirmed, provider: accountProvider(log))
            #expect(log.all.count == 1, "\(tool)")
            #expect(log.last?.method != "GET", "\(tool)")
        }
    }

    @Test("the purchase switch neither enables nor is needed for account writes")
    func purchaseSwitchIsIndependent() async throws {
        let withPurchase = Set(PlayTools.specs(enabled: [.writes, .purchaseWrites]).map(\.name))
        #expect(withPurchase.isDisjoint(with: Self.accountWrites))
        let withAccount = Set(PlayTools.specs(enabled: [.writes, .accountAdmin]).map(\.name))
        #expect(withAccount.isSuperset(of: Self.accountWrites))
        #expect(withAccount.isDisjoint(with: Self.purchaseWrites))
        let log = AccountLog()
        let arguments: [String: Value] = [
            "developerId": .string(developer), "email": .string(email), "action": "remove", "confirm": true,
        ]
        _ = try await call("play_manage_user", arguments, capabilities: [.writes, .accountAdmin], provider: accountProvider(log))
        #expect(log.all.count == 1)
    }
}
