import Foundation
import GoogleAuthKit
import Synchronization
import Testing

@testable import GooglePlayKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let api = "/androidpublisher/v3/applications/com.example.app"

private func makeClient(
    handler: @escaping MockURLProtocol.Handler
) -> (client: GooglePlayClient, sessionID: String) {
    let (session, sessionID) = makeMockSession(handler: handler)
    return (GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .immediate), sessionID)
}

/// The request body, read from the stream URLSession turns it into before a protocol sees it.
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

/// The path as sent, percent-escapes intact.
private func encodedPath(_ request: URLRequest) -> String {
    request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath } ?? ""
}

/// A recorded JSON body as a dictionary, so assertions do not depend on key order.
private func jsonBody(_ request: RecordedRequest) throws -> [String: Any] {
    let data = try #require(request.body)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

/// Answers the edit lifecycle and the store listing resources. `override` sees every request
/// first, by method and encoded path, and can answer it instead.
private func storeServer(
    listings: String = #"{"listings":[{"language":"en-US","title":"Example","fullDescription":"Long text"}]}"#,
    override: @escaping @Sendable (String, String) -> MockHTTPResponse? = { _, _ in nil }
) -> MockURLProtocol.Handler {
    let uploads = Mutex(0)
    return { request in
        let method = request.httpMethod ?? "GET"
        let path = encodedPath(request)
        if let answer = override(method, path) { return answer }
        switch method {
        case "POST" where path.hasSuffix("/edits"):
            return .json(#"{"id":"e1"}"#)
        case "POST" where path.hasSuffix(":commit"):
            return .json(#"{"id":"e1"}"#)
        case "POST" where path.contains("/upload/"):
            let count = uploads.withLock { value in
                value += 1
                return value
            }
            return .json(#"{"image":{"id":"img-\#(count)","sha256":"hash-\#(count)","url":"https://example.test/\#(count)"}}"#)
        case "DELETE":
            return .empty()
        case "GET" where path.hasSuffix("/listings"):
            return .json(listings)
        case "GET" where path.hasSuffix("/details"):
            return .json(#"{"defaultLanguage":"en-US","contactEmail":"support@example.com","futureField":1}"#)
        case "GET" where path.contains("/listings/") && path.hasSuffix("/phoneScreenshots"):
            return .json(#"{"images":[{"id":"s1","sha256":"a"},{"id":"s2","sha256":"b"}]}"#)
        case "GET" where path.contains("/listings/") && path.hasSuffix("/icon"):
            return .json(#"{"images":[{"id":"i1"}]}"#)
        case "GET" where path.contains("/listings/") && GooglePlayImageType.allCases.contains { path.hasSuffix("/\($0.rawValue)") }:
            return .json("{}")
        case "GET" where path.contains("/listings/"):
            let language = path.split(separator: "/").last.map(String.init) ?? ""
            return .json(#"{"language":"\#(language)","title":"Titel"}"#)
        case "PATCH", "PUT":
            return .json(bodyText(request) ?? "{}")
        default:
            return .error(statusCode: 404, body: "unexpected \(method) \(path)")
        }
    }
}

/// Writes `bytes` to a new temporary file named `name`, returning its URL.
private func temporaryFile(_ name: String, bytes: [UInt8]) throws -> URL {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent(name)
    try Data(bytes).write(to: file)
    return file
}

private let pngBytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D]
private let jpegBytes: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46]

@Suite("Path segments", .serialized)
struct GooglePlayPathSegmentTests {

    @Test(
        "identifiers Play issues are left unchanged",
        arguments: ["internal", "wear:production", "gp:AOq-1_x", "en-US", "412", "AbC_9-xyz", "v1.2", "~a"])
    func validValuesUnchanged(value: String) throws {
        #expect(try GooglePlayClient.pathSegment(value) == value)
    }

    @Test(
        "characters that could leave the segment are percent-encoded",
        arguments: [
            ("a/b", "a%2Fb"), ("a?b", "a%3Fb"), ("a#b", "a%23b"), ("../x", "..%2Fx"), ("%2F", "%252F"),
            ("a b", "a%20b"), ("\u{FC}", "%C3%BC"), ("a\\b", "a%5Cb"),
        ])
    func hostileValuesEncoded(value: String, expected: String) throws {
        #expect(try GooglePlayClient.pathSegment(value) == expected)
    }

    @Test("empty, '.' and '..' are refused, since no encoding stops a server normalizing them", arguments: ["", ".", ".."])
    func dotSegmentsRefused(value: String) {
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayClient.pathSegment(value, name: "track") }
    }

    @Test("existing requests are byte-identical for valid identifiers")
    func existingRequestsUnchanged() async throws {
        let (client, sessionID) = makeClient { request in
            let path = encodedPath(request)
            if path.hasSuffix(":reply") { return .json(#"{"result":{"replyText":"Thanks"}}"#) }
            if request.httpMethod == "DELETE" { return .empty() }
            if path.contains("/tracks/") { return .json(#"{"track":"wear:production"}"#) }
            return .json(#"{"id":"e1"}"#)
        }
        _ = try await client.getTrack(packageName: "com.example.app", track: "wear:production")
        _ = try await client.getEdit(packageName: "com.example.app", editId: "e1")
        _ = try await client.validateEdit(packageName: "com.example.app", editId: "e1")
        try await client.commitEdit(packageName: "com.example.app", editId: "e1")
        try await client.replyToReview(packageName: "com.example.app", reviewId: "gp:AOq-1_x", replyText: "Thanks")

        #expect(
            MockURLProtocol.requests(for: sessionID).map(\.encodedPath) == [
                "\(api)/edits", "\(api)/edits/e1/tracks/wear:production", "\(api)/edits/e1", "\(api)/edits/e1",
                "\(api)/edits/e1:validate", "\(api)/edits/e1:commit", "\(api)/reviews/gp:AOq-1_x:reply",
            ])
    }

    @Test("a track name cannot add segments, start a query, or end the path")
    func hostileTrackStaysOneSegment() async throws {
        let (client, sessionID) = makeClient { request in
            if request.httpMethod == "DELETE" { return .empty() }
            if request.httpMethod == "GET" { return .json(#"{"track":"x"}"#) }
            return .json(#"{"id":"e1"}"#)
        }
        _ = try await client.getTrack(packageName: "com.example.app", track: "../x?y#z")
        let get = try #require(MockURLProtocol.requests(for: sessionID).first { $0.method == "GET" })
        #expect(get.encodedPath == "\(api)/edits/e1/tracks/..%2Fx%3Fy%23z")
        #expect(get.query == nil)
    }

    @Test("an edit id from the server is encoded wherever it is interpolated")
    func hostileEditIdEncoded() async throws {
        let (client, sessionID) = makeClient { request in
            if request.httpMethod == "DELETE" { return .empty() }
            if request.httpMethod == "GET" { return .json("{}") }
            return .json(#"{"id":"e1/../x"}"#)
        }
        _ = try await client.releaseOverview(packageName: "com.example.app")
        let paths = MockURLProtocol.requests(for: sessionID).map(\.encodedPath)
        #expect(paths.contains("\(api)/edits/e1%2F..%2Fx/tracks"))
        #expect(paths.contains("\(api)/edits/e1%2F..%2Fx/bundles"))
        #expect(paths.last == "\(api)/edits/e1%2F..%2Fx")
    }

    @Test("a review id is encoded as one segment before :reply")
    func hostileReviewIdEncoded() async throws {
        let (client, sessionID) = makeClient { _ in .json("{}") }
        try await client.replyToReview(packageName: "com.example.app", reviewId: "r/../x?y#z", replyText: "Thanks")
        #expect(MockURLProtocol.requests(for: sessionID).first?.encodedPath == "\(api)/reviews/r%2F..%2Fx%3Fy%23z:reply")
    }

    @Test("a '..' track fails before any edit is opened")
    func dotTracksFailBeforeAnyRequest() async throws {
        let (client, sessionID) = makeClient { _ in .json(#"{"id":"e1"}"#) }
        await #expect(throws: GoogleAPIError.self) { _ = try await client.getTrack(packageName: "com.example.app", track: "..") }
        await #expect(throws: GoogleAPIError.self) {
            try await client.haltRollout(packageName: "com.example.app", track: ".")
        }
        await #expect(throws: GoogleAPIError.self) {
            try await client.promoteRelease(packageName: "com.example.app", fromTrack: "internal", toTrack: "..")
        }
        await #expect(throws: GoogleAPIError.self) {
            _ = try await client.trackAudience(packageName: "com.example.app", track: "..")
        }
        #expect(MockURLProtocol.requests(for: sessionID).isEmpty)
    }

    @Test("the upload service encodes the edit id in the upload path")
    func uploadServiceEncodesEditId() async throws {
        let file = try temporaryFile("app.aab", bytes: [1, 2, 3])
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (client, sessionID) = makeClient { request in
            let path = encodedPath(request)
            if path.contains("/upload/") { return .json(#"{"versionCode":7}"#) }
            if request.httpMethod == "PUT" { return .json(#"{"track":"internal"}"#) }
            return .json(#"{"id":"e/1"}"#)
        }
        let uploader = GooglePlayUploadService(client: client, packageName: "com.example.app")
        try await uploader.uploadAndRelease(aabPath: file.path, track: "internal")
        let paths = MockURLProtocol.requests(for: sessionID).map(\.encodedPath)
        #expect(paths.contains("/upload\(api)/edits/e%2F1/bundles"))
        #expect(paths.contains("\(api)/edits/e%2F1/tracks/internal"))
        #expect(paths.contains("\(api)/edits/e%2F1:commit"))
    }
}

@Suite("Google Play store listing primitives", .serialized)
struct GooglePlayStoreListingPrimitiveTests {

    @Test("listing methods use Google's paths, methods, and bodies")
    func listingRequests() async throws {
        let (client, sessionID) = makeClient(handler: storeServer())
        let listings = try await client.listListings(packageName: "com.example.app", editId: "e1")
        #expect(listings.first?.title == "Example")
        let one = try await client.getListing(packageName: "com.example.app", editId: "e1", language: "de-DE")
        #expect(one.language == "de-DE")
        _ = try await client.patchListing(
            packageName: "com.example.app", editId: "e1", language: "en-US",
            listing: GooglePlayListing(language: "en-US", title: "New"))
        _ = try await client.updateListing(
            packageName: "com.example.app", editId: "e1", language: "fr-FR",
            listing: GooglePlayListing(language: "fr-FR", shortDescription: "Court"))
        try await client.deleteListing(packageName: "com.example.app", editId: "e1", language: "fr-FR")
        try await client.deleteAllListings(packageName: "com.example.app", editId: "e1")

        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.map(\.method) == ["GET", "GET", "PATCH", "PUT", "DELETE", "DELETE"])
        #expect(
            requests.map(\.encodedPath) == [
                "\(api)/edits/e1/listings", "\(api)/edits/e1/listings/de-DE", "\(api)/edits/e1/listings/en-US",
                "\(api)/edits/e1/listings/fr-FR", "\(api)/edits/e1/listings/fr-FR", "\(api)/edits/e1/listings",
            ])
        #expect(try jsonBody(requests[2]) as? [String: String] == ["language": "en-US", "title": "New"])
        #expect(try jsonBody(requests[3]) as? [String: String] == ["language": "fr-FR", "shortDescription": "Court"])
        #expect(requests.allSatisfy { $0.query == nil })
    }

    @Test("image methods use Google's paths, and deleteall returns what was removed")
    func imageRequests() async throws {
        let (client, sessionID) = makeClient(
            handler: storeServer { method, path in
                method == "DELETE" && path.hasSuffix("/tvBanner") ? .json(#"{"deleted":[{"id":"b1"}]}"#) : nil
            })
        let images = try await client.listImages(
            packageName: "com.example.app", editId: "e1", language: "en-US", imageType: .phoneScreenshots)
        #expect(images.map(\.id) == ["s1", "s2"])
        try await client.deleteImage(
            packageName: "com.example.app", editId: "e1", language: "en-US", imageType: .icon, imageId: "i/1")
        let deleted = try await client.deleteAllImages(
            packageName: "com.example.app", editId: "e1", language: "en-US", imageType: .tvBanner)
        #expect(deleted.map(\.id) == ["b1"])
        let none = try await client.deleteAllImages(
            packageName: "com.example.app", editId: "e1", language: "en-US", imageType: .featureGraphic)
        #expect(none.isEmpty)

        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.map(\.method) == ["GET", "DELETE", "DELETE", "DELETE"])
        #expect(
            requests.map(\.encodedPath) == [
                "\(api)/edits/e1/listings/en-US/phoneScreenshots", "\(api)/edits/e1/listings/en-US/icon/i%2F1",
                "\(api)/edits/e1/listings/en-US/tvBanner", "\(api)/edits/e1/listings/en-US/featureGraphic",
            ])
    }

    @Test("an image upload goes to the media endpoint with its content type and attestation")
    func imageUploadRequest() async throws {
        let file = try temporaryFile("icon.png", bytes: pngBytes)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (client, sessionID) = makeClient(handler: storeServer())
        let image = try await client.uploadImage(
            packageName: "com.example.app", editId: "e1", language: "en-US", imageType: .icon,
            file: try GooglePlayClient.checkedImageFile(at: file), aiGeneratedState: .aiGeneratedStateNotAiGenerated)
        #expect(image?.id == "img-1")

        let upload = try #require(MockURLProtocol.requests(for: sessionID).first)
        #expect(upload.method == "POST")
        #expect(upload.encodedPath == "/upload\(api)/edits/e1/listings/en-US/icon")
        #expect(upload.query == "uploadType=media&aiGeneratedState=aiGeneratedStateNotAiGenerated")
        #expect(upload.contentType == "image/png")
    }

    @Test("an upload without an attestation sends only uploadType")
    func imageUploadWithoutAttestation() async throws {
        let file = try temporaryFile("shot.jpg", bytes: jpegBytes)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (client, sessionID) = makeClient(handler: storeServer())
        try await client.uploadImage(
            packageName: "com.example.app", editId: "e1", language: "en-US", imageType: .phoneScreenshots,
            file: try GooglePlayClient.checkedImageFile(at: file))
        let upload = try #require(MockURLProtocol.requests(for: sessionID).first)
        #expect(upload.query == "uploadType=media")
        #expect(upload.contentType == "image/jpeg")
    }

    @Test("an upload response that is not JSON is a decoding failure")
    func imageUploadBadResponse() async throws {
        let file = try temporaryFile("shot.png", bytes: pngBytes)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (client, _) = makeClient { _ in .json("not json") }
        await #expect(throws: GoogleAPIError.self) {
            try await client.uploadImage(
                packageName: "com.example.app", editId: "e1", language: "en-US", imageType: .icon,
                file: try GooglePlayClient.checkedImageFile(at: file))
        }
    }

    @Test("details, testers, and country availability use Google's paths, methods, and bodies")
    func detailsTestersAndAvailability() async throws {
        let (client, sessionID) = makeClient(
            handler: storeServer { method, path in
                switch (method, path) {
                case ("GET", let path) where path.contains("/testers/"):
                    return .json(#"{"googleGroups":["beta@googlegroups.com"]}"#)
                case ("GET", let path) where path.contains("/countryAvailability/"):
                    return .json(#"{"countries":[{"countryCode":"US"}],"restOfWorld":false,"syncWithProduction":false}"#)
                default:
                    return nil
                }
            })
        let details = try await client.getAppDetails(packageName: "com.example.app", editId: "e1")
        #expect(details.contactEmail == "support@example.com")
        _ = try await client.patchAppDetails(
            packageName: "com.example.app", editId: "e1", details: GooglePlayAppDetails(contactPhone: "+1 555 0100"))
        _ = try await client.updateAppDetails(
            packageName: "com.example.app", editId: "e1",
            details: GooglePlayAppDetails(defaultLanguage: "en-US", contactEmail: "support@example.com"))
        let testers = try await client.getTesters(packageName: "com.example.app", editId: "e1", track: "beta")
        #expect(testers.googleGroups == ["beta@googlegroups.com"])
        _ = try await client.patchTesters(
            packageName: "com.example.app", editId: "e1", track: "beta", testers: GooglePlayTesters(googleGroups: ["a@googlegroups.com"]))
        _ = try await client.updateTesters(
            packageName: "com.example.app", editId: "e1", track: "beta", testers: GooglePlayTesters(googleGroups: []))
        let availability = try await client.getCountryAvailability(
            packageName: "com.example.app", editId: "e1", track: "production")
        #expect(availability.countries?.compactMap(\.countryCode) == ["US"])

        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.map(\.method) == ["GET", "PATCH", "PUT", "GET", "PATCH", "PUT", "GET"])
        #expect(
            requests.map(\.encodedPath) == [
                "\(api)/edits/e1/details", "\(api)/edits/e1/details", "\(api)/edits/e1/details",
                "\(api)/edits/e1/testers/beta", "\(api)/edits/e1/testers/beta", "\(api)/edits/e1/testers/beta",
                "\(api)/edits/e1/countryAvailability/production",
            ])
        #expect(try jsonBody(requests[1]) as? [String: String] == ["contactPhone": "+1 555 0100"])
        #expect(
            try jsonBody(requests[2]) as? [String: String] == ["defaultLanguage": "en-US", "contactEmail": "support@example.com"])
        #expect(try jsonBody(requests[4])["googleGroups"] as? [String] == ["a@googlegroups.com"])
        #expect(try jsonBody(requests[5])["googleGroups"] as? [String] == [])
    }

    @Test("store models ignore fields Google adds and tolerate fields it omits")
    func modelsDecodeLeniently() throws {
        let listing = try JSONDecoder().decode(
            GooglePlayListing.self, from: Data(#"{"language":"en-US","newField":{"a":1}}"#.utf8))
        #expect(listing.language == "en-US")
        #expect(!listing.hasContent)
        let image = try JSONDecoder().decode(
            GooglePlayImage.self, from: Data(#"{"id":"x","aiGeneratedState":"someFutureState"}"#.utf8))
        #expect(image.aiGeneratedState == "someFutureState")
        let availability = try JSONDecoder().decode(GooglePlayTrackCountryAvailability.self, from: Data("{}".utf8))
        #expect(availability.countries == nil)
        #expect(!GooglePlayAppDetails().hasContent)
    }
}

@Suite("Google Play store presence reads", .serialized)
struct GooglePlayStorePresenceTests {

    @Test("the overview reads details, listings, and every image type inside one deleted edit")
    func overviewUsesOneEdit() async throws {
        let (client, sessionID) = makeClient(
            handler: storeServer(listings: #"{"listings":[{"language":"en-US","title":"A"},{"language":"de-DE","title":"B"}]}"#))
        let presence = try await client.storePresence(packageName: "com.example.app")

        #expect(presence.details.defaultLanguage == "en-US")
        #expect(presence.listings.compactMap(\.language) == ["en-US", "de-DE"])
        #expect(presence.images?["de-DE"]?[.phoneScreenshots]?.count == 2)
        #expect(presence.images?["en-US"]?[.icon]?.count == 1)
        #expect(presence.images?["en-US"]?[.tvBanner]?.isEmpty == true)

        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.filter { $0.method == "POST" }.count == 1)
        #expect(requests.filter { $0.method == "DELETE" }.count == 1)
        #expect(requests.last?.method == "DELETE")
        #expect(requests.filter { $0.method == "GET" }.count == 2 + 2 * GooglePlayImageType.allCases.count)
        #expect(!requests.contains { $0.path.hasSuffix(":commit") })
    }

    @Test("narrowing to one language reads only that listing; images can be skipped")
    func overviewNarrowed() async throws {
        let (client, sessionID) = makeClient(handler: storeServer())
        let presence = try await client.storePresence(packageName: "com.example.app", language: "de-DE", includeImages: false)
        #expect(presence.listings.map(\.language) == ["de-DE"])
        #expect(presence.images == nil)
        let gets = MockURLProtocol.requests(for: sessionID).filter { $0.method == "GET" }.map(\.encodedPath).sorted()
        #expect(gets == ["\(api)/edits/e1/details", "\(api)/edits/e1/listings/de-DE"])
    }

    @Test("a failed overview read still deletes its edit")
    func overviewFailureDeletesEdit() async throws {
        let (client, sessionID) = makeClient(
            handler: storeServer { method, path in
                method == "GET" && path.hasSuffix("/listings") ? .error(statusCode: 403, body: "denied") : nil
            })
        await #expect(throws: GoogleAPIError.self) { _ = try await client.storePresence(packageName: "com.example.app") }
        #expect(MockURLProtocol.requests(for: sessionID).last?.method == "DELETE")
    }

    @Test("images of one language read every type, or one, in one edit")
    func imagesOfOneLanguage() async throws {
        let (client, sessionID) = makeClient(handler: storeServer())
        let all = try await client.images(packageName: "com.example.app", language: "en-US")
        #expect(all.count == GooglePlayImageType.allCases.count)
        #expect(all[.phoneScreenshots]?.count == 2)
        let one = try await client.images(packageName: "com.example.app", language: "en-US", imageType: .icon)
        #expect(Array(one.keys) == [.icon])
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.filter { $0.method == "POST" }.count == 2)
        #expect(requests.filter { $0.method == "GET" }.count == GooglePlayImageType.allCases.count + 1)
    }

    @Test("the track audience reads testers and country availability from one edit")
    func trackAudienceReadsBoth() async throws {
        let (client, sessionID) = makeClient(
            handler: storeServer { method, path in
                guard method == "GET" else { return nil }
                if path.hasSuffix("/testers/beta") { return .json(#"{"googleGroups":["beta@googlegroups.com"]}"#) }
                if path.hasSuffix("/countryAvailability/beta") { return .json(#"{"syncWithProduction":true}"#) }
                return nil
            })
        let audience = try await client.trackAudience(packageName: "com.example.app", track: "beta")
        #expect(audience.testers?.googleGroups == ["beta@googlegroups.com"])
        #expect(audience.countryAvailability?.syncWithProduction == true)
        #expect(audience.unavailable.isEmpty)
        #expect(MockURLProtocol.requests(for: sessionID).filter { $0.method == "POST" }.count == 1)
    }

    @Test("a part Play refuses is reported, and the other part is still returned")
    func trackAudiencePartialRefusal() async throws {
        let (client, _) = makeClient(
            handler: storeServer { method, path in
                guard method == "GET" else { return nil }
                if path.contains("/testers/") {
                    return .error(statusCode: 400, body: #"{"error":{"message":"Testers are not supported","status":"INVALID_ARGUMENT"}}"#)
                }
                if path.contains("/countryAvailability/") { return .json(#"{"countries":[{"countryCode":"CA"}]}"#) }
                return nil
            })
        let audience = try await client.trackAudience(packageName: "com.example.app", track: "production")
        #expect(audience.testers == nil)
        #expect(audience.unavailable["testers"]?.contains("Testers are not supported") == true)
        #expect(audience.countryAvailability?.countries?.first?.countryCode == "CA")
    }

    @Test("the track audience fails when both parts are refused, or on any other error", arguments: [404, 500])
    func trackAudienceFailures(status: Int) async throws {
        let (client, sessionID) = makeClient(
            handler: storeServer { method, path in
                if method == "GET", path.contains("/countryAvailability/") { return .error(statusCode: status) }
                if method == "GET", path.contains("/testers/") { return .error(statusCode: 404) }
                return nil
            })
        await #expect(throws: GoogleAPIError.self) {
            _ = try await client.trackAudience(packageName: "com.example.app", track: "beta")
        }
        #expect(MockURLProtocol.requests(for: sessionID).last?.method == "DELETE")
    }
}

@Suite("Google Play store listing writes", .serialized)
struct GooglePlayStoreListingWriteTests {

    @Test("saveListings patches existing languages, creates new ones, and commits once")
    func saveListingsPatchesAndCreates() async throws {
        let (client, sessionID) = makeClient(handler: storeServer())
        let result = try await client.saveListings(
            packageName: "com.example.app",
            [GooglePlayListing(language: "EN-us", title: "New title"), GooglePlayListing(language: "de-DE", title: "Titel")],
            commitOptions: GooglePlayCommitOptions(changesInReviewBehavior: .errorIfInReview))

        #expect(result.editId == "e1")
        #expect(result.value.map(\.action) == [.patched, .created])
        #expect(result.value.map(\.language) == ["en-US", "de-DE"])

        let requests = MockURLProtocol.requests(for: sessionID)
        let patch = try #require(requests.first { $0.method == "PATCH" })
        #expect(patch.encodedPath == "\(api)/edits/e1/listings/en-US")
        #expect(try jsonBody(patch) as? [String: String] == ["language": "en-US", "title": "New title"])
        let put = try #require(requests.first { $0.method == "PUT" })
        #expect(put.encodedPath == "\(api)/edits/e1/listings/de-DE")
        let commits = requests.filter { $0.path.hasSuffix(":commit") }
        #expect(commits.count == 1)
        #expect(commits.first?.query == "changesInReviewBehavior=ERROR_IF_IN_REVIEW")
        #expect(!requests.contains { $0.method == "DELETE" })
    }

    @Test(
        "invalid listing batches fail before any request",
        arguments: [
            [],
            [GooglePlayListing(title: "No language")],
            [GooglePlayListing(language: "en-US")],
            [GooglePlayListing(language: "en-US", title: "A"), GooglePlayListing(language: "en-us", title: "B")],
            [GooglePlayListing(language: "..", title: "A")],
        ])
    func invalidListingsFailLocally(listings: [GooglePlayListing]) async throws {
        let (client, sessionID) = makeClient(handler: storeServer())
        await #expect(throws: GoogleAPIError.self) {
            _ = try await client.saveListings(packageName: "com.example.app", listings)
        }
        #expect(MockURLProtocol.requests(for: sessionID).isEmpty)
    }

    @Test("a rejected listing write deletes the edit and never commits")
    func failedListingWriteDeletesEdit() async throws {
        let (client, sessionID) = makeClient(
            handler: storeServer { method, _ in method == "PATCH" ? .error(statusCode: 400, body: "title too long") : nil })
        await #expect(throws: GoogleAPIError.self) {
            _ = try await client.saveListings(packageName: "com.example.app", [GooglePlayListing(language: "en-US", title: "x")])
        }
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.filter { $0.method == "PATCH" }.count == 1)
        #expect(!requests.contains { $0.path.hasSuffix(":commit") })
        #expect(requests.last?.method == "DELETE")
    }

    @Test("removeListings deletes each language; removeAllListings reports the languages it removed")
    func removeListings() async throws {
        let (client, sessionID) = makeClient(handler: storeServer())
        let some = try await client.removeListings(packageName: "com.example.app", languages: ["fr-FR", "de-DE"])
        #expect(some.value == ["fr-FR", "de-DE"])
        let all = try await client.removeAllListings(packageName: "com.example.app")
        #expect(all.value == ["en-US"])

        let deletes = MockURLProtocol.requests(for: sessionID).filter { $0.method == "DELETE" }.map(\.encodedPath)
        #expect(deletes == ["\(api)/edits/e1/listings/fr-FR", "\(api)/edits/e1/listings/de-DE", "\(api)/edits/e1/listings"])
        #expect(MockURLProtocol.requests(for: sessionID).filter { $0.path.hasSuffix(":commit") }.count == 2)
    }

    @Test("repeated or unusable languages fail before any request", arguments: [[], ["fr-FR", "fr-FR"], [".."]])
    func removeListingsValidation(languages: [String]) async throws {
        let (client, sessionID) = makeClient(handler: storeServer())
        await #expect(throws: GoogleAPIError.self) {
            try await client.removeListings(packageName: "com.example.app", languages: languages)
        }
        #expect(MockURLProtocol.requests(for: sessionID).isEmpty)
    }

    @Test("uploadImages replaces existing images and uploads every file in one committed edit")
    func uploadImagesReplacing() async throws {
        let first = try temporaryFile("one.png", bytes: pngBytes)
        let second = try temporaryFile("two.jpeg", bytes: jpegBytes)
        defer {
            try? FileManager.default.removeItem(at: first.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: second.deletingLastPathComponent())
        }
        let (client, sessionID) = makeClient(
            handler: storeServer { method, path in
                method == "DELETE" && path.hasSuffix("/phoneScreenshots") ? .json(#"{"deleted":[{"id":"old"}]}"#) : nil
            })
        let result = try await client.uploadImages(
            packageName: "com.example.app", language: "en-US", imageType: .phoneScreenshots, files: [first, second],
            replaceExisting: true)

        #expect(result.value.deleted.map(\.id) == ["old"])
        #expect(result.value.uploaded.map(\.fileName) == ["one.png", "two.jpeg"])
        #expect(result.value.uploaded.map(\.image?.id) == ["img-1", "img-2"])
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(
            requests.map(\.method) == ["POST", "DELETE", "POST", "POST", "POST"])
        #expect(requests.filter { $0.path.hasSuffix(":commit") }.count == 1)
        #expect(requests.filter { $0.path.contains("/upload/") }.map(\.contentType) == ["image/png", "image/jpeg"])
    }

    @Test("a failed upload deletes the edit and never commits")
    func failedUploadDeletesEdit() async throws {
        let file = try temporaryFile("one.png", bytes: pngBytes)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (client, sessionID) = makeClient(
            handler: storeServer { method, path in
                method == "POST" && path.contains("/upload/") ? .error(statusCode: 400, body: "too small") : nil
            })
        await #expect(throws: GoogleAPIError.self) {
            _ = try await client.uploadImages(
                packageName: "com.example.app", language: "en-US", imageType: .icon, files: [file])
        }
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.filter { $0.path.contains("/upload/") }.count == 1)
        #expect(!requests.contains { $0.path.hasSuffix(":commit") })
        #expect(requests.last?.method == "DELETE")
    }

    @Test("removeImages deletes by id; removeAllImages returns what Play removed")
    func removeImages() async throws {
        let (client, sessionID) = makeClient(
            handler: storeServer { method, path in
                method == "DELETE" && path.hasSuffix("/icon") ? .json(#"{"deleted":[{"id":"i1"}]}"#) : nil
            })
        let some = try await client.removeImages(
            packageName: "com.example.app", language: "en-US", imageType: .phoneScreenshots, imageIds: ["s1", "s2"])
        #expect(some.value == ["s1", "s2"])
        let all = try await client.removeAllImages(packageName: "com.example.app", language: "en-US", imageType: .icon)
        #expect(all.value.map(\.id) == ["i1"])
        let deletes = MockURLProtocol.requests(for: sessionID).filter { $0.method == "DELETE" }.map(\.encodedPath)
        #expect(
            deletes == [
                "\(api)/edits/e1/listings/en-US/phoneScreenshots/s1", "\(api)/edits/e1/listings/en-US/phoneScreenshots/s2",
                "\(api)/edits/e1/listings/en-US/icon",
            ])
        await #expect(throws: GoogleAPIError.self) {
            try await client.removeImages(packageName: "com.example.app", language: "en-US", imageType: .icon, imageIds: [])
        }
    }

    @Test("saveAppDetails patches only the fields set, and refuses an empty change")
    func saveAppDetails() async throws {
        let (client, sessionID) = makeClient(handler: storeServer())
        let result = try await client.saveAppDetails(
            packageName: "com.example.app", details: GooglePlayAppDetails(contactWebsite: "https://example.com"))
        #expect(result.value.contactWebsite == "https://example.com")
        let patch = try #require(MockURLProtocol.requests(for: sessionID).first { $0.method == "PATCH" })
        #expect(try jsonBody(patch) as? [String: String] == ["contactWebsite": "https://example.com"])
        await #expect(throws: GoogleAPIError.self) {
            _ = try await client.saveAppDetails(packageName: "com.example.app", details: GooglePlayAppDetails())
        }
    }

    @Test("replaceTesters puts the whole group list and commits")
    func replaceTesters() async throws {
        let (client, sessionID) = makeClient(handler: storeServer())
        let result = try await client.replaceTesters(
            packageName: "com.example.app", track: "beta", googleGroups: ["qa@googlegroups.com"])
        #expect(result.value.googleGroups == ["qa@googlegroups.com"])
        let put = try #require(MockURLProtocol.requests(for: sessionID).first { $0.method == "PUT" })
        #expect(put.encodedPath == "\(api)/edits/e1/testers/beta")
        #expect(try jsonBody(put)["googleGroups"] as? [String] == ["qa@googlegroups.com"])
    }
}

@Suite("Google Play local files", .serialized)
struct GooglePlayLocalFileTests {

    @Test("PNG and JPEG files are accepted when name and content agree")
    func acceptsImages() throws {
        let png = try temporaryFile("a.PNG", bytes: pngBytes)
        let jpeg = try temporaryFile("b.jpg", bytes: jpegBytes)
        defer {
            try? FileManager.default.removeItem(at: png.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: jpeg.deletingLastPathComponent())
        }
        #expect(try GooglePlayClient.checkedImageFile(at: png).format == .png)
        let checked = try GooglePlayClient.checkedImageFile(at: jpeg)
        #expect(checked.format == .jpeg)
        #expect(checked.byteCount == jpegBytes.count)
    }

    @Test(
        "files that are not a matching PNG or JPEG are refused",
        arguments: [
            ("a.gif", pngBytes), ("a.png", jpegBytes), ("a.jpg", pngBytes), ("a.png", [UInt8]()), ("a.png", [0x89, 0x50]),
            ("a", pngBytes),
        ])
    func refusesMismatches(name: String, bytes: [UInt8]) throws {
        let file = try temporaryFile(name, bytes: bytes)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayClient.checkedImageFile(at: file) }
    }

    @Test("a missing file, a directory, and a file over the size limit are refused")
    func refusesMissingDirectoryAndOversize() throws {
        #expect(throws: GoogleAPIError.self) {
            _ = try GooglePlayClient.checkedImageFile(at: URL(fileURLWithPath: "/nonexistent/a.png"))
        }
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString + ".png")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayClient.checkedImageFile(at: directory) }

        let big = try temporaryFile("big.png", bytes: pngBytes)
        defer { try? FileManager.default.removeItem(at: big.deletingLastPathComponent()) }
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(GooglePlayClient.imageUploadByteLimit + 1))
        try handle.close()
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayClient.checkedImageFile(at: big) }
    }

    @Test("uploadImages checks every file before opening an edit")
    func uploadChecksFilesFirst() async throws {
        let good = try temporaryFile("a.png", bytes: pngBytes)
        defer { try? FileManager.default.removeItem(at: good.deletingLastPathComponent()) }
        let (client, sessionID) = makeClient(handler: storeServer())
        await #expect(throws: GoogleAPIError.self) {
            _ = try await client.uploadImages(
                packageName: "com.example.app", language: "en-US", imageType: .icon,
                files: [good, URL(fileURLWithPath: "/nonexistent/b.png")])
        }
        await #expect(throws: GoogleAPIError.self) {
            _ = try await client.uploadImages(packageName: "com.example.app", language: "en-US", imageType: .icon, files: [])
        }
        #expect(MockURLProtocol.requests(for: sessionID).isEmpty)
    }

    @Test("a Data safety CSV file is read and posted as safetyLabels")
    func dataSafetyFromFile() async throws {
        let file = try temporaryFile("labels.csv", bytes: Array("Question,Response\nA,B\n".utf8))
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let (client, sessionID) = makeClient { _ in .empty(statusCode: 200) }
        try await client.uploadDataSafetyLabels(packageName: "com.example.app", csvFileURL: file)
        let request = try #require(MockURLProtocol.requests(for: sessionID).first)
        #expect(request.method == "POST")
        #expect(request.encodedPath == "\(api)/dataSafety")
        #expect(try jsonBody(request) as? [String: String] == ["safetyLabels": "Question,Response\nA,B\n"])
    }

    @Test("a Data safety CSV that is empty, not UTF-8, too large, or missing is refused")
    func dataSafetyFileValidation() throws {
        let empty = try temporaryFile("empty.csv", bytes: Array("  \n".utf8))
        let binary = try temporaryFile("binary.csv", bytes: [0xFF, 0xFE, 0xC3])
        let big = try temporaryFile("big.csv", bytes: Array("a".utf8))
        defer {
            for file in [empty, binary, big] { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        }
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(GooglePlayClient.dataSafetyCSVByteLimit + 1))
        try handle.close()
        for file in [empty, binary, big, URL(fileURLWithPath: "/nonexistent/labels.csv")] {
            #expect(throws: GoogleAPIError.self) { _ = try GooglePlayClient.dataSafetyCSV(at: file) }
        }
    }
}
