import Foundation
import GoogleAuthKit
import GooglePlayKit
import MCP

/// Write tools for release artifacts and device tooling. The edit-scoped ones (tracks,
/// deobfuscation files, expansion files, externally hosted APKs) commit one edit each and take
/// ``PlayTools/commitArguments``; the rest apply as soon as Google accepts them. The download tool
/// changes nothing on Play but writes a local file, which is why it is here and not a read.
extension PlayTools {

    /// The tool-facing form factors of a new track, Google's enum values.
    static let trackFormFactors = GooglePlayTrackFormFactor.allCases.map(\.rawValue)

    /// The tool-facing deobfuscation file types, Google's enum values.
    static let deobfuscationFileTypes = GooglePlayDeobfuscationFileType.allCases.map(\.rawValue)

    /// The names of the commit arguments, allowed by every action of an edit-scoped tool.
    static let commitArgumentNames = Set(commitArguments.map(\.name))

    private static let appRecoveryConfirmArgument = ToolArgument.boolean(
        "confirm", "Must be true for deploy, cancel, and addTargeting, once the user has agreed to that exact change.")

    // MARK: - Write tools

    static let artifactWriteSpecs: [ToolSpec] = [
        ToolSpec(
            name: "play_create_track",
            description: """
                Create a custom closed testing track in one edit and one commit. Google creates only \
                closed testing tracks. A Wear OS or Automotive track's name carries its prefix \
                (wear:qa, automotive:qa); formFactor defaults from it. Add testers with \
                play_set_track_testers and release to it with play_promote_release or play_upload_and_release.
                """,
            arguments: [
                packageArgument,
                .string("track", "Name of the new track, e.g. qa or wear:qa.", required: true),
                .string(
                    "formFactor", "Form factor of the track. Defaults from the name's prefix.",
                    allowedValues: trackFormFactors),
            ] + commitArguments,
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let track = try arguments.require("track")
            let formFactor = try arguments.choice("formFactor", from: trackFormFactors)
                .flatMap(GooglePlayTrackFormFactor.init(rawValue:))
            let config = try GooglePlayClient.validatedTrackConfig(track: track, formFactor: formFactor)
            let committed = try await client().createClosedTestingTrack(
                packageName: packageName, track: config.track, formFactor: config.formFactor,
                commitOptions: arguments.commitOptions())
            let output = ToolOutput.TrackCreation(
                packageName: packageName, editId: committed.editId, formFactor: config.formFactor.rawValue,
                track: committed.value)
            return try .rendered(
                "Committed edit \(committed.editId) for \(packageName): created closed testing track "
                    + "'\(committed.value.track)' (\(config.formFactor.rawValue)).",
                structured: output)
        },

        ToolSpec(
            name: "play_upload_deobfuscation_file",
            description: """
                Upload a ProGuard/R8 mapping file (mapping.txt) or native debug symbols \
                (native-debug-symbols.zip) for a version code that is already uploaded, bundle or APK, \
                so Play Console and the vitals tools show readable stack traces. Use it after a release \
                whose crash reports show obfuscated names, or right after play_upload_and_release. One \
                file per call, in one edit and one commit; a later upload of the same type replaces the \
                earlier one. Files: .txt for proguard, .zip for nativeCode, at most \
                \(GooglePlayClient.deobfuscationFileByteLimit) bytes.
                """,
            arguments: [
                packageArgument,
                versionCodeArgument("Version code the file belongs to."),
                .string("filePath", "Absolute path to mapping.txt or native-debug-symbols.zip.", required: true),
                .string(
                    "deobfuscationFileType", "proguard (mapping file) or nativeCode (symbols). Defaults from the extension.",
                    allowedValues: deobfuscationFileTypes),
            ] + commitArguments,
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let versionCode = try requiredInt(arguments, "versionCode")
            let fileURL = URL(fileURLWithPath: try arguments.require("filePath"))
            let type = try deobfuscationFileType(arguments, fileURL: fileURL)
            let size = try GooglePlayClient.checkedDeobfuscationFile(at: fileURL, type: type)
            await OperationProgress.report?(10, "Uploading deobfuscation file")
            let committed = try await client().uploadDeobfuscationFile(
                packageName: packageName, versionCode: versionCode, type: type, fileURL: fileURL,
                commitOptions: arguments.commitOptions())
            let output = ToolOutput.DeobfuscationUpload(
                packageName: packageName, editId: committed.editId, versionCode: versionCode,
                deobfuscationFileType: type.rawValue, fileName: fileURL.lastPathComponent, byteCount: size,
                deobfuscationFile: committed.value)
            return try .rendered(
                "Committed edit \(committed.editId) for \(packageName): uploaded \(fileURL.lastPathComponent) "
                    + "(\(size) bytes) as the \(type.rawValue) deobfuscation file of version \(versionCode).",
                structured: output)
        },

        ToolSpec(
            name: "play_manage_expansion_file",
            description: """
                Change an APK's expansion file (OBB) in one edit and one commit. upload: attach a local \
                .obb file (at most \(GooglePlayClient.expansionFileByteLimit) bytes). reference: reuse the \
                file already uploaded for another APK (referencesVersion) instead of uploading it again. \
                Expansion files exist only for APKs; read the current state with play_get_expansion_files.
                """,
            arguments: [
                packageArgument,
                actionArgument(["upload", "reference"], "What to do."),
                versionCodeArgument("Version code of the APK to change.", name: "apkVersionCode"),
                .string("expansionFileType", "Which expansion file.", required: true, allowedValues: expansionFileTypes),
                .string("filePath", "For upload: absolute path to the .obb file."),
                .integer("referencesVersion", "For reference: version code of the APK whose file to reuse.", minimum: 1),
            ] + commitArguments,
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(arguments, ["upload", "reference"])
            let versionCode = try requiredInt(arguments, "apkVersionCode")
            guard
                let type = try arguments.choice("expansionFileType", from: expansionFileTypes)
                    .flatMap(GooglePlayExpansionFileType.init(rawValue:))
            else {
                throw GoogleAPIError.invalidConfiguration(reason: "Missing required argument 'expansionFileType'.")
            }
            let base = commitArgumentNames.union(["apkVersionCode", "expansionFileType"])
            if action == "upload" {
                try rejectUnused(arguments, action: action, allowed: base.union(["filePath"]))
                let fileURL = URL(fileURLWithPath: try arguments.require("filePath"))
                let size = try GooglePlayClient.checkedExpansionFile(at: fileURL)
                let committed = try await client().uploadExpansionFile(
                    packageName: packageName, apkVersionCode: versionCode, type: type, fileURL: fileURL,
                    commitOptions: arguments.commitOptions())
                let output = ToolOutput.ExpansionFileChange(
                    packageName: packageName, editId: committed.editId, action: action, apkVersionCode: versionCode,
                    expansionFileType: type.rawValue, expansionFile: committed.value, fileName: fileURL.lastPathComponent,
                    byteCount: size)
                return try .rendered(
                    "Committed edit \(committed.editId) for \(packageName): uploaded \(fileURL.lastPathComponent) "
                        + "(\(size) bytes) as the \(type.rawValue) expansion file of APK \(versionCode).",
                    structured: output)
            }
            try rejectUnused(arguments, action: action, allowed: base.union(["referencesVersion"]))
            let referenced = try requiredInt(arguments, "referencesVersion")
            let committed = try await client().referenceExpansionFile(
                packageName: packageName, apkVersionCode: versionCode, type: type, referencesVersion: referenced,
                commitOptions: arguments.commitOptions())
            let output = ToolOutput.ExpansionFileChange(
                packageName: packageName, editId: committed.editId, action: action, apkVersionCode: versionCode,
                expansionFileType: type.rawValue, expansionFile: committed.value)
            return try .rendered(
                "Committed edit \(committed.editId) for \(packageName): the \(type.rawValue) expansion file of APK "
                    + "\(versionCode) now reuses the one of APK \(referenced).",
                structured: output)
        },

        ToolSpec(
            name: "play_add_externally_hosted_apk",
            description: """
                Register an APK hosted at your own https URL instead of uploading it, in one edit and one \
                commit; optionally release it to a track in the same edit. That release replaces only what it \
                supersedes: completed (the default) replaces the completed and staged releases, and any \
                other status keeps the completed release users already have. Google allows this only for Managed \
                Play apps restricted to an organization. To upload an APK file to Play, use \
                play_upload_and_release with apkPath.
                """,
            arguments: [
                packageArgument,
                .string(
                    "body",
                    """
                    The request as a JSON object in Google's ApksAddExternallyHostedRequest shape, e.g. \
                    {"externallyHostedApk":{"packageName":"com.example.app","versionCode":42,"versionName":"4.2",\
                    "externallyHostedUrl":"https://downloads.example.test/app-42.apk","fileSize":"10485760",\
                    "fileSha256Base64":"…","fileSha1Base64":"…","certificateBase64s":["…"],"minimumSdk":24,\
                    "applicationLabel":"Example"}}. packageName is filled in; if given it must match.
                    """,
                    required: true),
                .string("track", "Track to release the version code to. Omit to only register the APK."),
                .string("releaseName", "With track: release name shown in the Play Console."),
                .string("status", "With track: release status. Defaults to completed.", allowedValues: releaseStatuses),
                .number(
                    "userFraction", "With track: staged rollout fraction, strictly between 0 and 1, for inProgress or halted.",
                    exclusiveMinimum: 0, exclusiveMaximum: 1),
            ] + commitArguments,
            title: "Add Externally Hosted APK",
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let apk = try externallyHostedApk(arguments, packageName: packageName)
            let track = try arguments.string("track")
            let status = try arguments.choice("status", from: releaseStatuses).flatMap(GooglePlayReleaseStatus.init(rawValue:))
            let userFraction = try arguments.double("userFraction")
            let releaseName = try arguments.string("releaseName")
            if track == nil, status != nil || userFraction != nil || releaseName != nil {
                throw GoogleAPIError.invalidConfiguration(reason: "releaseName, status, and userFraction need track.")
            }
            let committed = try await client().addExternallyHostedApk(
                packageName: packageName, apk: apk, track: track, releaseName: releaseName,
                status: status ?? .completed, userFraction: userFraction, commitOptions: arguments.commitOptions())
            let versionCode = apk.versionCode ?? 0
            let output = ToolOutput.ExternallyHostedApkAdded(
                packageName: packageName, editId: committed.editId, versionCode: versionCode, track: track,
                status: track == nil ? nil : (status ?? .completed).rawValue, userFraction: userFraction,
                externallyHostedApk: committed.value)
            let released = track.map { " and released it to '\($0)' (\((status ?? .completed).rawValue))" } ?? ""
            return try .rendered(
                "Committed edit \(committed.editId) for \(packageName): registered externally hosted APK \(versionCode)"
                    + "\(released).",
                structured: output)
        },

        ToolSpec(
            name: "play_upload_internal_sharing_artifact",
            description: """
                Upload a local .apk or .aab to internal app sharing and return its download link and \
                signing certificate fingerprint. Not edit-scoped and not reviewed: the link works at once \
                for the app's internal app sharing testers, and nothing reaches any track. Limits: APK \
                \(GooglePlayClient.internalSharingApkByteLimit) bytes, bundle \
                \(GooglePlayClient.internalSharingBundleByteLimit) bytes.
                """,
            arguments: [
                packageArgument,
                .string("filePath", "Absolute path to the .apk or .aab.", required: true),
            ],
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let fileURL = URL(fileURLWithPath: try arguments.require("filePath"))
            let kind: GooglePlayInternalSharingArtifactKind
            switch fileURL.pathExtension.lowercased() {
            case "apk": kind = .apk
            case "aab": kind = .bundle
            default:
                throw GoogleAPIError.invalidConfiguration(reason: "'\(fileURL.lastPathComponent)' is not an .apk or .aab file.")
            }
            let size = try GooglePlayClient.checkedInternalSharingArtifact(at: fileURL, kind: kind)
            await OperationProgress.report?(10, "Uploading sharing artifact")
            let artifact = try await client().uploadInternalSharingArtifact(packageName: packageName, kind: kind, fileURL: fileURL)
            let output = ToolOutput.InternalSharingUpload(
                packageName: packageName, kind: kind.rawValue, fileName: fileURL.lastPathComponent, byteCount: size,
                artifact: artifact)
            return try .rendered(
                """
                Uploaded \(fileURL.lastPathComponent) (\(size) bytes) to internal app sharing for \(packageName).
                Download link: \(artifact.downloadUrl ?? "not returned")
                Certificate SHA-256: \(artifact.certificateFingerprint ?? "—")
                Artifact SHA-256: \(artifact.sha256 ?? "—")
                """,
                structured: output)
        },

        ToolSpec(
            name: "play_manage_app_recovery",
            description: """
                Manage app recovery actions, which push users of a broken version to update (remote \
                in-app update). Not edit-scoped. create: a DRAFT action from body; it reaches no one \
                until deployed. deploy: activates a draft for every targeted user at once; it cannot be \
                undone, only cancelled. cancel: stops an action for good. addTargeting: widens an \
                action's targeting (only criteria it was created with); on an active action the new \
                users are affected at once. deploy, cancel, and addTargeting need confirm. Read \
                play_list_app_recoveries first.
                """,
            arguments: [
                packageArgument,
                actionArgument(["create", "deploy", "cancel", "addTargeting"], "What to do."),
                .string("appRecoveryId", "For deploy, cancel, and addTargeting: the action's id from play_list_app_recoveries."),
                .string(
                    "body",
                    """
                    For create: Google's CreateDraftAppRecoveryRequest, e.g. {"targeting":{"versionList":\
                    {"versionCodes":["412"]},"regions":{"regionCode":["US"]}},"remoteInAppUpdate":\
                    {"isRemoteInAppUpdateRequested":true}}. For addTargeting: Google's AddTargetingRequest, e.g. \
                    {"targetingUpdate":{"regions":{"regionCode":["CA"]}}}.
                    """),
                appRecoveryConfirmArgument,
            ],
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(arguments, ["create", "deploy", "cancel", "addTargeting"])
            if action == "create" {
                try rejectUnused(arguments, action: action, allowed: ["body"])
                let request = try GooglePlayJSON.object(parsing: try arguments.require("body"), name: "body")
                let created = try await client().createAppRecovery(packageName: packageName, request: request)
                return try .rendered(
                    "Created draft app recovery action \(created.appRecoveryId ?? "?") for \(packageName) "
                        + "(\(readableEnum(created.status, prefix: "RECOVERY_STATUS_"))). It reaches no one until deployed.",
                    structured: ToolOutput.AppRecoveryChange(
                        packageName: packageName, action: action, appRecoveryId: created.appRecoveryId, recoveryAction: created))
            }
            let id = try arguments.require("appRecoveryId")
            let name = "app recovery action '\(id)' of \(packageName)"
            let play: GooglePlayClient
            let done: String
            switch action {
            case "deploy":
                try rejectUnused(arguments, action: action, allowed: ["appRecoveryId", "confirm"])
                try requireConfirmation(
                    arguments, "confirm",
                    "Deploying \(name) activates it for every targeted user immediately; it cannot return to draft.")
                play = try client()
                try await play.deployAppRecovery(packageName: packageName, appRecoveryId: id)
                done = "Deployed \(name); it is active for every targeted user."
            case "cancel":
                try rejectUnused(arguments, action: action, allowed: ["appRecoveryId", "confirm"])
                try requireConfirmation(arguments, "confirm", "This cancels \(name) for good; it cannot be resumed.")
                play = try client()
                try await play.cancelAppRecovery(packageName: packageName, appRecoveryId: id)
                done = "Cancelled \(name)."
            default:
                try rejectUnused(arguments, action: action, allowed: ["appRecoveryId", "body", "confirm"])
                let update = try targetingUpdate(arguments)
                try requireConfirmation(
                    arguments, "confirm",
                    "This widens the targeting of \(name) (\(summary(of: update))); if it is active, the newly targeted "
                        + "users are affected at once.")
                play = try client()
                try await play.addAppRecoveryTargeting(packageName: packageName, appRecoveryId: id, targetingUpdate: update)
                done = "Widened the targeting of \(name): \(summary(of: update))."
            }
            return try .rendered(
                done,
                structured: ToolOutput.AppRecoveryChange(
                    packageName: packageName, action: action, appRecoveryId: id, recoveryAction: nil))
        },

        ToolSpec(
            name: "play_create_device_tier_config",
            description: """
                Create a device tier config (device groups, tiers, and user country sets) for targeting \
                asset delivery by device. Not edit-scoped; it applies at once and the API cannot change or \
                delete it afterwards, so show the user the body first. Bundles reference it by its \
                deviceTierConfigId.
                """,
            arguments: [
                packageArgument,
                .string(
                    "body",
                    """
                    The DeviceTierConfig as a JSON object, in Google's shape, e.g. {"deviceGroups":[{"name":"high_ram",\
                    "deviceSelectors":[{"deviceRam":{"minBytes":"8000000000"}}]}],"deviceTierSet":{"deviceTiers":\
                    [{"level":1,"deviceGroupNames":["high_ram"]}]}}. deviceTierConfigId is assigned by Google.
                    """,
                    required: true),
                .boolean("allowUnknownDevices", "Accept device ids that Play's device catalog does not know."),
            ],
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let body = try GooglePlayJSON.object(parsing: try arguments.require("body"), name: "body")
            let created = try await client().createDeviceTierConfig(
                packageName: packageName, config: GooglePlayDeviceTierConfig(json: body),
                allowUnknownDevices: arguments.bool("allowUnknownDevices"))
            let output = ToolOutput.DeviceTierConfigCreation(packageName: packageName, deviceTierConfig: created)
            return try .rendered(
                "Created device tier config \(created.deviceTierConfigId ?? "?") for \(packageName).\n"
                    + render(deviceTierConfigs: .init(packageName: packageName, deviceTierConfigs: [created], nextPageToken: nil))
                    .split(separator: "\n").dropFirst().joined(separator: "\n"),
                structured: output)
        },

        ToolSpec(
            name: "play_create_system_apk_variant",
            description: """
                Build an APK suitable for a device's system image from an uploaded app bundle version, for \
                one device spec. Not edit-scoped and not released anywhere. Download it with \
                play_download_apk (source systemApk) once created.
                """,
            arguments: [
                packageArgument,
                versionCodeArgument("Version code of the uploaded app bundle."),
                .string(
                    "body",
                    """
                    The Variant as a JSON object, in Google's shape, e.g. {"deviceSpec":{"supportedAbis":["arm64-v8a"],\
                    "screenDensity":420,"supportedLocales":["en-US"]},"options":{"uncompressedDexFiles":true}}. \
                    variantId is assigned by Google.
                    """,
                    required: true),
            ],
            title: "Create System APK Variant",
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let versionCode = try requiredInt(arguments, "versionCode")
            let body = try GooglePlayJSON.object(parsing: try arguments.require("body"), name: "body")
            let variant = try await client().createSystemApkVariant(
                packageName: packageName, versionCode: versionCode, variant: GooglePlaySystemApkVariant(json: body))
            let output = ToolOutput.SystemApkVariantCreation(packageName: packageName, versionCode: versionCode, variant: variant)
            return try .rendered(
                "Created system APK variant \(variant.variantId.map(String.init) ?? "?") of version \(versionCode) for "
                    + "\(packageName).",
                structured: output)
        },

        ToolSpec(
            name: "play_download_apk",
            description: """
                Download an APK to a local file: one Google generated from a bundle (source generated, \
                downloadId from play_list_generated_apks) or a system APK variant (source systemApk, \
                variantId from play_list_system_apk_variants). Changes nothing on Play, but writes to the \
                local disk, so it needs the write switch. The file goes only to outputPath, an absolute \
                .apk path in an existing directory; an existing file is kept unless overwrite is true. \
                Returns the path, size, and SHA-256, never the content. At most \
                \(GooglePlayClient.mediaDownloadByteLimit) bytes.
                """,
            arguments: [
                packageArgument,
                .string("source", "generated or systemApk.", required: true, allowedValues: ["generated", "systemApk"]),
                versionCodeArgument("Version code of the app bundle."),
                .string("downloadId", "For generated: the APK's downloadId."),
                .integer("variantId", "For systemApk: the variant's id.", minimum: 0),
                .string("outputPath", "Absolute path of the .apk file to write, e.g. /tmp/app-universal.apk.", required: true),
                .boolean("overwrite", "Replace a file already at outputPath."),
            ],
            title: "Download APK",
            isReadOnly: false
        ) { arguments, client in
            let packageName = try arguments.packageName()
            guard let source = try arguments.choice("source", from: ["generated", "systemApk"]) else {
                throw GoogleAPIError.invalidConfiguration(reason: "Missing required argument 'source'.")
            }
            let versionCode = try requiredInt(arguments, "versionCode")
            let outputPath = try arguments.require("outputPath")
            let overwrite = try arguments.bool("overwrite") ?? false
            let common: Set<String> = ["packageName", "source", "versionCode", "outputPath", "overwrite"]
            await OperationProgress.report?(10, "Downloading and hashing APK")
            let file: GooglePlayDownloadedFile
            var downloadId: String?
            var variantId: Int?
            if source == "generated" {
                try rejectUnusedArguments(arguments, context: "source generated", allowed: common.union(["downloadId"]))
                let id = try arguments.require("downloadId")
                downloadId = id
                file = try await client().downloadGeneratedApk(
                    packageName: packageName, versionCode: versionCode, downloadId: id, to: outputPath, overwrite: overwrite)
            } else {
                try rejectUnusedArguments(arguments, context: "source systemApk", allowed: common.union(["variantId"]))
                let id = try requiredInt(arguments, "variantId", minimum: 0)
                variantId = id
                file = try await client().downloadSystemApk(
                    packageName: packageName, versionCode: versionCode, variantId: id, to: outputPath, overwrite: overwrite)
            }
            let output = ToolOutput.ApkDownload(
                packageName: packageName, source: source, versionCode: versionCode, downloadId: downloadId,
                variantId: variantId, file: file)
            return try .rendered(
                "Wrote \(file.byteCount) bytes to \(file.path) (sha256 \(file.sha256)) from version \(versionCode) of "
                    + "\(packageName).",
                structured: output)
        },
    ]

    // MARK: - Argument helpers

    /// The deobfuscation file type argument, or the one the file's extension implies.
    static func deobfuscationFileType(_ arguments: ToolArguments, fileURL: URL) throws -> GooglePlayDeobfuscationFileType {
        if let raw = try arguments.choice("deobfuscationFileType", from: deobfuscationFileTypes),
            let type = GooglePlayDeobfuscationFileType(rawValue: raw)
        {
            return type
        }
        let byExtension = GooglePlayDeobfuscationFileType.allCases.first {
            $0.fileExtension == fileURL.pathExtension.lowercased()
        }
        guard let byExtension else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Pass deobfuscationFileType, or a .txt mapping file or .zip of native symbols, not "
                    + "'\(fileURL.lastPathComponent)'.")
        }
        return byExtension
    }

    /// Fails when the call supplied an argument outside `allowed`, naming `context`.
    static func rejectUnusedArguments(_ arguments: ToolArguments, context: String, allowed: Set<String>) throws {
        let unused = arguments.suppliedKeys.subtracting(allowed)
        guard unused.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "With \(context), remove \(unused.sorted().joined(separator: ", ")); it does not apply.")
        }
    }

    /// The externally hosted APK in an `ApksAddExternallyHostedRequest` body, with its package name
    /// filled in or checked.
    static func externallyHostedApk(_ arguments: ToolArguments, packageName: String) throws -> GooglePlayExternallyHostedApk {
        let body = try GooglePlayJSON.object(parsing: try arguments.require("body"), name: "body")
        let unknown = Set(body.keys).subtracting(["externallyHostedApk"])
        guard unknown.isEmpty, var apk = body["externallyHostedApk"]?.objectValue else {
            throw GoogleAPIError.invalidConfiguration(
                reason: #"body must be {"externallyHostedApk":{…}}, Google's ApksAddExternallyHostedRequest."#)
        }
        switch apk["packageName"] {
        case nil, .null?:
            apk["packageName"] = .string(packageName)
        case .string(let value)? where value == packageName:
            break
        default:
            throw GoogleAPIError.invalidConfiguration(
                reason: "body.externallyHostedApk.packageName must be the packageName argument, \(packageName).")
        }
        return GooglePlayExternallyHostedApk(json: apk)
    }

    /// The `targetingUpdate` of an `AddTargetingRequest` body.
    static func targetingUpdate(_ arguments: ToolArguments) throws -> [String: GooglePlayJSON] {
        let body = try GooglePlayJSON.object(parsing: try arguments.require("body"), name: "body")
        let unknown = Set(body.keys).subtracting(["targetingUpdate"])
        guard unknown.isEmpty, let update = body["targetingUpdate"]?.objectValue, !update.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(
                reason: #"body must be {"targetingUpdate":{…}}, Google's AddTargetingRequest, with at least one criterion."#)
        }
        return update
    }
}
