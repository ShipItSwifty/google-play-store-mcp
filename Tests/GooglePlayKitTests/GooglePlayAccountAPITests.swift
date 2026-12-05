import Foundation
import GoogleAuthKit
import Synchronization
import Testing

@testable import GooglePlayKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let developer = "1234567890123456789"
private let email = "user@example.com"
private let developers = "/androidpublisher/v3/developers/\(developer)"
private let kmsKey = "projects/example-project/locations/global/keyRings/signing/cryptoKeys/app/cryptoKeyVersions/1"

/// A client whose every request is answered by `respond`, and the requests it recorded.
private struct Recorder {
    let client: GooglePlayClient
    let sessionID: String

    init(_ json: String = "{}", status: Int = 200) {
        self.init { _ in .json(json, statusCode: status) }
    }

    init(respond: @escaping MockURLProtocol.Handler) {
        let (session, sessionID) = makeMockSession(handler: respond)
        client = GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .immediate)
        self.sessionID = sessionID
    }

    var requests: [RecordedRequest] { MockURLProtocol.requests(for: sessionID) }

    var last: RecordedRequest? { requests.last }

    func lastBody() throws -> [String: Any] {
        let data = try #require(last?.body)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private let userJSON = """
    {"name":"developers/1234567890123456789/users/user@example.com","email":"user@example.com",
     "accessState":"ACCESS_GRANTED","expirationTime":"2027-06-30T00:00:00Z",
     "developerAccountPermissions":["CAN_VIEW_NON_FINANCIAL_DATA_GLOBAL","CAN_SOMETHING_NEW_GLOBAL"],
     "grants":[{"name":"developers/1234567890123456789/users/user@example.com/grants/com.example.app",
       "packageName":"com.example.app","appLevelPermissions":["CAN_REPLY_TO_REVIEWS"]}],
     "partial":false,"futureField":{"kept":false}}
    """

/// A temporary file holding `contents`, removed when the test ends.
private func temporaryFile(_ contents: Data, name: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(name)
    try contents.write(to: url)
    return url
}

private let pem = Data("-----BEGIN CERTIFICATE-----\nMIIBexample\n-----END CERTIFICATE-----\n".utf8)

@Suite("Account models and identifiers")
struct GooglePlayAccountModelTests {

    @Test("a user decodes with unknown permissions and fields, and keeps its grants")
    func userDecoding() throws {
        let user = try JSONDecoder().decode(GooglePlayUser.self, from: Data(userJSON.utf8))
        #expect(user.email == email)
        #expect(user.accessState == "ACCESS_GRANTED")
        #expect(user.developerAccountPermissions == ["CAN_VIEW_NON_FINANCIAL_DATA_GLOBAL", "CAN_SOMETHING_NEW_GLOBAL"])
        #expect(user.grants?.first?.packageName == "com.example.app")
        #expect(user.partial == false)
        #expect(try JSONDecoder().decode(GooglePlayUser.self, from: Data("{}".utf8)) == GooglePlayUser())
    }

    @Test("the grantable permissions are Google's enums without the unspecified and deprecated values")
    func grantablePermissions() {
        let developer = GooglePlayDeveloperAccountPermission.grantable.map(\.rawValue)
        #expect(developer.count == 18)
        #expect(!developer.contains("CAN_SEE_ALL_APPS"))
        #expect(!developer.contains("CAN_CHANGE_MANAGED_PLAY_SETTING_GLOBAL"))
        #expect(developer.contains("CAN_MANAGE_PERMISSIONS_GLOBAL"))
        let app = GooglePlayAppLevelPermission.grantable.map(\.rawValue)
        #expect(app.count == 13)
        #expect(!app.contains("CAN_ACCESS_APP"))
        #expect(app.contains("CAN_MANAGE_DEEPLINKS"))
        for permission in GooglePlayDeveloperAccountPermission.allCases { #expect(!permission.summary.isEmpty) }
        for permission in GooglePlayAppLevelPermission.allCases { #expect(!permission.summary.isEmpty) }
    }

    @Test("abbreviatedEmail keeps the first character and the domain")
    func abbreviatedEmail() {
        #expect(GooglePlayClient.abbreviatedEmail(email) == "u…@example.com")
        #expect(GooglePlayClient.abbreviatedEmail("@example.com") == GooglePlayClient.abbreviatedIdentifier("@example.com"))
        #expect(GooglePlayClient.abbreviatedEmail("no-at-sign") == "no-at…")
    }

    @Test(
        "userSegment accepts an email address and refuses anything that could leave its path segment",
        arguments: [
            "a/b@example.com", "user@example.com?x", "user@example.com#x", "..", ".", "", "user@example.com/..", "a:b@example.com",
            "user@@example.com", "user@example", "user name@example.com", "user@example.com%2F", "user@.example.com",
        ])
    func userSegmentRefuses(value: String) {
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayClient.userSegment(value) }
    }

    @Test("userSegment leaves an ordinary address unchanged and names a refused one only by its abbreviation")
    func userSegment() throws {
        #expect(try GooglePlayClient.userSegment(email) == email)
        #expect(try GooglePlayClient.userSegment("first.last+play@example.co.uk") == "first.last+play@example.co.uk")
        do {
            _ = try GooglePlayClient.userSegment("someone/else@example.com")
            Issue.record("Expected a refusal")
        } catch let error as GoogleAPIError {
            #expect(!error.localizedDescription.contains("someone/else"))
            #expect(error.localizedDescription.contains("s…@example.com"))
        }
    }

    @Test("loggablePath hides the email address after users/")
    func loggablePath() {
        #expect(
            GooglePlayClient.loggablePath("/androidpublisher/v3/developers/1/users/user@example.com/grants/com.example.app")
                == "/androidpublisher/v3/developers/1/users/…/grants/com.example.app")
        #expect(
            GooglePlayClient.loggablePath("/androidpublisher/v3/developers/1/users?pageSize=5") == "/androidpublisher/v3/developers/1/users"
        )
        #expect(
            GooglePlayClient.loggablePath("/androidpublisher/v3/developers/1/users/user%40example.com")
                == "/androidpublisher/v3/developers/1/users/…")
    }

    @Test("validatedKmsKeyVersion accepts a key version and refuses anything else")
    func kmsKeyVersion() throws {
        #expect(try GooglePlayClient.validatedKmsKeyVersion(kmsKey) == kmsKey)
        for bad in [
            "", "projects/p", "projects/p/locations/l/keyRings/r/cryptoKeys/k",
            "projects/p/locations/l/keyRings/r/cryptoKeys/k/cryptoKeyVersions/",
            "projects/p/locations/l/keyRings/r/cryptoKeys/k/cryptoKeyVersions/1/extra/2",
            "projects/p/locations/l/keyRings/r/cryptoKeys/../cryptoKeyVersions/1",
            "projects/p/locations/l/keyRings/r/keys/k/cryptoKeyVersions/1",
            "projects/p p/locations/l/keyRings/r/cryptoKeys/k/cryptoKeyVersions/1",
        ] {
            #expect(throws: GoogleAPIError.self, "\(bad)") { _ = try GooglePlayClient.validatedKmsKeyVersion(bad) }
        }
    }

    @Test("PEM certificates and lineages are read with size and format checks")
    func signingFiles() throws {
        let certificate = try temporaryFile(pem, name: "cert.pem")
        #expect(try GooglePlayClient.pemCertificate(at: certificate) == pem)
        let notPEM = try temporaryFile(Data("hello".utf8), name: "cert.pem")
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayClient.pemCertificate(at: notPEM) }
        let empty = try temporaryFile(Data(), name: "empty.pem")
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayClient.pemCertificate(at: empty) }
        let large = try temporaryFile(Data(count: GooglePlayClient.pemCertificateByteLimit + 1), name: "large.pem")
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayClient.pemCertificate(at: large) }
        #expect(throws: GoogleAPIError.self) {
            _ = try GooglePlayClient.pemCertificate(at: URL(fileURLWithPath: "/nonexistent/cert.pem"))
        }

        let lineage = try temporaryFile(Data([0x00, 0x01, 0x02]), name: "lineage")
        #expect(try GooglePlayClient.signingCertificateLineage(at: lineage) == Data([0x00, 0x01, 0x02]))
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayClient.signingCertificateLineage(at: empty) }
        let tooLarge = try temporaryFile(Data(count: GooglePlayClient.signingLineageByteLimit + 1), name: "lineage")
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayClient.signingCertificateLineage(at: tooLarge) }
    }
}

@Suite("Account API", .serialized)
struct GooglePlayAccountAPITests {

    @Test("listUsers GETs one page of the account's users")
    func listUsers() async throws {
        let recorder = Recorder(#"{"users":[\#(userJSON)],"nextPageToken":"next-1"}"#)
        let page = try await recorder.client.listUsers(developerId: developer, pageSize: 50, pageToken: "tok/1")
        #expect(page.items.map(\.email) == [email])
        #expect(page.nextPageToken == "next-1")
        #expect(recorder.last?.method == "GET")
        #expect(recorder.last?.path == "\(developers)/users")
        #expect(recorder.last?.query == "pageSize=50&pageToken=tok%2F1")

        let empty = Recorder("{}")
        let none = try await empty.client.listUsers(developerId: developer)
        #expect(none.items.isEmpty && none.nextPageToken == nil)
        #expect(empty.last?.query == nil)
    }

    @Test("createUser POSTs the user with its name, email, permissions, and expiry")
    func createUser() async throws {
        let recorder = Recorder(userJSON)
        let user = try await recorder.client.createUser(
            developerId: developer, email: email, developerAccountPermissions: [.canReplyToReviewsGlobal],
            expirationTime: "2027-06-30T00:00:00Z")
        #expect(user.email == email)
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.path == "\(developers)/users")
        let body = try recorder.lastBody()
        #expect(body["name"] as? String == "developers/\(developer)/users/\(email)")
        #expect(body["email"] as? String == email)
        #expect(body["developerAccountPermissions"] as? [String] == ["CAN_REPLY_TO_REVIEWS_GLOBAL"])
        #expect(body["expirationTime"] as? String == "2027-06-30T00:00:00Z")

        let bare = Recorder(userJSON)
        _ = try await bare.client.createUser(developerId: developer, email: email)
        let bareBody = try bare.lastBody()
        #expect(bareBody["developerAccountPermissions"] == nil)
        #expect(bareBody["expirationTime"] == nil)
    }

    @Test("a refused email or developer id sends nothing")
    func refusedIdentifiers() async throws {
        let recorder = Recorder(userJSON)
        await #expect(throws: GoogleAPIError.self) {
            _ = try await recorder.client.createUser(developerId: developer, email: "a/b@example.com")
        }
        await #expect(throws: GoogleAPIError.self) {
            try await recorder.client.deleteUser(developerId: "12:delete", email: email)
        }
        await #expect(throws: GoogleAPIError.self) {
            _ = try await recorder.client.listUsers(developerId: "..")
        }
        #expect(recorder.requests.isEmpty)
    }

    @Test("updateUser PATCHes only the fields given, naming them in the update mask")
    func updateUser() async throws {
        let recorder = Recorder(userJSON)
        _ = try await recorder.client.updateUser(
            developerId: developer, email: email, developerAccountPermissions: [.canViewAppQualityGlobal],
            expiration: .at("2027-06-30T00:00:00Z"))
        #expect(recorder.last?.method == "PATCH")
        #expect(recorder.last?.path == "\(developers)/users/\(email)")
        #expect(recorder.last?.encodedPath == "\(developers)/users/\(email)")
        #expect(recorder.last?.query == "updateMask=developerAccountPermissions%2CexpirationTime")
        var body = try recorder.lastBody()
        #expect(body["name"] as? String == "developers/\(developer)/users/\(email)")
        #expect(body["email"] == nil)
        #expect(body["developerAccountPermissions"] as? [String] == ["CAN_VIEW_APP_QUALITY_GLOBAL"])
        #expect(body["expirationTime"] as? String == "2027-06-30T00:00:00Z")

        _ = try await recorder.client.updateUser(developerId: developer, email: email, expiration: .never)
        #expect(recorder.last?.query == "updateMask=expirationTime")
        body = try recorder.lastBody()
        #expect(body["expirationTime"] == nil)
        #expect(body["developerAccountPermissions"] == nil)

        _ = try await recorder.client.updateUser(developerId: developer, email: email, developerAccountPermissions: [])
        #expect(recorder.last?.query == "updateMask=developerAccountPermissions")
        body = try recorder.lastBody()
        #expect(body["developerAccountPermissions"] as? [String] == [])

        await #expect(throws: GoogleAPIError.self) {
            _ = try await recorder.client.updateUser(developerId: developer, email: email)
        }
        #expect(recorder.requests.count == 3)
    }

    @Test("deleteUser DELETEs the user and is retried on a transient failure")
    func deleteUser() async throws {
        let attempts = AttemptCounter()
        let recorder = Recorder { _ in attempts.next() == 1 ? .error(statusCode: 503) : .empty() }
        try await recorder.client.deleteUser(developerId: developer, email: email)
        #expect(recorder.requests.map(\.method) == ["DELETE", "DELETE"])
        #expect(recorder.last?.path == "\(developers)/users/\(email)")
    }

    @Test("createGrant POSTs a grant under the user; updateGrant PATCHes its permissions; deleteGrant DELETEs it")
    func grants() async throws {
        let grantJSON =
            #"{"name":"developers/1/users/u/grants/com.example.app","packageName":"com.example.app","appLevelPermissions":["CAN_VIEW_APP_QUALITY"]}"#
        let recorder = Recorder(grantJSON)
        let grant = try await recorder.client.createGrant(
            developerId: developer, email: email, packageName: "com.example.app", appLevelPermissions: [.canViewAppQuality])
        #expect(grant.appLevelPermissions == ["CAN_VIEW_APP_QUALITY"])
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.path == "\(developers)/users/\(email)/grants")
        var body = try recorder.lastBody()
        #expect(body["name"] as? String == "developers/\(developer)/users/\(email)/grants/com.example.app")
        #expect(body["packageName"] as? String == "com.example.app")
        #expect(body["appLevelPermissions"] as? [String] == ["CAN_VIEW_APP_QUALITY"])

        _ = try await recorder.client.updateGrant(
            developerId: developer, email: email, packageName: "com.example.app",
            appLevelPermissions: [.canReplyToReviews, .canViewAppQuality])
        #expect(recorder.last?.method == "PATCH")
        #expect(recorder.last?.path == "\(developers)/users/\(email)/grants/com.example.app")
        #expect(recorder.last?.query == "updateMask=appLevelPermissions")
        body = try recorder.lastBody()
        #expect(body["appLevelPermissions"] as? [String] == ["CAN_REPLY_TO_REVIEWS", "CAN_VIEW_APP_QUALITY"])
        #expect(body["packageName"] == nil)

        let deleted = Recorder { _ in .empty() }
        try await deleted.client.deleteGrant(developerId: developer, email: email, packageName: "com.example.app")
        #expect(deleted.last?.method == "DELETE")
        #expect(deleted.last?.path == "\(developers)/users/\(email)/grants/com.example.app")
    }

    @Test("a grant's package name is one path segment")
    func grantPackageSegment() async throws {
        let recorder = Recorder { _ in .empty() }
        try await recorder.client.deleteGrant(developerId: developer, email: email, packageName: "a/../b?c#d")
        #expect(recorder.last?.encodedPath == "\(developers)/users/\(email)/grants/a%2F..%2Fb%3Fc%23d")
    }

    @Test("a failed account call is not retried when it is a POST or PATCH, and its error shows only the abbreviated email")
    func failedWriteIsRedacted() async throws {
        let recorder = Recorder { _ in
            .error(statusCode: 503, body: #"{"error":{"message":"user@example.com could not be updated"}}"#)
        }
        do {
            _ = try await recorder.client.createUser(developerId: developer, email: email)
            Issue.record("Expected a 503")
        } catch let error as GoogleAPIError {
            #expect(!error.localizedDescription.contains(email))
            #expect(error.localizedDescription.contains("u…@example.com"))
        }
        #expect(recorder.requests.count == 1)
        do {
            _ = try await recorder.client.updateGrant(
                developerId: developer, email: email, packageName: "com.example.app", appLevelPermissions: [.canReplyToReviews])
            Issue.record("Expected a 503")
        } catch let error as GoogleAPIError {
            #expect(!error.localizedDescription.contains(email))
        }
        #expect(recorder.requests.count == 2)
    }

    @Test("a malformed user response names the path without the email address")
    func decodingFailureIsRedacted() async throws {
        let recorder = Recorder("not json")
        do {
            _ = try await recorder.client.updateUser(developerId: developer, email: email, expiration: .never)
            Issue.record("Expected a decoding failure")
        } catch let error as GoogleAPIError {
            guard case .decodingFailed(let path, _, _) = error else {
                Issue.record("Expected .decodingFailed, got \(error)")
                return
            }
            #expect(path == "\(developers)/users/…")
            #expect(!error.localizedDescription.contains(email))
        }
    }

    @Test("enrollAppSigning POSTs the request with base64 certificates to appSigning:enrollApp")
    func enroll() async throws {
        let recorder = Recorder(
            #"{"signingCertificate":{"certificateHashSha256":"94:49"},"uploadCertificate":{"certificateHashSha1":"86:61"}}"#)
        let request = GooglePlayEnrollAppRequest(
            enrollNewApp: .init(cloudKmsKeyAndCert: .init(cloudKmsKey: .init(cryptoKeyVersionResource: kmsKey), pemCertificate: pem)),
            pemUploadCertificate: pem)
        let response = try await recorder.client.enrollAppSigning(packageName: "com.example.app", request: request)
        #expect(response.signingCertificate?.certificateHashSha256 == "94:49")
        #expect(response.uploadCertificate?.certificateHashSha1 == "86:61")
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.path == "/androidpublisher/v3/applications/com.example.app/appSigning:enrollApp")
        let body = try recorder.lastBody()
        let newApp = try #require(body["enrollNewApp"] as? [String: Any])
        let keyAndCert = try #require(newApp["cloudKmsKeyAndCert"] as? [String: Any])
        #expect((keyAndCert["cloudKmsKey"] as? [String: Any])?["cryptoKeyVersionResource"] as? String == kmsKey)
        #expect(keyAndCert["pemCertificate"] as? String == pem.base64EncodedString())
        #expect(body["pemUploadCertificate"] as? String == pem.base64EncodedString())
        #expect(body["enrollExistingApp"] == nil)

        let existing = Recorder(#"{"signingCertificate":{}}"#)
        _ = try await existing.client.enrollAppSigning(
            packageName: "com.example.app",
            request: GooglePlayEnrollAppRequest(enrollExistingApp: .init(cloudKmsKey: .init(cryptoKeyVersionResource: kmsKey))))
        let existingBody = try existing.lastBody()
        #expect(existingBody["enrollExistingApp"] != nil)
        #expect(existingBody["pemUploadCertificate"] == nil)
    }

    @Test("an enrollment with neither or both kinds, or a malformed key, sends nothing")
    func enrollRefusals() async throws {
        let recorder = Recorder("{}")
        let key = GooglePlayCloudKmsKey(cryptoKeyVersionResource: kmsKey)
        let both = GooglePlayEnrollAppRequest(
            enrollExistingApp: .init(cloudKmsKey: key),
            enrollNewApp: .init(cloudKmsKeyAndCert: .init(cloudKmsKey: key, pemCertificate: pem)))
        for request in [GooglePlayEnrollAppRequest(), both] {
            await #expect(throws: GoogleAPIError.self) {
                _ = try await recorder.client.enrollAppSigning(packageName: "com.example.app", request: request)
            }
        }
        let malformed = GooglePlayEnrollAppRequest(enrollExistingApp: .init(cloudKmsKey: .init(cryptoKeyVersionResource: "projects/p")))
        await #expect(throws: GoogleAPIError.self) {
            _ = try await recorder.client.enrollAppSigning(packageName: "com.example.app", request: malformed)
        }
        #expect(recorder.requests.isEmpty)
    }

    @Test("rotateAppSigningKey POSTs the rotated key, lineage, and reason, and is never retried")
    func rotate() async throws {
        let recorder = Recorder(#"{"rotatedKeyCertificate":{"certificateHashSha256":"AB:CD"}}"#)
        let lineage = Data([0x01, 0x02, 0x03])
        let request = GooglePlayRotateAppSigningKeyRequest(
            rotatedCloudKmsKey: .init(
                cloudKmsKeyAndCert: .init(cloudKmsKey: .init(cryptoKeyVersionResource: kmsKey), pemCertificate: pem),
                signingCertificateLineage: lineage),
            keyRotationReason: .routineKeyUpgrade)
        let response = try await recorder.client.rotateAppSigningKey(packageName: "com.example.app", request: request)
        #expect(response.rotatedKeyCertificate?.certificateHashSha256 == "AB:CD")
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.path == "/androidpublisher/v3/applications/com.example.app/appSigning:rotateAppSigningKey")
        let body = try recorder.lastBody()
        #expect(body["keyRotationReason"] as? String == "ROUTINE_KEY_UPGRADE")
        let rotated = try #require(body["rotatedCloudKmsKey"] as? [String: Any])
        #expect(rotated["signingCertificateLineage"] as? String == lineage.base64EncodedString())

        let failing = Recorder { _ in .error(statusCode: 503) }
        await #expect(throws: GoogleAPIError.self) {
            _ = try await failing.client.rotateAppSigningKey(packageName: "com.example.app", request: request)
        }
        #expect(failing.requests.count == 1)

        var empty = request
        empty.rotatedCloudKmsKey.signingCertificateLineage = Data()
        await #expect(throws: GoogleAPIError.self) {
            _ = try await failing.client.rotateAppSigningKey(packageName: "com.example.app", request: empty)
        }
        #expect(failing.requests.count == 1)
    }
}

/// Counts calls across the mock's handler invocations.
private final class AttemptCounter: Sendable {
    private let count = Mutex(0)

    func next() -> Int {
        count.withLock { value in
            value += 1
            return value
        }
    }
}
