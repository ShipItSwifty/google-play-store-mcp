import Foundation
import GoogleAuthKit
import Testing

@testable import GooglePlayKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let api = "/androidpublisher/v3/applications/com.example.app"
private let upload = "/upload/androidpublisher/v3/applications/com.example.app"

/// The bytes the mocked download serves, and their SHA-256 (from `shasum -a 256`).
private let apkBytes = Data([0x50, 0x4B, 0x03, 0x04] + Array("generated-apk-bytes".utf8))
private let apkSHA256 = "f9d2be0362d1057edf212838744649c1a7d186c1b0ceb7a4bd97bd9362a0c9a7"

private func makeClient(
    handler: @escaping MockURLProtocol.Handler
) -> (client: GooglePlayClient, sessionID: String) {
    let (session, sessionID) = makeMockSession(handler: handler)
    return (GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .immediate), sessionID)
}

private func jsonBody(_ request: RecordedRequest) throws -> [String: Any] {
    let data = try #require(request.body)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func encodedPath(_ request: URLRequest) -> String {
    request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath } ?? ""
}

/// A fresh temporary directory, removed by the caller.
private func temporaryDirectory() throws -> URL {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func file(_ name: String, in directory: URL, bytes: [UInt8]) throws -> URL {
    let url = directory.appendingPathComponent(name)
    try Data(bytes).write(to: url)
    return url
}

private let zipBytes: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0x14, 0x00]

/// Answers the edit lifecycle with edit `e1`; `answer` sees every other request first.
private func editServer(
    _ answer: @escaping @Sendable (String, String) -> MockHTTPResponse?
) -> MockURLProtocol.Handler {
    { request in
        let method = request.httpMethod ?? "GET"
        let path = encodedPath(request)
        if let response = answer(method, path) { return response }
        switch method {
        case "POST" where path.hasSuffix("/edits"), "POST" where path.hasSuffix(":commit"):
            return .json(#"{"id":"e1"}"#)
        case "DELETE":
            return .empty()
        default:
            return .error(statusCode: 404, body: #"{"error":{"message":"unexpected \#(method) \#(path)"}}"#)
        }
    }
}

private func failureMessage(_ body: () async throws -> some Any) async -> String? {
    do {
        _ = try await body()
        return nil
    } catch {
        return error.localizedDescription
    }
}

@Suite("Release artifacts: tracks, expansion and deobfuscation files", .serialized)
struct GooglePlayArtifactEditTests {

    @Test("createClosedTestingTrack posts a TrackConfig in an edit and commits once")
    func createTrack() async throws {
        let (client, sessionID) = makeClient(
            handler: editServer { method, path in
                method == "POST" && path == "\(api)/edits/e1/tracks" ? .json(#"{"track":"wear:qa"}"#) : nil
            })
        let committed = try await client.createClosedTestingTrack(
            packageName: "com.example.app", track: "wear:qa", commitOptions: .init(changesInReviewBehavior: .errorIfInReview))

        #expect(committed.editId == "e1")
        #expect(committed.value.track == "wear:qa")
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.map(\.method) == ["POST", "POST", "POST"])
        let body = try jsonBody(requests[1])
        #expect(body["track"] as? String == "wear:qa")
        #expect(body["type"] as? String == "CLOSED_TESTING")
        #expect(body["formFactor"] as? String == "WEAR")
        #expect(requests[2].encodedPath == "\(api)/edits/e1:commit")
        #expect(requests[2].query == "changesInReviewBehavior=ERROR_IF_IN_REVIEW")
    }

    @Test("a track name must agree with its form factor")
    func trackConfigValidation() throws {
        #expect(try GooglePlayClient.validatedTrackConfig(track: "qa", formFactor: nil).formFactor == .default)
        #expect(try GooglePlayClient.validatedTrackConfig(track: "automotive:qa", formFactor: nil).formFactor == .automotive)
        #expect(try GooglePlayClient.validatedTrackConfig(track: "wear:qa", formFactor: .wear).formFactor == .wear)
        for (name, formFactor) in [
            ("qa", GooglePlayTrackFormFactor.wear), ("wear:qa", .default), ("tv:qa", nil), ("wear:", nil), ("..", nil),
        ] {
            #expect(throws: GoogleAPIError.self) {
                try GooglePlayClient.validatedTrackConfig(track: name, formFactor: formFactor)
            }
        }
    }

    @Test("a failed track creation deletes the edit and never commits")
    func createTrackFailure() async throws {
        let (client, sessionID) = makeClient(
            handler: editServer { method, path in
                method == "POST" && path.hasSuffix("/tracks") ? .error(statusCode: 400, body: "exists") : nil
            })
        await #expect(throws: GoogleAPIError.self) {
            try await client.createClosedTestingTrack(packageName: "com.example.app", track: "qa")
        }
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(!requests.contains { $0.encodedPath.hasSuffix(":commit") })
        #expect(requests.last?.method == "DELETE")
    }

    @Test("patchTrack sends a PATCH to the encoded track path")
    func patchTrack() async throws {
        let (client, sessionID) = makeClient { _ in .json(#"{"track":"a/b"}"#) }
        _ = try await client.patchTrack(
            packageName: "com.example.app", editId: "e1",
            track: GooglePlayTrack(track: "a/b", releases: [GooglePlayRelease(versionCodes: ["1"], status: .draft)]))
        let request = try #require(MockURLProtocol.requests(for: sessionID).first)
        #expect(request.method == "PATCH")
        #expect(request.encodedPath == "\(api)/edits/e1/tracks/a%2Fb")
    }

    @Test("listTrackReleases reads without an edit, the track as one segment")
    func trackReleases() async throws {
        let (client, sessionID) = makeClient { _ in
            .json(
                #"{"releases":[{"track":"wear:production","releaseName":"4.2","releaseLifecycleState":"RELEASE_LIFECYCLE_STATE_IN_REVIEW","activeArtifacts":[{"versionCode":42}],"future":1}]}"#
            )
        }
        let releases = try await client.listTrackReleases(packageName: "com.example.app", track: "wear:production")
        #expect(releases.first?.releaseLifecycleState == "RELEASE_LIFECYCLE_STATE_IN_REVIEW")
        #expect(releases.first?.activeArtifacts?.first?.versionCode == 42)
        _ = try await client.listTrackReleases(packageName: "com.example.app", track: "a/b?c#d")
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.map(\.method) == ["GET", "GET"])
        #expect(requests[0].encodedPath == "\(api)/tracks/wear:production/releases")
        #expect(requests[1].encodedPath == "\(api)/tracks/a%2Fb%3Fc%23d/releases")
        await #expect(throws: GoogleAPIError.self) {
            try await client.listTrackReleases(packageName: "com.example.app", track: "..")
        }
    }

    @Test("expansionFiles reads both types in one edit, a 404 meaning none, and deletes the edit")
    func readExpansionFiles() async throws {
        let (client, sessionID) = makeClient(
            handler: editServer { method, path in
                guard method == "GET" else { return nil }
                if path == "\(api)/edits/e1/apks/42/expansionFiles/main" { return .json(#"{"fileSize":"1024"}"#) }
                if path == "\(api)/edits/e1/apks/42/expansionFiles/patch" { return .error(statusCode: 404, body: "{}") }
                return nil
            })
        let states = try await client.expansionFiles(packageName: "com.example.app", apkVersionCode: 42)
        #expect(states.map(\.type) == [.main, .patch])
        #expect(states[0].file?.fileSize == "1024")
        #expect(states[1].file == nil)
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.filter { $0.method == "POST" }.count == 1)
        #expect(requests.last?.method == "DELETE")
        #expect(!requests.contains { $0.encodedPath.hasSuffix(":commit") })
    }

    @Test("a non-404 failure of an expansion file read fails the read")
    func readExpansionFilesFailure() async throws {
        let (client, _) = makeClient(
            handler: editServer { method, path in
                method == "GET" && path.contains("/expansionFiles/") ? .error(statusCode: 403, body: "denied") : nil
            })
        await #expect(throws: GoogleAPIError.self) {
            try await client.expansionFiles(packageName: "com.example.app", apkVersionCode: 42, types: [.main])
        }
        await #expect(throws: GoogleAPIError.self) {
            try await client.expansionFiles(packageName: "com.example.app", apkVersionCode: 0)
        }
    }

    @Test("uploadExpansionFile streams the .obb to the upload host in one edit and commits")
    func uploadExpansion() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let obb = try file("main.42.com.example.app.obb", in: directory, bytes: [1, 2, 3])
        let (client, sessionID) = makeClient(
            handler: editServer { method, path in
                method == "POST" && path == "\(upload)/edits/e1/apks/42/expansionFiles/main"
                    ? .json(#"{"expansionFile":{"fileSize":"3"}}"#) : nil
            })
        let committed = try await client.uploadExpansionFile(
            packageName: "com.example.app", apkVersionCode: 42, type: .main, fileURL: obb)
        #expect(committed.value?.fileSize == "3")
        let requests = MockURLProtocol.requests(for: sessionID)
        let sent = try #require(requests.first { $0.encodedPath.hasPrefix("/upload/") })
        #expect(sent.query == "uploadType=media")
        #expect(sent.contentType == "application/octet-stream")
        #if !canImport(FoundationNetworking)
        // swift-corelibs-foundation does not hand a file upload's body to a URLProtocol.
        #expect(sent.body == Data([1, 2, 3]))
        #endif
        #expect(requests.filter { $0.encodedPath.hasSuffix(":commit") }.count == 1)
    }

    @Test("expansion and deobfuscation files are checked before any request")
    func fileValidation() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let wrongExtension = try file("main.bin", in: directory, bytes: [1])
        let empty = try file("empty.obb", in: directory, bytes: [])
        let notZip = try file("native-debug-symbols.zip", in: directory, bytes: [1, 2, 3, 4])
        let mapping = try file("mapping.zip", in: directory, bytes: zipBytes)
        let (client, sessionID) = makeClient { _ in .json(#"{"id":"e1"}"#) }

        let missing = directory.appendingPathComponent("missing.obb")
        for url in [wrongExtension, empty, missing] {
            await #expect(throws: GoogleAPIError.self) {
                try await client.uploadExpansionFile(packageName: "com.example.app", apkVersionCode: 42, type: .main, fileURL: url)
            }
        }
        await #expect(throws: GoogleAPIError.self) {
            try await client.uploadDeobfuscationFile(
                packageName: "com.example.app", versionCode: 42, type: .nativeCode, fileURL: notZip)
        }
        await #expect(throws: GoogleAPIError.self) {
            try await client.uploadDeobfuscationFile(packageName: "com.example.app", versionCode: 42, type: .proguard, fileURL: mapping)
        }
        #expect(MockURLProtocol.requests(for: sessionID).isEmpty)
        #expect(try GooglePlayClient.checkedDeobfuscationFile(at: mapping, type: .nativeCode) == zipBytes.count)
    }

    @Test("referenceExpansionFile PUTs referencesVersion; patchExpansionFile PATCHes it")
    func referenceExpansion() async throws {
        let (client, sessionID) = makeClient(
            handler: editServer { method, path in
                (method == "PUT" || method == "PATCH") && path == "\(api)/edits/e1/apks/42/expansionFiles/patch"
                    ? .json(#"{"referencesVersion":41}"#) : nil
            })
        let committed = try await client.referenceExpansionFile(
            packageName: "com.example.app", apkVersionCode: 42, type: .patch, referencesVersion: 41)
        #expect(committed.value.referencesVersion == 41)
        let put = try #require(MockURLProtocol.requests(for: sessionID).first { $0.method == "PUT" })
        #expect(try jsonBody(put)["referencesVersion"] as? Int == 41)

        _ = try await client.patchExpansionFile(
            packageName: "com.example.app", editId: "e1", apkVersionCode: 42, type: .patch,
            file: GooglePlayExpansionFile(referencesVersion: 41))
        #expect(MockURLProtocol.requests(for: sessionID).contains { $0.method == "PATCH" })
        await #expect(throws: GoogleAPIError.self) {
            try await client.referenceExpansionFile(packageName: "com.example.app", apkVersionCode: 42, type: .main, referencesVersion: 42)
        }
    }

    @Test("uploadDeobfuscationFile posts the mapping to the version code's path and commits once")
    func uploadDeobfuscation() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mapping = try file("mapping.txt", in: directory, bytes: Array("a.b -> c:\n".utf8))
        let (client, sessionID) = makeClient(
            handler: editServer { method, path in
                method == "POST" && path == "\(upload)/edits/e1/apks/42/deobfuscationFiles/proguard"
                    ? .json(#"{"deobfuscationFile":{"symbolType":"proguard"}}"#) : nil
            })
        let committed = try await client.uploadDeobfuscationFile(
            packageName: "com.example.app", versionCode: 42, type: .proguard, fileURL: mapping)
        #expect(committed.value?.symbolType == "proguard")
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.filter { $0.encodedPath.hasSuffix(":commit") }.count == 1)
        #expect(requests.filter { $0.encodedPath.hasPrefix("/upload/") }.count == 1)
    }

    @Test("a failed deobfuscation upload deletes the edit")
    func uploadDeobfuscationFailure() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let symbols = try file("native-debug-symbols.zip", in: directory, bytes: zipBytes)
        let (client, sessionID) = makeClient(
            handler: editServer { method, path in
                method == "POST" && path.contains("/deobfuscationFiles/") ? .error(statusCode: 400, body: "no such version") : nil
            })
        await #expect(throws: GoogleAPIError.self) {
            try await client.uploadDeobfuscationFile(
                packageName: "com.example.app", versionCode: 42, type: .nativeCode, fileURL: symbols)
        }
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.filter { $0.encodedPath.hasPrefix("/upload/") }.count == 1)
        #expect(!requests.contains { $0.encodedPath.hasSuffix(":commit") })
        #expect(requests.last?.method == "DELETE")
    }

    @Test("addExternallyHostedApk wraps the APK, releases it to a track, and commits")
    func externallyHosted() async throws {
        let (client, sessionID) = makeClient(
            handler: editServer { method, path in
                if method == "POST", path == "\(api)/edits/e1/apks/externallyHosted" {
                    return .json(#"{"externallyHostedApk":{"packageName":"com.example.app","versionCode":42}}"#)
                }
                if path == "\(api)/edits/e1/tracks/production" { return .json(#"{"track":"production"}"#) }
                return nil
            })
        let apk = GooglePlayExternallyHostedApk(json: [
            "packageName": .string("com.example.app"), "versionCode": .number(42),
            "externallyHostedUrl": .string("https://downloads.example.test/app.apk"),
        ])
        let committed = try await client.addExternallyHostedApk(
            packageName: "com.example.app", apk: apk, track: "production", status: .inProgress, userFraction: 0.1)
        #expect(committed.value?.versionCode == 42)
        let requests = MockURLProtocol.requests(for: sessionID)
        let post = try #require(requests.first { $0.encodedPath.hasSuffix("/externallyHosted") })
        let wrapped = try #require(try jsonBody(post)["externallyHostedApk"] as? [String: Any])
        #expect(wrapped["externallyHostedUrl"] as? String == "https://downloads.example.test/app.apk")
        let put = try #require(requests.first { $0.method == "PUT" })
        let release = try #require((try jsonBody(put)["releases"] as? [[String: Any]])?.first)
        #expect(release["versionCodes"] as? [String] == ["42"])
        #expect(release["userFraction"] as? Double == 0.1)
        #expect(requests.filter { $0.encodedPath.hasSuffix(":commit") }.count == 1)
    }

    @Test(
        "releasing an externally hosted APK keeps the releases it does not supersede",
        arguments: [
            (GooglePlayReleaseStatus.inProgress, 0.1, ["40 completed", "none draft", "42 inProgress"]),
            (.halted, 0.1, ["40 completed", "none draft", "42 halted"]),
            (.draft, nil, ["40 completed", "41 inProgress", "42 draft"]),
            (.completed, nil, ["none draft", "42 completed"]),
        ] as [(GooglePlayReleaseStatus, Double?, [String])])
    func externallyHostedKeepsLiveRelease(status: GooglePlayReleaseStatus, fraction: Double?, expected: [String]) async throws {
        let server = StatefulPlayServer([
            "production": [
                GooglePlayRelease(versionCodes: ["40"], status: .completed),
                GooglePlayRelease(versionCodes: ["41"], status: .inProgress, userFraction: 0.5),
                GooglePlayRelease(status: .draft),
            ]
        ])
        let (client, _) = server.client()
        let apk = GooglePlayExternallyHostedApk(json: [
            "packageName": .string("com.example.app"), "versionCode": .number(42),
            "externallyHostedUrl": .string("https://downloads.example.test/app.apk"),
        ])

        _ = try await client.addExternallyHostedApk(
            packageName: "com.example.app", apk: apk, track: "production", status: status, userFraction: fraction)

        let live = server.liveReleases(on: "production").map { "\($0.versionCodes?.first ?? "none") \($0.status.rawValue)" }
        #expect(live == expected)
    }

    @Test("an externally hosted APK is checked before any request")
    func externallyHostedValidation() async throws {
        let (client, sessionID) = makeClient { _ in .json(#"{"id":"e1"}"#) }
        let base: [String: GooglePlayJSON] = [
            "packageName": .string("com.example.app"), "versionCode": .number(42),
            "externallyHostedUrl": .string("https://downloads.example.test/app.apk"),
        ]
        var otherPackage = base
        otherPackage["packageName"] = .string("com.example.other")
        var plainHTTP = base
        plainHTTP["externallyHostedUrl"] = .string("http://downloads.example.test/app.apk")
        var noVersion = base
        noVersion["versionCode"] = nil
        for json in [otherPackage, plainHTTP, noVersion] {
            await #expect(throws: GoogleAPIError.self) {
                try await client.addExternallyHostedApk(packageName: "com.example.app", apk: GooglePlayExternallyHostedApk(json: json))
            }
        }
        await #expect(throws: GoogleAPIError.self) {
            try await client.addExternallyHostedApk(
                packageName: "com.example.app", apk: GooglePlayExternallyHostedApk(json: base), track: "production",
                status: .inProgress)
        }
        #expect(MockURLProtocol.requests(for: sessionID).isEmpty)
    }
}

@Suite("Release artifacts: internal sharing, generated and system APKs, device tiers, recovery", .serialized)
struct GooglePlayArtifactServiceTests {

    @Test("uploadInternalSharingArtifact streams an APK or bundle to its own upload path")
    func internalSharing() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let apk = try file("app.apk", in: directory, bytes: zipBytes)
        let aab = try file("app.aab", in: directory, bytes: zipBytes)
        let (client, sessionID) = makeClient { _ in
            .json(#"{"downloadUrl":"https://play.google.com/apps/test/x","certificateFingerprint":"AB:CD","sha256":"00ff"}"#)
        }
        let shared = try await client.uploadInternalSharingArtifact(packageName: "com.example.app", kind: .apk, fileURL: apk)
        #expect(shared.downloadUrl == "https://play.google.com/apps/test/x")
        #expect(shared.certificateFingerprint == "AB:CD")
        _ = try await client.uploadInternalSharingArtifact(packageName: "com.example.app", kind: .bundle, fileURL: aab)
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.map(\.method) == ["POST", "POST"])
        #expect(requests[0].encodedPath == "/upload/androidpublisher/v3/applications/internalappsharing/com.example.app/artifacts/apk")
        #expect(requests[0].contentType == "application/vnd.android.package-archive")
        #expect(requests[0].query == "uploadType=media")
        #expect(requests[1].encodedPath.hasSuffix("/artifacts/bundle"))
        #expect(requests[1].contentType == "application/octet-stream")

        let notZip = try file("other.apk", in: directory, bytes: [1, 2, 3, 4])
        await #expect(throws: GoogleAPIError.self) {
            try await client.uploadInternalSharingArtifact(packageName: "com.example.app", kind: .apk, fileURL: notZip)
        }
        await #expect(throws: GoogleAPIError.self) {
            try await client.uploadInternalSharingArtifact(packageName: "com.example.app", kind: .bundle, fileURL: apk)
        }
        #expect(MockURLProtocol.requests(for: sessionID).count == 2)
    }

    @Test("listGeneratedApks flattens every list under each signing key")
    func generatedApks() async throws {
        let (client, sessionID) = makeClient { _ in
            .json(
                #"""
                {"generatedApks":[{"certificateSha256Hash":"c1","targetingInfo":{"packageName":"com.example.app"},
                "generatedSplitApks":[{"moduleName":"base","splitId":"","variantId":1,"downloadId":"s1"}],
                "generatedStandaloneApks":[{"variantId":2,"downloadId":"st1"}],
                "generatedUniversalApk":{"downloadId":"u1"},
                "generatedAssetPackSlices":[{"moduleName":"textures","sliceId":"astc","version":"3","downloadId":"a1"}],
                "generatedRecoveryModules":[{"moduleName":"base","recoveryId":"7","recoveryStatus":"RECOVERY_STATUS_DRAFT","downloadId":"r1"}],
                "unprotectedGeneratedSplitApks":[{"moduleName":"base","downloadId":"us1"}],
                "unprotectedGeneratedStandaloneApks":[{"downloadId":"ust1"}]}]}
                """#)
        }
        let keys = try await client.listGeneratedApks(packageName: "com.example.app", versionCode: 42)
        let apks = try #require(keys.first).apks
        #expect(apks.map(\.kind) == GooglePlayGeneratedApk.Kind.allCases)
        #expect(apks.map(\.downloadId) == ["s1", "st1", "u1", "a1", "r1", "us1", "ust1"])
        #expect(apks[0].splitId == "" && apks[0].variantId == 1 && apks[0].certificateSha256Hash == "c1")
        #expect(apks[3].sliceId == "astc" && apks[3].version == "3")
        #expect(apks[4].recoveryStatus == "RECOVERY_STATUS_DRAFT")
        #expect(MockURLProtocol.requests(for: sessionID).first?.encodedPath == "\(api)/generatedApks/42")
    }

    @Test("downloadGeneratedApk writes the bytes to the named file and reports size and SHA-256")
    func downloadGenerated() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, sessionID) = makeClient { _ in MockHTTPResponse(statusCode: 200, body: apkBytes) }
        let target = directory.appendingPathComponent("universal.apk").path
        let written = try await client.downloadGeneratedApk(
            packageName: "com.example.app", versionCode: 42, downloadId: "dl-1", to: target)

        #expect(written.byteCount == apkBytes.count)
        #expect(written.sha256 == apkSHA256)
        #expect(written.path == URL(fileURLWithPath: target).standardizedFileURL.path)
        #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == apkBytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["universal.apk"])
        let request = try #require(MockURLProtocol.requests(for: sessionID).first)
        #expect(request.method == "GET")
        #expect(request.encodedPath == "\(api)/generatedApks/42/downloads/dl-1:download")
        #expect(request.query == "alt=media")
        #expect(request.authorization == "Bearer test-token")
    }

    @Test("a download refuses an existing file unless overwrite, and replaces it when allowed")
    func downloadOverwrite() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let existing = try file("app.apk", in: directory, bytes: [9, 9])
        let (client, sessionID) = makeClient { _ in MockHTTPResponse(statusCode: 200, body: apkBytes) }

        let refused = await failureMessage {
            try await client.downloadGeneratedApk(packageName: "com.example.app", versionCode: 42, downloadId: "d", to: existing.path)
        }
        #expect(refused?.contains("already exists") == true)
        #expect(MockURLProtocol.requests(for: sessionID).isEmpty)
        #expect(try Data(contentsOf: existing) == Data([9, 9]))

        let written = try await client.downloadGeneratedApk(
            packageName: "com.example.app", versionCode: 42, downloadId: "d", to: existing.path, overwrite: true)
        #expect(written.byteCount == apkBytes.count)
        #expect(try Data(contentsOf: existing) == apkBytes)
    }

    @Test("a download path must be absolute, end in .apk, and sit in an existing directory")
    func downloadDestinationChecks() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, sessionID) = makeClient { _ in MockHTTPResponse(statusCode: 200, body: apkBytes) }
        for path in [
            "relative/app.apk", directory.appendingPathComponent("missing/app.apk").path,
            directory.appendingPathComponent("app.txt").path, directory.path + "/",
        ] {
            let message = await failureMessage {
                try await client.downloadSystemApk(packageName: "com.example.app", versionCode: 42, variantId: 1, to: path)
            }
            #expect(message != nil, "\(path) should be refused")
        }
        #expect(MockURLProtocol.requests(for: sessionID).isEmpty)
        let apkDirectory = directory.appendingPathComponent("dir.apk")
        try FileManager.default.createDirectory(at: apkDirectory, withIntermediateDirectories: true)
        #expect(throws: GoogleAPIError.self) {
            try GooglePlayClient.checkedDownloadDestination(apkDirectory.path, overwrite: true, requiredExtension: "apk")
        }
    }

    @Test("an oversized or failed download leaves no file behind")
    func downloadFailures() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("app.apk")

        let (big, _) = makeClient { _ in MockHTTPResponse(statusCode: 200, body: apkBytes) }
        let tooLarge = await failureMessage {
            try await big.downloadMedia(
                "/applications/com.example.app/generatedApks/42/downloads/d:download", to: target, overwrite: false, maxBytes: 8)
        }
        #expect(tooLarge?.contains("limit is 8 bytes") == true)

        let (missing, _) = makeClient { _ in .error(statusCode: 404, body: #"{"error":{"message":"Download not found"}}"#) }
        let notFound = await failureMessage {
            try await missing.downloadGeneratedApk(packageName: "com.example.app", versionCode: 42, downloadId: "d", to: target.path)
        }
        #expect(notFound?.contains("404") == true)
        #expect(notFound?.contains("Download not found") == true)

        let (dropped, _) = makeClient { _ in .failure() }
        await #expect(throws: GoogleAPIError.self) {
            try await dropped.downloadGeneratedApk(packageName: "com.example.app", versionCode: 42, downloadId: "d", to: target.path)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test("download and other ids are one path segment; ':' and dot segments are refused")
    func identifierEncoding() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, sessionID) = makeClient { _ in .json(#"{"variants":[]}"#) }
        for id in ["..", ".", "", "a:b"] {
            await #expect(throws: GoogleAPIError.self) {
                try await client.downloadGeneratedApk(
                    packageName: "com.example.app", versionCode: 42, downloadId: id,
                    to: directory.appendingPathComponent("x.apk").path)
            }
            await #expect(throws: GoogleAPIError.self) {
                try await client.getDeviceTierConfig(packageName: "com.example.app", deviceTierConfigId: id)
            }
            await #expect(throws: GoogleAPIError.self) {
                try await client.deployAppRecovery(packageName: "com.example.app", appRecoveryId: id)
            }
        }
        #expect(MockURLProtocol.requests(for: sessionID).isEmpty)
        _ = try? await client.getDeviceTierConfig(packageName: "com.example.app", deviceTierConfigId: "a/b?c#d")
        try? await client.cancelAppRecovery(packageName: "com.example.app", appRecoveryId: "a/b?c#d")
        let paths = MockURLProtocol.requests(for: sessionID).map(\.encodedPath)
        #expect(paths == ["\(api)/deviceTierConfigs/a%2Fb%3Fc%23d", "\(api)/appRecoveries/a%2Fb%3Fc%23d:cancel"])
        await #expect(throws: GoogleAPIError.self) {
            try await client.listGeneratedApks(packageName: "com.example.app", versionCode: -1)
        }
    }

    @Test("system APK variants: list, get, create, and download paths")
    func systemApks() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, sessionID) = makeClient { request in
            if request.url?.query == "alt=media" { return MockHTTPResponse(statusCode: 200, body: apkBytes) }
            if request.httpMethod == "POST" {
                return .json(#"{"variantId":3,"deviceSpec":{"supportedAbis":["arm64-v8a"],"screenDensity":420}}"#)
            }
            if encodedPath(request).hasSuffix("/variants") {
                return .json(
                    #"{"variants":[{"variantId":1,"deviceSpec":{"supportedAbis":["x86_64"],"supportedLocales":["en-US"]},"options":{"rotated":true,"uncompressedDexFiles":false}}]}"#
                )
            }
            return .json(#"{"variantId":1}"#)
        }
        let listed = try await client.listSystemApkVariants(packageName: "com.example.app", versionCode: 42)
        #expect(listed.first?.variantId == 1)
        #expect(listed.first?.supportedAbis == ["x86_64"])
        #expect(listed.first?.enabledOptions == ["rotated"])
        _ = try await client.getSystemApkVariant(packageName: "com.example.app", versionCode: 42, variantId: 1)
        let spec: [String: GooglePlayJSON] = ["deviceSpec": .object(["supportedAbis": .array([.string("arm64-v8a")])])]
        let created = try await client.createSystemApkVariant(
            packageName: "com.example.app", versionCode: 42, variant: GooglePlaySystemApkVariant(json: spec))
        #expect(created.variantId == 3 && created.screenDensity == 420)
        let written = try await client.downloadSystemApk(
            packageName: "com.example.app", versionCode: 42, variantId: 3, to: directory.appendingPathComponent("system.apk").path)
        #expect(written.sha256 == apkSHA256)

        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.map(\.method) == ["GET", "GET", "POST", "GET"])
        #expect(requests[0].encodedPath == "\(api)/systemApks/42/variants")
        #expect(requests[1].encodedPath == "\(api)/systemApks/42/variants/1")
        #expect(try jsonBody(requests[2])["deviceSpec"] != nil)
        #expect(requests[3].encodedPath == "\(api)/systemApks/42/variants/3:download")

        for bad in [["variantId": GooglePlayJSON.number(1)], [:]] {
            await #expect(throws: GoogleAPIError.self) {
                try await client.createSystemApkVariant(
                    packageName: "com.example.app", versionCode: 42, variant: GooglePlaySystemApkVariant(json: bad))
            }
        }
        #expect(MockURLProtocol.requests(for: sessionID).count == 4)
    }

    @Test("device tier configs: list pages, get, and create with allowUnknownDevices")
    func deviceTierConfigs() async throws {
        let (client, sessionID) = makeClient { request in
            if request.httpMethod == "POST" { return .json(#"{"deviceTierConfigId":"77","deviceGroups":[{"name":"high"}]}"#) }
            if encodedPath(request).hasSuffix("/deviceTierConfigs") {
                return .json(
                    #"{"deviceTierConfigs":[{"deviceTierConfigId":"5","deviceGroups":[{"name":"low"},{"name":"high"}],"deviceTierSet":{"deviceTiers":[{"level":1},{"level":2}]},"userCountrySets":[{"name":"latam","countryCodes":["BR"]}]}],"nextPageToken":"n2"}"#
                )
            }
            return .json(#"{"deviceTierConfigId":5}"#)
        }
        let page = try await client.listDeviceTierConfigs(packageName: "com.example.app", pageSize: 20, pageToken: "p1")
        let config = try #require(page.items.first)
        #expect(page.nextPageToken == "n2")
        #expect(config.deviceGroupNames == ["low", "high"])
        #expect(config.tierLevels == [2, 1])
        #expect(config.userCountrySetNames == ["latam"])
        #expect(try await client.getDeviceTierConfig(packageName: "com.example.app", deviceTierConfigId: "5").deviceTierConfigId == "5")
        let created = try await client.createDeviceTierConfig(
            packageName: "com.example.app", config: GooglePlayDeviceTierConfig(json: ["deviceGroups": .array([])]),
            allowUnknownDevices: true)
        #expect(created.deviceTierConfigId == "77")

        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests[0].query == "pageSize=20&pageToken=p1")
        #expect(requests[1].encodedPath == "\(api)/deviceTierConfigs/5")
        #expect(requests[2].method == "POST")
        #expect(requests[2].query == "allowUnknownDevices=true")
        await #expect(throws: GoogleAPIError.self) {
            try await client.listDeviceTierConfigs(packageName: "com.example.app", pageSize: 101)
        }
        await #expect(throws: GoogleAPIError.self) {
            try await client.createDeviceTierConfig(
                packageName: "com.example.app", config: GooglePlayDeviceTierConfig(json: ["deviceTierConfigId": .string("1")]))
        }
        #expect(MockURLProtocol.requests(for: sessionID).count == 3)
    }

    @Test("app recovery: list by version code, create, deploy, cancel, and add targeting")
    func appRecovery() async throws {
        let (client, sessionID) = makeClient { request in
            if request.httpMethod == "GET" {
                return .json(
                    #"{"recoveryActions":[{"appRecoveryId":"9","status":"RECOVERY_STATUS_ACTIVE","remoteInAppUpdateData":{"remoteAppUpdateDataPerBundle":[{"versionCode":"42","recoveredDeviceCount":"10","totalDeviceCount":"40"}]}}]}"#
                )
            }
            if encodedPath(request).hasSuffix("/appRecoveries") {
                return .json(#"{"appRecoveryId":"10","status":"RECOVERY_STATUS_DRAFT"}"#)
            }
            return .json("{}")
        }
        let actions = try await client.listAppRecoveries(packageName: "com.example.app", versionCode: 42)
        #expect(actions.first?.appRecoveryId == "9")
        let counts = GooglePlayRecoveryDeviceCount(versionCode: "42", recoveredDeviceCount: "10", totalDeviceCount: "40")
        #expect(actions.first?.deviceCounts == [counts])
        let request: [String: GooglePlayJSON] = [
            "targeting": .object(["allUsers": .object(["isAllUsersRequested": .bool(true)])]),
            "remoteInAppUpdate": .object(["isRemoteInAppUpdateRequested": .bool(true)]),
        ]
        let created = try await client.createAppRecovery(packageName: "com.example.app", request: request)
        #expect(created.status == "RECOVERY_STATUS_DRAFT")
        try await client.deployAppRecovery(packageName: "com.example.app", appRecoveryId: "10")
        try await client.cancelAppRecovery(packageName: "com.example.app", appRecoveryId: "10")
        try await client.addAppRecoveryTargeting(
            packageName: "com.example.app", appRecoveryId: "10",
            targetingUpdate: ["regions": .object(["regionCode": .array([.string("CA")])])])

        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.map(\.method) == ["GET", "POST", "POST", "POST", "POST"])
        #expect(requests[0].encodedPath == "\(api)/appRecoveries" && requests[0].query == "versionCode=42")
        #expect(try jsonBody(requests[1])["targeting"] != nil)
        #expect(requests[2].encodedPath == "\(api)/appRecoveries/10:deploy")
        #expect(try jsonBody(requests[2]).isEmpty)
        #expect(requests[3].encodedPath == "\(api)/appRecoveries/10:cancel")
        #expect(requests[4].encodedPath == "\(api)/appRecoveries/10:addTargeting")
        #expect(try jsonBody(requests[4])["targetingUpdate"] != nil)

        await #expect(throws: GoogleAPIError.self) {
            try await client.createAppRecovery(packageName: "com.example.app", request: [:])
        }
        await #expect(throws: GoogleAPIError.self) {
            try await client.addAppRecoveryTargeting(packageName: "com.example.app", appRecoveryId: "10", targetingUpdate: [:])
        }
        #expect(MockURLProtocol.requests(for: sessionID).count == 5)
    }
}

@Suite("Media download redirects", .serialized)
struct GooglePlayDownloadRedirectTests {

    @Test("only https Google hosts are followed, and the token stays on the original host")
    func redirectPolicy() throws {
        let original = try #require(URL(string: "https://androidpublisher.googleapis.com/androidpublisher/v3/x:download"))
        func proposed(_ url: String) throws -> URLRequest {
            var request = URLRequest(url: try #require(URL(string: url)))
            request.setValue("Bearer test-token", forHTTPHeaderField: "Authorization")
            return request
        }
        let sameHost = GooglePlayClient.redirectedDownloadRequest(
            try proposed("https://androidpublisher.googleapis.com/download/x"), from: original)
        #expect(sameHost?.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        let storage = GooglePlayClient.redirectedDownloadRequest(
            try proposed("https://play-apk.googleusercontent.com/signed?x=1"), from: original)
        #expect(storage != nil)
        #expect(storage?.value(forHTTPHeaderField: "Authorization") == nil)
        for refused in [
            "https://downloads.example.test/app.apk", "http://androidpublisher.googleapis.com/x",
            "https://googleapis.com.example.test/x", "https://evilgoogleapis.com/x",
        ] {
            #expect(GooglePlayClient.redirectedDownloadRequest(try proposed(refused), from: original) == nil, "\(refused)")
        }
    }

    #if !canImport(FoundationNetworking)
    @Test("a redirect off Google's hosts is refused and nothing is written")
    func refusedRedirect() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, sessionID) = makeClient { request in
            guard request.url?.host == "androidpublisher.googleapis.com" else {
                return MockHTTPResponse(statusCode: 200, body: apkBytes)
            }
            var response = MockHTTPResponse(statusCode: 302, body: Data())
            response.redirect = URL(string: "https://downloads.example.test/app.apk")
            return response
        }
        let message = await failureMessage {
            try await client.downloadGeneratedApk(
                packageName: "com.example.app", versionCode: 42, downloadId: "d",
                to: directory.appendingPathComponent("app.apk").path)
        }
        #expect(message?.contains("https://downloads.example.test") == true)
        #expect(MockURLProtocol.requests(for: sessionID).allSatisfy { $0.host == "androidpublisher.googleapis.com" })
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test("a redirect to Google storage is followed without the token")
    func followedRedirect() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (client, sessionID) = makeClient { request in
            guard request.url?.host == "androidpublisher.googleapis.com" else {
                return MockHTTPResponse(statusCode: 200, body: apkBytes)
            }
            var response = MockHTTPResponse(statusCode: 302, body: Data())
            response.redirect = URL(string: "https://play-apk.googleusercontent.com/signed/app.apk")
            return response
        }
        let written = try await client.downloadGeneratedApk(
            packageName: "com.example.app", versionCode: 42, downloadId: "d",
            to: directory.appendingPathComponent("app.apk").path)
        #expect(written.sha256 == apkSHA256)
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.map(\.host) == ["androidpublisher.googleapis.com", "play-apk.googleusercontent.com"])
        #expect(requests[0].authorization == "Bearer test-token")
        #expect(requests[1].authorization == nil)
    }
    #endif
}
