import Foundation
import GoogleAuthKit
import GooglePlayKit
import MCP
import Synchronization
import Testing

@testable import GooglePlayMCPServer

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let api = "/androidpublisher/v3/applications/com.example.app"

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

private final class ArtifactRequestLog: Sendable {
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

/// The text the mocked download serves: a ZIP signature and some bytes.
private let apkText = "PK\u{3}\u{4}generated-apk-bytes"

/// Serves the edit lifecycle and every resource these tools read or write, logging each request.
/// `override` answers first when it returns a response.
private func artifactProvider(
    _ log: ArtifactRequestLog,
    override: @escaping @Sendable (String, String) -> (Int, String)? = { _, _ in nil }
) -> PlayTools.ClientProvider {
    stubClientProvider { request in
        log.record(request)
        let method = request.httpMethod ?? "GET"
        let path = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath } ?? ""
        if let answer = override(method, path) { return answer }
        if request.url?.query == "alt=media" { return (200, apkText) }
        switch method {
        case "POST" where path.contains("/internalappsharing/"):
            return (200, #"{"downloadUrl":"https://play.google.com/apps/test/abc","certificateFingerprint":"AB:CD","sha256":"00ff"}"#)
        case "POST" where path.contains("/deobfuscationFiles/"):
            return (200, #"{"deobfuscationFile":{"symbolType":"proguard"}}"#)
        case "POST" where path.contains("/expansionFiles/"):
            return (200, #"{"expansionFile":{"fileSize":"3"}}"#)
        case "POST" where path.hasSuffix("/edits/e1/tracks"):
            return (200, #"{"track":"qa"}"#)
        case "POST" where path.hasSuffix("/externallyHosted"):
            return (200, #"{"externallyHostedApk":{"packageName":"com.example.app","versionCode":42}}"#)
        case "POST" where path.hasSuffix("/appRecoveries"):
            return (200, #"{"appRecoveryId":"10","status":"RECOVERY_STATUS_DRAFT"}"#)
        case "POST" where path.contains("/appRecoveries/"):
            return (200, "{}")
        case "POST" where path.hasSuffix("/deviceTierConfigs"):
            return (200, #"{"deviceTierConfigId":"77","deviceGroups":[{"name":"high"}],"deviceTierSet":{"deviceTiers":[{"level":1}]}}"#)
        case "POST" where path.hasSuffix("/variants"):
            return (200, #"{"variantId":3,"deviceSpec":{"supportedAbis":["arm64-v8a"]}}"#)
        case "POST":
            return (200, #"{"id":"e1"}"#)
        case "DELETE":
            return (204, "")
        case "PUT", "PATCH":
            return (200, bodyText(request) ?? "{}")
        case "GET" where path.hasSuffix("/edits/e1/tracks/production"):
            return (200, #"{"track":"production"}"#)
        case "GET" where path.hasSuffix("/releases"):
            return (
                200,
                #"{"releases":[{"track":"production","releaseName":"4.2","releaseLifecycleState":"RELEASE_LIFECYCLE_STATE_IN_REVIEW","activeArtifacts":[{"versionCode":42},{"versionCode":43}]}]}"#
            )
        case "GET" where path.hasSuffix("/expansionFiles/main"):
            return (200, #"{"fileSize":"1024"}"#)
        case "GET" where path.hasSuffix("/expansionFiles/patch"):
            return (404, #"{"error":{"message":"not found"}}"#)
        case "GET" where path.contains("/generatedApks/"):
            return (
                200,
                #"{"generatedApks":[{"certificateSha256Hash":"c1","generatedSplitApks":[{"moduleName":"base","splitId":"","variantId":1,"downloadId":"s1"},{"moduleName":"base","splitId":"config.en","variantId":1,"downloadId":"s2"}],"generatedUniversalApk":{"downloadId":"u1"}}]}"#
            )
        case "GET" where path.hasSuffix("/appRecoveries"):
            return (
                200,
                #"{"recoveryActions":[{"appRecoveryId":"9","status":"RECOVERY_STATUS_ACTIVE","createTime":"2026-11-01T00:00:00Z","targeting":{"versionList":{"versionCodes":["42"]},"regions":{"regionCode":["US"]}},"remoteInAppUpdateData":{"remoteAppUpdateDataPerBundle":[{"versionCode":"43","recoveredDeviceCount":"10","totalDeviceCount":"40"}]}}]}"#
            )
        case "GET" where path.hasSuffix("/deviceTierConfigs"):
            return (
                200,
                #"{"deviceTierConfigs":[{"deviceTierConfigId":"5","deviceGroups":[{"name":"low"},{"name":"high"}],"deviceTierSet":{"deviceTiers":[{"level":1},{"level":2}]}}],"nextPageToken":"n2"}"#
            )
        case "GET" where path.contains("/deviceTierConfigs/"):
            return (200, #"{"deviceTierConfigId":"5","deviceGroups":[]}"#)
        case "GET" where path.hasSuffix("/variants"):
            return (200, #"{"variants":[{"variantId":1,"deviceSpec":{"supportedAbis":["x86_64"],"screenDensity":320}}]}"#)
        case "GET" where path.contains("/variants/"):
            return (200, #"{"variantId":1,"options":{"rotated":true}}"#)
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

private func temporaryDirectory() throws -> URL {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func file(_ name: String, in directory: URL, bytes: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0]) throws -> URL {
    let url = directory.appendingPathComponent(name)
    try Data(bytes).write(to: url)
    return url
}

@Suite("Release artifact read tools", .serialized)
struct ArtifactReadToolTests {

    @Test("play_list_track_releases shows states and version codes without opening an edit")
    func trackReleases() async throws {
        let log = ArtifactRequestLog()
        let result = try await call(
            "play_list_track_releases", ["track": .string("production")], writes: false, provider: artifactProvider(log))
        #expect(try text(of: result).contains("- 4.2: in review  versionCodes=[42, 43]"))
        let payload = try structured(ToolOutput.TrackReleases.self, of: result)
        #expect(payload.releases.first?.releaseLifecycleState == "RELEASE_LIFECYCLE_STATE_IN_REVIEW")
        #expect(log.all.map(\.method) == ["GET"])
        #expect(log.all.first?.path == "\(api)/tracks/production/releases")
    }

    @Test("play_get_expansion_files reads both types from one edit, or one type")
    func expansionFiles() async throws {
        let log = ArtifactRequestLog()
        let both = try await call(
            "play_get_expansion_files", ["apkVersionCode": .int(42)], writes: false, provider: artifactProvider(log))
        let rendered = try text(of: both)
        #expect(rendered.contains("- main: uploaded, 1024 bytes"))
        #expect(rendered.contains("- patch: none"))
        let payload = try structured(ToolOutput.ExpansionFiles.self, of: both)
        #expect(payload.files.map(\.type) == [.main, .patch])
        #expect(log.all.filter { $0.method == "POST" }.count == 1)
        #expect(log.all.last?.method == "DELETE")
        #expect(log.commits.isEmpty)

        let one = ArtifactRequestLog()
        _ = try await call(
            "play_get_expansion_files", ["apkVersionCode": .int(42), "expansionFileType": .string("main")], writes: false,
            provider: artifactProvider(one))
        #expect(one.all.filter { $0.method == "GET" }.map(\.path) == ["\(api)/edits/e1/apks/42/expansionFiles/main"])
    }

    @Test("a missing, zero, or malformed version code fails before any request")
    func versionCodeValidation() async throws {
        let log = ArtifactRequestLog()
        for arguments: [String: Value] in [[:], ["apkVersionCode": .int(0)], ["apkVersionCode": .string("abc")]] {
            #expect(await failure("play_get_expansion_files", arguments, provider: artifactProvider(log)) != nil)
        }
        #expect(await failure("play_list_generated_apks", ["versionCode": .double(4.5)], provider: artifactProvider(log)) != nil)
        #expect(log.all.isEmpty)
    }

    @Test("play_list_generated_apks lists download ids, filters by kind, and marks truncation")
    func generatedApks() async throws {
        let log = ArtifactRequestLog()
        let all = try await call(
            "play_list_generated_apks", ["versionCode": .int(42), "limit": .int(2)], writes: false, provider: artifactProvider(log))
        let rendered = try text(of: all)
        #expect(rendered.contains("- split  module=base  split=(base)  variant=1  downloadId=s1"))
        #expect(rendered.contains("[truncated: 1 more"))
        let payload = try structured(ToolOutput.GeneratedApks.self, of: all)
        #expect(payload.totalApks == 3 && payload.truncated && payload.apks.count == 2)
        #expect(payload.certificateSha256Hashes == ["c1"])

        let universal = try await call(
            "play_list_generated_apks", ["versionCode": .int(42), "kind": .string("universal")], writes: false,
            provider: artifactProvider(log))
        let only = try structured(ToolOutput.GeneratedApks.self, of: universal)
        #expect(only.apks.map(\.downloadId) == ["u1"])
        #expect(!only.truncated)
        #expect(log.all.first?.path == "\(api)/generatedApks/42")
    }

    @Test("play_list_app_recoveries shows status, targeting, and recovered devices")
    func appRecoveries() async throws {
        let log = ArtifactRequestLog()
        let result = try await call(
            "play_list_app_recoveries", ["versionCode": .int(42)], writes: false, provider: artifactProvider(log))
        let rendered = try text(of: result)
        #expect(rendered.contains("- 9: active  created 2026-11-01T00:00:00Z"))
        #expect(rendered.contains("targeting: versions 42; regions US"))
        #expect(rendered.contains("bundle 43: 10 of 40 devices recovered"))
        #expect(try structured(ToolOutput.AppRecoveries.self, of: result).recoveryActions.first?.appRecoveryId == "9")
        #expect(log.all.first?.query == "versionCode=42")
    }

    @Test("play_list_device_tier_configs lists a page or reads one config")
    func deviceTierConfigs() async throws {
        let log = ArtifactRequestLog()
        let page = try await call("play_list_device_tier_configs", [:], writes: false, provider: artifactProvider(log))
        let rendered = try text(of: page)
        #expect(rendered.contains("- 5: 2 device group(s) (low, high), tiers 2, 1"))
        #expect(rendered.contains("pass pageToken n2"))
        #expect(try structured(ToolOutput.DeviceTierConfigs.self, of: page).nextPageToken == "n2")
        #expect(log.all.first?.query == "pageSize=100")

        let one = try await call(
            "play_list_device_tier_configs", ["deviceTierConfigId": .string("5")], writes: false, provider: artifactProvider(log))
        #expect(try structured(ToolOutput.DeviceTierConfigs.self, of: one).deviceTierConfigs.count == 1)
        #expect(log.all.last?.path == "\(api)/deviceTierConfigs/5")
        let mixed: [String: Value] = ["deviceTierConfigId": .string("5"), "pageToken": .string("n2")]
        #expect(await failure("play_list_device_tier_configs", mixed, provider: artifactProvider(log))?.contains("drop") == true)
    }

    @Test("play_list_system_apk_variants lists variants or reads one")
    func systemApkVariants() async throws {
        let log = ArtifactRequestLog()
        let list = try await call(
            "play_list_system_apk_variants", ["versionCode": .int(42)], writes: false, provider: artifactProvider(log))
        #expect(try text(of: list).contains("- variant 1  ABIs x86_64  320 dpi"))
        let one = try await call(
            "play_list_system_apk_variants", ["versionCode": .int(42), "variantId": .int(1)], writes: false,
            provider: artifactProvider(log))
        #expect(try text(of: one).contains("options rotated"))
        #expect(log.all.map(\.path) == ["\(api)/systemApks/42/variants", "\(api)/systemApks/42/variants/1"])
    }
}

@Suite("Release artifact write tools", .serialized)
struct ArtifactWriteToolTests {

    static let writeTools = [
        "play_create_track", "play_upload_deobfuscation_file", "play_manage_expansion_file", "play_add_externally_hosted_apk",
        "play_upload_internal_sharing_artifact", "play_manage_app_recovery", "play_create_device_tier_config",
        "play_create_system_apk_variant", "play_download_apk",
    ]

    static let editScopedTools = [
        "play_create_track", "play_upload_deobfuscation_file", "play_manage_expansion_file", "play_add_externally_hosted_apk",
    ]

    @Test("artifact write tools are hidden and refused while writes are disabled", arguments: writeTools)
    func gated(tool: String) async throws {
        #expect(!PlayTools.specs(writesEnabled: false).contains { $0.name == tool })
        #expect(PlayTools.specs(writesEnabled: true).contains { $0.name == tool && !$0.isReadOnly })
        let log = ArtifactRequestLog()
        do {
            _ = try await call(tool, [:], writes: false, provider: artifactProvider(log))
            Issue.record("Expected \(tool) to be refused")
        } catch let error as GoogleAPIError {
            #expect(error.localizedDescription.contains("GOOGLE_PLAY_ENABLE_WRITES"))
        }
        #expect(log.all.isEmpty)
    }

    @Test("edit-scoped artifact writes take the commit arguments", arguments: editScopedTools)
    func takeCommitArguments(tool: String) throws {
        let spec = try #require(PlayTools.allSpecs.first { $0.name == tool })
        #expect(Set(spec.arguments.map(\.name)).isSuperset(of: PlayTools.commitArguments.map(\.name)))
    }

    @Test("play_create_track creates a closed testing track and commits once with errorIfInReview")
    func createTrack() async throws {
        let log = ArtifactRequestLog()
        let result = try await call("play_create_track", ["track": .string("qa")], provider: artifactProvider(log))
        #expect(try text(of: result).contains("created closed testing track 'qa' (DEFAULT)"))
        #expect(try structured(ToolOutput.TrackCreation.self, of: result).editId == "e1")
        #expect(log.commits.count == 1)
        #expect(log.commits.first?.query == "changesInReviewBehavior=ERROR_IF_IN_REVIEW")
        let create = try #require(log.all.first { $0.path == "\(api)/edits/e1/tracks" })
        #expect(create.body?.contains(#""type":"CLOSED_TESTING""#) == true)
    }

    @Test("play_create_track deletes the edit when Play refuses, and checks the prefix before any request")
    func createTrackFailure() async throws {
        let log = ArtifactRequestLog()
        let refused = await failure(
            "play_create_track", ["track": .string("qa")],
            provider: artifactProvider(log) { method, path in
                method == "POST" && path.hasSuffix("/edits/e1/tracks") ? (400, #"{"error":{"message":"Track exists"}}"#) : nil
            })
        #expect(refused?.contains("Track exists") == true)
        #expect(log.commits.isEmpty)
        #expect(log.all.last?.method == "DELETE")

        let early = ArtifactRequestLog()
        let mismatch: [String: Value] = ["track": .string("qa"), "formFactor": .string("WEAR")]
        #expect(await failure("play_create_track", mismatch, provider: artifactProvider(early))?.contains("wear:") == true)
        #expect(early.all.isEmpty)
    }

    @Test("play_upload_deobfuscation_file infers the type, uploads, and commits once")
    func uploadDeobfuscation() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mapping = try file("mapping.txt", in: directory, bytes: Array("a -> b:\n".utf8))
        let log = ArtifactRequestLog()
        let result = try await call(
            "play_upload_deobfuscation_file", ["versionCode": .int(42), "filePath": .string(mapping.path)],
            provider: artifactProvider(log))
        #expect(try text(of: result).contains("as the proguard deobfuscation file of version 42"))
        let payload = try structured(ToolOutput.DeobfuscationUpload.self, of: result)
        #expect(payload.byteCount == 8 && payload.deobfuscationFileType == "proguard")
        #expect(log.all.contains { $0.path == "/upload\(api)/edits/e1/apks/42/deobfuscationFiles/proguard" })
        #expect(log.commits.count == 1)

        let early = ArtifactRequestLog()
        let unknown = try file("symbols.tar", in: directory)
        #expect(
            await failure(
                "play_upload_deobfuscation_file", ["versionCode": .int(42), "filePath": .string(unknown.path)],
                provider: artifactProvider(early))?.contains("deobfuscationFileType") == true)
        #expect(
            await failure(
                "play_upload_deobfuscation_file",
                [
                    "versionCode": .int(42), "filePath": .string(mapping.path), "deobfuscationFileType": .string("nativeCode"),
                ],
                provider: artifactProvider(early)) != nil)
        #expect(early.all.isEmpty)
    }

    @Test("play_manage_expansion_file uploads or references, refusing arguments of the other action")
    func manageExpansion() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let obb = try file("main.obb", in: directory, bytes: [1, 2, 3])
        let log = ArtifactRequestLog()
        let uploaded = try await call(
            "play_manage_expansion_file",
            [
                "action": .string("upload"), "apkVersionCode": .int(42), "expansionFileType": .string("main"),
                "filePath": .string(obb.path),
            ],
            provider: artifactProvider(log))
        #expect(try text(of: uploaded).contains("as the main expansion file of APK 42"))
        #expect(try structured(ToolOutput.ExpansionFileChange.self, of: uploaded).byteCount == 3)

        let referenced = try await call(
            "play_manage_expansion_file",
            [
                "action": .string("reference"), "apkVersionCode": .int(42), "expansionFileType": .string("patch"),
                "referencesVersion": .int(41),
            ],
            provider: artifactProvider(log))
        #expect(try text(of: referenced).contains("now reuses the one of APK 41"))
        let put = try #require(log.all.first { $0.method == "PUT" })
        #expect(put.path == "\(api)/edits/e1/apks/42/expansionFiles/patch")
        #expect(put.body == #"{"referencesVersion":41}"#)
        #expect(log.commits.count == 2)

        let early = ArtifactRequestLog()
        let mixed: [String: Value] = [
            "action": .string("reference"), "apkVersionCode": .int(42), "expansionFileType": .string("patch"),
            "referencesVersion": .int(41), "filePath": .string(obb.path),
        ]
        #expect(await failure("play_manage_expansion_file", mixed, provider: artifactProvider(early))?.contains("filePath") == true)
        #expect(early.all.isEmpty)
    }

    @Test("play_add_externally_hosted_apk fills the package name, releases to a track, and commits")
    func externallyHosted() async throws {
        let log = ArtifactRequestLog()
        let body = #"{"externallyHostedApk":{"versionCode":42,"externallyHostedUrl":"https://downloads.example.test/app.apk"}}"#
        let result = try await call(
            "play_add_externally_hosted_apk", ["body": .string(body), "track": .string("production")],
            provider: artifactProvider(log))
        #expect(try text(of: result).contains("registered externally hosted APK 42 and released it to 'production' (completed)"))
        let post = try #require(log.all.first { $0.path.hasSuffix("/externallyHosted") })
        #expect(post.body?.contains(#""packageName":"com.example.app""#) == true)
        #expect(log.all.contains { $0.method == "PUT" && $0.path == "\(api)/edits/e1/tracks/production" })
        #expect(log.commits.count == 1)

        let early = ArtifactRequestLog()
        let other = #"{"externallyHostedApk":{"packageName":"com.example.other","versionCode":42}}"#
        #expect(await failure("play_add_externally_hosted_apk", ["body": .string(other)], provider: artifactProvider(early)) != nil)
        #expect(await failure("play_add_externally_hosted_apk", ["body": .string("[]")], provider: artifactProvider(early)) != nil)
        #expect(
            await failure(
                "play_add_externally_hosted_apk", ["body": .string(body), "status": .string("draft")],
                provider: artifactProvider(early))?.contains("need track") == true)
        #expect(early.all.isEmpty)
    }

    @Test("play_upload_internal_sharing_artifact returns the download link")
    func internalSharing() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let aab = try file("app.aab", in: directory)
        let log = ArtifactRequestLog()
        let result = try await call(
            "play_upload_internal_sharing_artifact", ["filePath": .string(aab.path)], provider: artifactProvider(log))
        #expect(try text(of: result).contains("Download link: https://play.google.com/apps/test/abc"))
        let payload = try structured(ToolOutput.InternalSharingUpload.self, of: result)
        #expect(payload.kind == "bundle" && payload.artifact.certificateFingerprint == "AB:CD")
        #expect(log.all.map(\.path) == ["/upload/androidpublisher/v3/applications/internalappsharing/com.example.app/artifacts/bundle"])

        let other = try file("app.zip", in: directory)
        #expect(
            await failure("play_upload_internal_sharing_artifact", ["filePath": .string(other.path)], provider: artifactProvider(log))
                != nil)
        #expect(log.all.count == 1)
    }

    @Test("play_manage_app_recovery creates drafts, and deploy, cancel, and addTargeting need confirm")
    func appRecovery() async throws {
        let log = ArtifactRequestLog()
        let created = try await call(
            "play_manage_app_recovery",
            [
                "action": .string("create"),
                "body": .string(
                    #"{"targeting":{"allUsers":{"isAllUsersRequested":true}},"remoteInAppUpdate":{"isRemoteInAppUpdateRequested":true}}"#
                ),
            ],
            provider: artifactProvider(log))
        #expect(try text(of: created).contains("Created draft app recovery action 10"))

        let deploy: [String: Value] = ["action": .string("deploy"), "appRecoveryId": .string("10")]
        let refused = await failure("play_manage_app_recovery", deploy, provider: artifactProvider(log))
        #expect(refused?.contains("every targeted user immediately") == true)
        #expect(refused?.contains("confirm: true") == true)
        #expect(log.all.count == 1)

        var confirmed = deploy
        confirmed["confirm"] = .bool(true)
        #expect(try text(of: await call("play_manage_app_recovery", confirmed, provider: artifactProvider(log))).contains("Deployed"))
        #expect(log.all.last?.path == "\(api)/appRecoveries/10:deploy")

        let cancel: [String: Value] = ["action": .string("cancel"), "appRecoveryId": .string("10"), "confirm": .bool(true)]
        _ = try await call("play_manage_app_recovery", cancel, provider: artifactProvider(log))
        #expect(log.all.last?.path == "\(api)/appRecoveries/10:cancel")

        let widen: [String: Value] = [
            "action": .string("addTargeting"), "appRecoveryId": .string("10"),
            "body": .string(#"{"targetingUpdate":{"regions":{"regionCode":["CA"]}}}"#),
        ]
        #expect(await failure("play_manage_app_recovery", widen, provider: artifactProvider(log))?.contains("regions CA") == true)
        var widenConfirmed = widen
        widenConfirmed["confirm"] = .bool(true)
        _ = try await call("play_manage_app_recovery", widenConfirmed, provider: artifactProvider(log))
        #expect(log.all.last?.body == #"{"targetingUpdate":{"regions":{"regionCode":["CA"]}}}"#)
        #expect(log.all.count == 4)

        var badBody = widenConfirmed
        badBody["body"] = .string(#"{"regions":{"regionCode":["CA"]}}"#)
        #expect(await failure("play_manage_app_recovery", badBody, provider: artifactProvider(log))?.contains("targetingUpdate") == true)
        let stray: [String: Value] = ["action": .string("create"), "body": .string("{}"), "appRecoveryId": .string("1")]
        #expect(await failure("play_manage_app_recovery", stray, provider: artifactProvider(log))?.contains("appRecoveryId") == true)
        #expect(log.all.count == 4)
    }

    @Test("play_create_device_tier_config and play_create_system_apk_variant post the body")
    func createDeviceTooling() async throws {
        let log = ArtifactRequestLog()
        let config = try await call(
            "play_create_device_tier_config",
            ["body": .string(#"{"deviceGroups":[{"name":"high"}]}"#), "allowUnknownDevices": .bool(true)],
            provider: artifactProvider(log))
        #expect(try text(of: config).contains("Created device tier config 77"))
        #expect(log.all.last?.query == "allowUnknownDevices=true")

        let variant = try await call(
            "play_create_system_apk_variant",
            ["versionCode": .int(42), "body": .string(#"{"deviceSpec":{"supportedAbis":["arm64-v8a"]}}"#)],
            provider: artifactProvider(log))
        #expect(try text(of: variant).contains("Created system APK variant 3 of version 42"))
        #expect(log.all.last?.path == "\(api)/systemApks/42/variants")

        #expect(await failure("play_create_device_tier_config", ["body": .string("not json")], provider: artifactProvider(log)) != nil)
        #expect(
            await failure(
                "play_create_system_apk_variant", ["versionCode": .int(42), "body": .string(#"{"variantId":1}"#)],
                provider: artifactProvider(log)) != nil)
        #expect(log.all.count == 2)
    }

    @Test("play_download_apk writes the file, returns path, size, and SHA-256, and refuses to overwrite")
    func download() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("universal.apk").path
        let log = ArtifactRequestLog()
        let arguments: [String: Value] = [
            "source": .string("generated"), "versionCode": .int(42), "downloadId": .string("u1"),
            "outputPath": .string(target),
        ]
        let result = try await call("play_download_apk", arguments, provider: artifactProvider(log))
        let payload = try structured(ToolOutput.ApkDownload.self, of: result)
        #expect(payload.file.byteCount == apkText.utf8.count)
        #expect(payload.file.sha256 == "f9d2be0362d1057edf212838744649c1a7d186c1b0ceb7a4bd97bd9362a0c9a7")
        #expect(try text(of: result).contains("Wrote \(apkText.utf8.count) bytes to"))
        #expect(!(try text(of: result)).contains("generated-apk-bytes"))
        #expect(log.all.first?.path == "\(api)/generatedApks/42/downloads/u1:download")

        #expect(await failure("play_download_apk", arguments, provider: artifactProvider(log))?.contains("already exists") == true)
        #expect(log.all.count == 1)
        var overwrite = arguments
        overwrite["overwrite"] = .bool(true)
        _ = try await call("play_download_apk", overwrite, provider: artifactProvider(log))
        #expect(log.all.count == 2)

        let system: [String: Value] = [
            "source": .string("systemApk"), "versionCode": .int(42), "variantId": .int(3),
            "outputPath": .string(directory.appendingPathComponent("system.apk").path),
        ]
        _ = try await call("play_download_apk", system, provider: artifactProvider(log))
        #expect(log.all.last?.path == "\(api)/systemApks/42/variants/3:download")

        var mixed = system
        mixed["downloadId"] = .string("u1")
        #expect(await failure("play_download_apk", mixed, provider: artifactProvider(log))?.contains("downloadId") == true)
        #expect(log.all.count == 3)
    }
}
