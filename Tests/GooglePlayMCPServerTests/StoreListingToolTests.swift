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

private struct LoggedRequest: Sendable {
    let method: String
    let path: String
    let query: String?
    let body: String?
}

private final class StoreRequestLog: Sendable {
    private let entries = Mutex<[LoggedRequest]>([])

    func record(_ request: URLRequest) {
        let path = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath } ?? ""
        let entry = LoggedRequest(
            method: request.httpMethod ?? "GET", path: path, query: request.url?.query, body: bodyText(request))
        entries.withLock { $0.append(entry) }
    }

    var all: [LoggedRequest] { entries.withLock { $0 } }
    var commits: [LoggedRequest] { all.filter { $0.path.hasSuffix(":commit") } }
}

private let longDescription = String(repeating: "Plan trips offline. ", count: 40)

/// Serves the edit lifecycle and the store listing resources, logging every request. `override`
/// answers first when it returns a response.
private func storeProvider(
    _ log: StoreRequestLog,
    override: @escaping @Sendable (String, String) -> (Int, String)? = { _, _ in nil }
) -> PlayTools.ClientProvider {
    let english = #"{"language":"en-US","title":"Example","shortDescription":"Short","fullDescription":"\#(longDescription)"}"#
    let listings = #"{"listings":[\#(english),{"language":"de-DE","title":"Beispiel"}]}"#
    return stubClientProvider { request in
        log.record(request)
        let method = request.httpMethod ?? "GET"
        let path = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath } ?? ""
        if let answer = override(method, path) { return answer }
        switch method {
        case "POST" where path.contains("/upload/"):
            return (200, #"{"image":{"id":"new-\#(UUID().uuidString.prefix(4))","sha256":"h"}}"#)
        case "POST" where path.hasSuffix("/dataSafety"):
            return (200, "")
        case "POST":
            return (200, #"{"id":"e1"}"#)
        case "DELETE":
            return (204, "")
        case "GET" where path.hasSuffix("/listings"):
            return (200, listings)
        case "GET" where path.hasSuffix("/details"):
            return (200, #"{"defaultLanguage":"en-US","contactEmail":"support@example.com"}"#)
        case "GET" where path.hasSuffix("/phoneScreenshots"):
            return (200, #"{"images":[{"id":"s1","sha256":"a","url":"https://example.test/s1"},{"id":"s2"}]}"#)
        case "GET" where GooglePlayImageType.allCases.contains { path.hasSuffix("/\($0.rawValue)") }:
            return (200, "{}")
        case "GET" where path.contains("/listings/"):
            return (200, #"{"language":"en-US","title":"Example","fullDescription":"\#(longDescription)"}"#)
        case "GET" where path.contains("/testers/"):
            return (200, #"{"googleGroups":["beta@googlegroups.com"]}"#)
        case "GET" where path.contains("/countryAvailability/"):
            return (200, #"{"countries":[{"countryCode":"US"},{"countryCode":"CA"}],"restOfWorld":false}"#)
        case "PATCH", "PUT":
            return (200, bodyText(request) ?? "{}")
        default:
            return (404, "{}")
        }
    }
}

private func call(
    _ name: String, _ arguments: [String: Value], writes: Bool = true, provider: @escaping PlayTools.ClientProvider
) async throws -> CallTool.Result {
    var all = arguments
    all["packageName"] = .string("com.example.app")
    return try await PlayTools.call(name: name, arguments: all, writesEnabled: writes, clientProvider: provider)
}

/// The message of the `GoogleAPIError` a call throws, or `nil` if it succeeds.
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

private func temporaryImage(_ name: String, png: Bool = true) throws -> URL {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent(name)
    let bytes: [UInt8] = png ? [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0] : [0xFF, 0xD8, 0xFF, 0xE0, 0]
    try Data(bytes).write(to: file)
    return file
}

@Suite("Store presence read tools", .serialized)
struct StoreReadToolTests {

    @Test("play_store_listing_overview shows details, listings, and image counts, cutting long text only in the text")
    func overview() async throws {
        let log = StoreRequestLog()
        let result = try await call("play_store_listing_overview", [:], writes: false, provider: storeProvider(log))

        let rendered = try text(of: result)
        #expect(rendered.contains("default language en-US"))
        #expect(rendered.contains("- en-US (default)"))
        #expect(rendered.contains("title: Beispiel"))
        #expect(rendered.contains("[truncated: \(longDescription.count - PlayTools.maxListingTextPreview) more characters"))
        #expect(rendered.contains("images: phoneScreenshots 2"))

        let payload = try structured(ToolOutput.StoreListing.self, of: result)
        #expect(payload.listings.first?.fullDescription == longDescription)
        #expect(payload.imageCounts?["de-DE"]?["phoneScreenshots"] == 2)
        #expect(payload.imageCounts?["de-DE"]?["icon"] == 0)
        #expect(log.all.filter { $0.method == "POST" }.count == 1)
        #expect(log.all.last?.method == "DELETE")
        #expect(log.commits.isEmpty)
    }

    @Test("one language is shown uncut, and includeImages false skips the image reads")
    func overviewNarrowed() async throws {
        let log = StoreRequestLog()
        let result = try await call(
            "play_store_listing_overview", ["language": .string("en-US"), "includeImages": .bool(false)],
            writes: false, provider: storeProvider(log))
        let rendered = try text(of: result)
        #expect(!rendered.contains("[truncated"))
        #expect(rendered.contains(longDescription.trimmingCharacters(in: .whitespaces)))
        let payload = try structured(ToolOutput.StoreListing.self, of: result)
        #expect(payload.imageCounts == nil)
        #expect(payload.language == "en-US")
        #expect(log.all.filter { $0.method == "GET" }.count == 2)
    }

    @Test("play_list_images lists ids per type, for every type or one")
    func listImages() async throws {
        let log = StoreRequestLog()
        let all = try await call("play_list_images", ["language": .string("en-US")], writes: false, provider: storeProvider(log))
        #expect(try text(of: all).contains("id s1  sha256=a  https://example.test/s1"))
        #expect(try text(of: all).contains("- icon: none"))
        #expect(try structured(ToolOutput.Images.self, of: all).imageSets.count == GooglePlayImageType.allCases.count)

        let one = try await call(
            "play_list_images", ["language": .string("en-US"), "imageType": .string("phoneScreenshots")],
            writes: false, provider: storeProvider(log))
        let payload = try structured(ToolOutput.Images.self, of: one)
        #expect(payload.imageSets.map(\.imageType) == ["phoneScreenshots"])
        #expect(payload.imageSets.first?.images.map(\.id) == ["s1", "s2"])
    }

    @Test("an unknown image type or a missing language fails before any request")
    func listImagesValidation() async throws {
        let log = StoreRequestLog()
        let badType: [String: Value] = ["language": .string("en-US"), "imageType": .string("banner")]
        #expect(await failure("play_list_images", badType, provider: storeProvider(log))?.contains("imageType") == true)
        #expect(await failure("play_list_images", [:], provider: storeProvider(log))?.contains("language") == true)
        #expect(log.all.isEmpty)
    }

    @Test("play_get_track_audience shows groups and countries, and reports a refused part")
    func trackAudience() async throws {
        let log = StoreRequestLog()
        let result = try await call(
            "play_get_track_audience", ["track": .string("beta")], writes: false, provider: storeProvider(log))
        let rendered = try text(of: result)
        #expect(rendered.contains("Tester Google Groups (1): beta@googlegroups.com"))
        #expect(rendered.contains("2 countries: US, CA; rest of world: no"))
        #expect(try structured(ToolOutput.TrackAudience.self, of: result).unavailable == nil)

        let refused = try await call(
            "play_get_track_audience", ["track": .string("production")], writes: false,
            provider: storeProvider(log) { method, path in
                if method == "GET", path.contains("/testers/") { return (400, #"{"error":{"message":"No testers here"}}"#) }
                if method == "GET", path.contains("/countryAvailability/") { return (200, #"{"syncWithProduction":true}"#) }
                return nil
            })
        #expect(try text(of: refused).contains("Tester Google Groups: unavailable (HTTP 400: No testers here)"))
        #expect(try text(of: refused).contains("synced with production"))
        #expect(try structured(ToolOutput.TrackAudience.self, of: refused).unavailable?["testers"] != nil)
    }
}

@Suite("Store presence write tools", .serialized)
struct StoreWriteToolTests {

    static let writeTools = [
        "play_update_listings", "play_delete_listings", "play_update_app_details", "play_upload_images",
        "play_delete_images", "play_set_track_testers",
    ]

    @Test("store write tools are hidden and refused while writes are disabled", arguments: writeTools)
    func gated(tool: String) async throws {
        #expect(!PlayTools.specs(writesEnabled: false).contains { $0.name == tool })
        #expect(PlayTools.specs(writesEnabled: true).contains { $0.name == tool && !$0.isReadOnly })
        let log = StoreRequestLog()
        do {
            _ = try await call(tool, [:], writes: false, provider: storeProvider(log))
            Issue.record("Expected \(tool) to be refused")
        } catch let error as GoogleAPIError {
            #expect(error.localizedDescription.contains("GOOGLE_PLAY_ENABLE_WRITES"))
        }
        #expect(log.all.isEmpty)
    }

    @Test("store write tools that commit take the commit arguments", arguments: writeTools)
    func takeCommitArguments(tool: String) throws {
        let spec = try #require(PlayTools.allSpecs.first { $0.name == tool })
        let names = Set(spec.arguments.map(\.name))
        #expect(names.isSuperset(of: PlayTools.commitArguments.map(\.name)))
    }

    @Test("play_update_listings patches one language and commits once with errorIfInReview")
    func updateOneListing() async throws {
        let log = StoreRequestLog()
        let result = try await call(
            "play_update_listings", ["language": .string("en-US"), "title": .string("Trips")], provider: storeProvider(log))

        #expect(try text(of: result).contains("Committed edit e1"))
        #expect(try text(of: result).contains("- en-US: patched (title)"))
        let payload = try structured(ToolOutput.ListingsUpdate.self, of: result)
        #expect(payload.editId == "e1")
        #expect(payload.changes.first?.action == .patched)
        let patch = try #require(log.all.first { $0.method == "PATCH" })
        #expect(patch.path.hasSuffix("/edits/e1/listings/en-US"))
        #expect(log.commits.count == 1)
        #expect(log.commits.first?.query == "changesInReviewBehavior=ERROR_IF_IN_REVIEW")
    }

    @Test("play_update_listings writes several languages from body in one edit and one commit")
    func updateSeveralListings() async throws {
        let log = StoreRequestLog()
        let body = #"{"listings":[{"language":"de-DE","shortDescription":"Kurz"},{"language":"fr-FR","title":"Voyages","video":""}]}"#
        let result = try await call("play_update_listings", ["body": .string(body)], provider: storeProvider(log))

        let payload = try structured(ToolOutput.ListingsUpdate.self, of: result)
        #expect(payload.changes.map(\.language) == ["de-DE", "fr-FR"])
        #expect(payload.changes.map(\.action) == [.patched, .created])
        #expect(try text(of: result).contains("- fr-FR: created (title, video)"))
        #expect(log.all.filter { $0.method == "POST" && $0.path.hasSuffix("/edits") }.count == 1)
        #expect(log.commits.count == 1)
        let put = try #require(log.all.first { $0.method == "PUT" })
        #expect(put.path.hasSuffix("/listings/fr-FR"))
        #expect(put.body?.contains(#""video":"""#) == true)
    }

    @Test(
        "malformed listing arguments fail before any request",
        arguments: [
            ["body": Value.string("not json")],
            ["body": .string("[]")],
            ["body": .string(#"{"listings":[]}"#)],
            ["body": .string(#"{"items":[]}"#)],
            ["body": .string(#"{"listings":[{"language":"de-DE","titel":"x"}]}"#)],
            ["body": .string(#"{"listings":[{"language":"de-DE","title":5}]}"#)],
            ["body": .string(#"{"listings":["de-DE"]}"#)],
            ["body": .string(#"{"listings":[{"language":"de-DE","title":"x"}]}"#), "title": .string("y")],
            ["title": .string("No language")],
            ["language": .string("en-US")],
        ])
    func updateListingsValidation(arguments: [String: Value]) async throws {
        let log = StoreRequestLog()
        #expect(await failure("play_update_listings", arguments, provider: storeProvider(log)) != nil)
        #expect(log.all.isEmpty)
    }

    @Test("a rejected listing write deletes the edit and never commits")
    func updateListingsFailure() async throws {
        let log = StoreRequestLog()
        let message = await failure(
            "play_update_listings", ["language": .string("en-US"), "title": .string(String(repeating: "x", count: 40))],
            provider: storeProvider(log) { method, _ in method == "PATCH" ? (400, "title too long") : nil })
        #expect(message?.contains("title too long") == true)
        #expect(log.commits.isEmpty)
        #expect(log.all.last?.method == "DELETE")
    }

    @Test("play_delete_listings deletes the languages given and reports them")
    func deleteSomeListings() async throws {
        let log = StoreRequestLog()
        let result = try await call(
            "play_delete_listings", ["languages": .array([.string("fr-FR"), .string("de-DE")])], provider: storeProvider(log))
        #expect(try text(of: result).contains("deleted the store listings of fr-FR, de-DE"))
        #expect(try structured(ToolOutput.ListingsDeletion.self, of: result).deletedLanguages == ["fr-FR", "de-DE"])
        let deletes = log.all.filter { $0.method == "DELETE" && $0.path.contains("/listings/") }
        #expect(deletes.count == 2)
        #expect(log.commits.count == 1)
    }

    @Test("deleting every listing needs confirmDeleteAll and names what would go")
    func deleteAllListingsNeedsConfirmation() async throws {
        let log = StoreRequestLog()
        let refused = await failure("play_delete_listings", ["allLanguages": .bool(true)], provider: storeProvider(log))
        #expect(refused?.contains("every localized store listing of com.example.app") == true)
        #expect(refused?.contains("confirmDeleteAll") == true)
        #expect(await failure("play_delete_listings", [:], provider: storeProvider(log)) != nil)
        #expect(
            await failure(
                "play_delete_listings", ["allLanguages": .bool(true), "languages": .array([.string("fr-FR")])],
                provider: storeProvider(log)) != nil)
        #expect(log.all.isEmpty)

        let result = try await call(
            "play_delete_listings", ["allLanguages": .bool(true), "confirmDeleteAll": .bool(true)], provider: storeProvider(log))
        let payload = try structured(ToolOutput.ListingsDeletion.self, of: result)
        #expect(payload.allLanguages)
        #expect(payload.deletedLanguages == ["en-US", "de-DE"])
        #expect(log.all.contains { $0.method == "DELETE" && $0.path.hasSuffix("/edits/e1/listings") })
        #expect(log.commits.count == 1)
    }

    @Test("play_update_app_details patches only the fields given")
    func updateAppDetails() async throws {
        let log = StoreRequestLog()
        let result = try await call(
            "play_update_app_details", ["contactEmail": .string("help@example.com")], provider: storeProvider(log))
        #expect(try text(of: result).contains("changed contactEmail"))
        #expect(try structured(ToolOutput.AppDetailsUpdate.self, of: result).details.contactEmail == "help@example.com")
        let patch = try #require(log.all.first { $0.method == "PATCH" })
        #expect(patch.body == #"{"contactEmail":"help@example.com"}"#)
        #expect(log.commits.count == 1)

        let empty = StoreRequestLog()
        #expect(await failure("play_update_app_details", [:], provider: storeProvider(empty)) != nil)
        #expect(empty.all.isEmpty)
    }

    @Test("play_upload_images uploads every file, replacing the existing ones, in one commit")
    func uploadImages() async throws {
        let first = try temporaryImage("one.png")
        let second = try temporaryImage("two.jpg", png: false)
        defer {
            try? FileManager.default.removeItem(at: first.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: second.deletingLastPathComponent())
        }
        let log = StoreRequestLog()
        let result = try await call(
            "play_upload_images",
            [
                "language": .string("en-US"), "imageType": .string("phoneScreenshots"),
                "filePaths": .array([.string(first.path), .string(second.path)]),
                "replaceExisting": .bool(true), "aiGeneratedState": .string("aiGeneratedStateNotAiGenerated"),
            ],
            provider: storeProvider(log) { method, path in
                method == "DELETE" && path.hasSuffix("/phoneScreenshots") ? (200, #"{"deleted":[{"id":"old1"}]}"#) : nil
            })

        let rendered = try text(of: result)
        #expect(rendered.contains("2 phoneScreenshots image(s) uploaded to the en-US listing"))
        #expect(rendered.contains("Replaced 1 existing image(s): old1"))
        let payload = try structured(ToolOutput.ImagesUpload.self, of: result)
        #expect(payload.uploaded.map(\.fileName) == ["one.png", "two.jpg"])
        let uploads = log.all.filter { $0.path.contains("/upload/") }
        #expect(uploads.count == 2)
        #expect(uploads.allSatisfy { $0.query == "uploadType=media&aiGeneratedState=aiGeneratedStateNotAiGenerated" })
        #expect(log.commits.count == 1)
    }

    @Test("image upload arguments are checked before any request")
    func uploadImagesValidation() async throws {
        let image = try temporaryImage("one.png")
        defer { try? FileManager.default.removeItem(at: image.deletingLastPathComponent()) }
        let log = StoreRequestLog()
        let base: [String: Value] = ["language": .string("en-US"), "imageType": .string("icon")]
        #expect(await failure("play_upload_images", base, provider: storeProvider(log))?.contains("filePaths") == true)
        let tooMany = Value.array(Array(repeating: .string(image.path), count: PlayTools.maxImagesPerUpload + 1))
        #expect(
            await failure("play_upload_images", base.merging(["filePaths": tooMany]) { $1 }, provider: storeProvider(log))?
                .contains("at most") == true)
        #expect(
            await failure(
                "play_upload_images",
                base.merging(["filePaths": .array([.string(image.path)]), "aiGeneratedState": .string("maybe")]) { $1 },
                provider: storeProvider(log)) != nil)
        #expect(
            await failure(
                "play_upload_images", base.merging(["filePaths": .array([.string("/nonexistent/x.png")])]) { $1 },
                provider: storeProvider(log))?.contains("not found") == true)
        #expect(
            await failure(
                "play_upload_images",
                ["language": .string("en-US"), "imageType": .string("poster"), "filePaths": .array([.string(image.path)])],
                provider: storeProvider(log)) != nil)
        #expect(log.all.isEmpty)
    }

    @Test("a failed image upload deletes the edit and never commits")
    func uploadImagesFailure() async throws {
        let image = try temporaryImage("one.png")
        defer { try? FileManager.default.removeItem(at: image.deletingLastPathComponent()) }
        let log = StoreRequestLog()
        let message = await failure(
            "play_upload_images",
            ["language": .string("en-US"), "imageType": .string("icon"), "filePaths": .array([.string(image.path)])],
            provider: storeProvider(log) { method, path in
                method == "POST" && path.contains("/upload/") ? (400, "Image dimensions are too small") : nil
            })
        #expect(message?.contains("too small") == true)
        #expect(log.commits.isEmpty)
        #expect(log.all.last?.method == "DELETE")
    }

    @Test("play_delete_images deletes ids, and deleting every image of a type needs confirmation")
    func deleteImages() async throws {
        let log = StoreRequestLog()
        let some = try await call(
            "play_delete_images",
            ["language": .string("en-US"), "imageType": .string("phoneScreenshots"), "imageIds": .array([.string("s1")])],
            provider: storeProvider(log))
        #expect(try text(of: some).contains("deleted 1 phoneScreenshots image(s) of the en-US listing (ids: s1)"))
        #expect(log.all.contains { $0.method == "DELETE" && $0.path.hasSuffix("/listings/en-US/phoneScreenshots/s1") })

        let refusedLog = StoreRequestLog()
        let refused = await failure(
            "play_delete_images", ["language": .string("en-US"), "imageType": .string("icon"), "allImages": .bool(true)],
            provider: storeProvider(refusedLog))
        #expect(refused?.contains("every icon image of the en-US listing of com.example.app") == true)
        #expect(
            await failure(
                "play_delete_images", ["language": .string("en-US"), "imageType": .string("icon")],
                provider: storeProvider(refusedLog)) != nil)
        #expect(refusedLog.all.isEmpty)

        let allLog = StoreRequestLog()
        let all = try await call(
            "play_delete_images",
            [
                "language": .string("en-US"), "imageType": .string("icon"), "allImages": .bool(true),
                "confirmDeleteAll": .bool(true),
            ],
            provider: storeProvider(allLog) { method, path in
                method == "DELETE" && path.hasSuffix("/icon") ? (200, #"{"deleted":[{"id":"i1"}]}"#) : nil
            })
        let payload = try structured(ToolOutput.ImagesDeletion.self, of: all)
        #expect(payload.allImages)
        #expect(payload.deletedImageIds == ["i1"])
        #expect(allLog.commits.count == 1)
    }

    @Test("play_set_track_testers replaces the groups, and removing every group needs confirmation")
    func setTesters() async throws {
        let log = StoreRequestLog()
        let result = try await call(
            "play_set_track_testers",
            ["track": .string("beta"), "googleGroups": .array([.string("qa@googlegroups.com")])],
            provider: storeProvider(log))
        #expect(try text(of: result).contains("track 'beta' now has 1 tester Google Group(s): qa@googlegroups.com"))
        let put = try #require(log.all.first { $0.method == "PUT" })
        #expect(put.path.hasSuffix("/edits/e1/testers/beta"))
        #expect(put.body == #"{"googleGroups":["qa@googlegroups.com"]}"#)
        #expect(log.commits.count == 1)

        let refusedLog = StoreRequestLog()
        let refused = await failure("play_set_track_testers", ["track": .string("beta")], provider: storeProvider(refusedLog))
        #expect(refused?.contains("remove every tester Google Group from track 'beta'") == true)
        #expect(
            await failure(
                "play_set_track_testers", ["track": .string("beta"), "googleGroups": .array([.string("not an address")])],
                provider: storeProvider(refusedLog))?.contains("not a Google Group") == true)
        #expect(refusedLog.all.isEmpty)

        let clearLog = StoreRequestLog()
        _ = try await call(
            "play_set_track_testers", ["track": .string("beta"), "confirmRemoveAll": .bool(true)], provider: storeProvider(clearLog))
        #expect(clearLog.all.first { $0.method == "PUT" }?.body == #"{"googleGroups":[]}"#)
    }

    @Test("play_upload_data_safety_labels reads a CSV file, and refuses ambiguous or oversized input")
    func dataSafetyFromFile() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("labels.csv")
        try Data("Question,Response\nA,B\n".utf8).write(to: file)

        let log = StoreRequestLog()
        let result = try await call("play_upload_data_safety_labels", ["csvPath": .string(file.path)], provider: storeProvider(log))
        #expect(try text(of: result).contains("replace the previous declaration"))
        let payload = try structured(ToolOutput.DataSafetyUpload.self, of: result)
        #expect(payload.source == "csvPath")
        #expect(payload.byteCount == 22)
        #expect(log.all.first?.body?.contains("Question,Response") == true)

        let refusedLog = StoreRequestLog()
        let both = await failure(
            "play_upload_data_safety_labels", ["csvPath": .string(file.path), "safetyLabelsCSV": .string("a,b")],
            provider: storeProvider(refusedLog))
        #expect(both?.contains("not both") == true)
        #expect(await failure("play_upload_data_safety_labels", [:], provider: storeProvider(refusedLog)) != nil)
        let oversized = String(repeating: "a", count: GooglePlayClient.dataSafetyCSVByteLimit + 1)
        #expect(
            await failure("play_upload_data_safety_labels", ["safetyLabelsCSV": .string(oversized)], provider: storeProvider(refusedLog))?
                .contains("limit") == true)
        #expect(refusedLog.all.isEmpty)
    }

    @Test("listing bodies keep the fields given, including empty strings that clear a field")
    func parseListingsBody() throws {
        let listings = try PlayTools.parseListingsBody(
            #"{"kind":"androidpublisher#listingsListResponse","listings":[{"language":"de-DE","video":"","title":null}]}"#)
        #expect(listings == [GooglePlayListing(language: "de-DE", video: "")])
    }

    @Test("group addresses need one @ and a domain")
    func groupAddresses() {
        #expect(PlayTools.isGroupAddress("qa@googlegroups.com"))
        #expect(!PlayTools.isGroupAddress("qa"))
        #expect(!PlayTools.isGroupAddress("qa@localhost"))
        #expect(!PlayTools.isGroupAddress("a b@example.com"))
        #expect(!PlayTools.isGroupAddress("a@b@example.com"))
    }
}
