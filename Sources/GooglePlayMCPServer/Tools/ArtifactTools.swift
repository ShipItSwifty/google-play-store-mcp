import Foundation
import GoogleAuthKit
import GooglePlayKit
import GooglePlayMCPSDK

/// Read tools for release artifacts and device tooling: a track's releases without an edit,
/// expansion files, APKs generated from a bundle, app recovery actions, device tier configs, and
/// system APK variants.
extension PlayTools {

    /// The most generated APKs one `play_list_generated_apks` call returns by default.
    static let defaultGeneratedApks = 100

    /// The most generated APKs one `play_list_generated_apks` call returns.
    static let maxGeneratedApks = 1_000

    /// The tool-facing generated APK kinds.
    static let generatedApkKinds = GooglePlayGeneratedApk.Kind.allCases.map(\.rawValue)

    /// The tool-facing expansion file types.
    static let expansionFileTypes = GooglePlayExpansionFileType.allCases.map(\.rawValue)

    /// A required whole-number argument that must be at least `minimum`.
    static func requiredInt(_ arguments: ToolArguments, _ key: String, minimum: Int = 1) throws -> Int {
        guard let value = try arguments.optionalInt(key) else {
            throw GoogleAPIError.invalidConfiguration(reason: "Missing required argument '\(key)'.")
        }
        guard value >= minimum else {
            throw GoogleAPIError.invalidConfiguration(reason: "Argument '\(key)' must be at least \(minimum), got \(value).")
        }
        return value
    }

    static func versionCodeArgument(_ description: String, name: String = "versionCode") -> ToolArgument {
        .integer(name, description, required: true, minimum: 1)
    }

    // MARK: - Read tools

    static let artifactReadSpecs: [ToolSpec] = [
        ToolSpec(
            name: "play_list_track_releases",
            description: """
                List a track's releases with their review and publishing state (draft, not sent for \
                review, in review, approved but not published, not approved, published) and version \
                codes, without opening an edit. Google returns at most 20 and leaves out obsolete \
                releases. It does not show rollout fractions; use play_get_track for those.
                """,
            arguments: [
                packageArgument,
                .string("track", "Track name, e.g. production, beta, or wear:production.", required: true),
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let track = try arguments.require("track")
            let releases = try await client().listTrackReleases(packageName: packageName, track: track)
            let output = ToolOutput.TrackReleases(packageName: packageName, track: track, releases: releases)
            return try .rendered(render(trackReleases: output), structured: output)
        },

        ToolSpec(
            name: "play_get_expansion_files",
            description: """
                Read an APK's expansion file (OBB) configuration: for main and patch, either the size of \
                the file uploaded to that APK or the version code of the APK whose file it reuses. Reads \
                both types from one throwaway edit unless expansionFileType names one. Expansion files \
                exist only for APKs; app bundles use asset packs instead.
                """,
            arguments: [
                packageArgument,
                versionCodeArgument("Version code of the APK.", name: "apkVersionCode"),
                .string("expansionFileType", "Only this type. Omit for both.", allowedValues: expansionFileTypes),
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let versionCode = try requiredInt(arguments, "apkVersionCode")
            let types =
                try arguments.choice("expansionFileType", from: expansionFileTypes)
                .flatMap(GooglePlayExpansionFileType.init(rawValue:)).map { [$0] } ?? GooglePlayExpansionFileType.allCases
            let files = try await client().expansionFiles(packageName: packageName, apkVersionCode: versionCode, types: types)
            let output = ToolOutput.ExpansionFiles(packageName: packageName, apkVersionCode: versionCode, files: files)
            return try .rendered(render(expansionFiles: output), structured: output)
        },

        ToolSpec(
            name: "play_list_generated_apks",
            description: """
                List the APKs Google generated from one app bundle version, per signing key: split, \
                standalone, and universal APKs, asset pack slices, and recovery modules, each with the \
                downloadId play_download_apk takes. Narrow with kind (universal gives the single APK \
                that installs anywhere). Returns at most limit entries (default \(defaultGeneratedApks)).
                """,
            arguments: [
                packageArgument,
                versionCodeArgument("Version code of the app bundle."),
                .string("kind", "Only APKs of this kind.", allowedValues: generatedApkKinds),
                .integer(
                    "limit", "Most APKs to return (1-\(maxGeneratedApks), default \(defaultGeneratedApks)).", minimum: 1,
                    maximum: maxGeneratedApks),
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let versionCode = try requiredInt(arguments, "versionCode")
            let kind = try arguments.choice("kind", from: generatedApkKinds).flatMap(GooglePlayGeneratedApk.Kind.init(rawValue:))
            let limit = try arguments.boundedInt("limit", default: defaultGeneratedApks, in: 1...maxGeneratedApks)
            let keys = try await client().listGeneratedApks(packageName: packageName, versionCode: versionCode)
            let matching = keys.flatMap(\.apks).filter { kind == nil || $0.kind == kind }
            let output = ToolOutput.GeneratedApks(
                packageName: packageName, versionCode: versionCode,
                certificateSha256Hashes: keys.compactMap(\.certificateSha256Hash), kind: kind?.rawValue,
                apks: Array(matching.prefix(limit)), totalApks: matching.count, truncated: matching.count > limit)
            return try .rendered(render(generatedApks: output), structured: output)
        },

        ToolSpec(
            name: "play_list_app_recoveries",
            description: """
                List the app recovery actions (remote in-app updates that push affected users off a \
                broken version) targeting one version code: id, status (draft, active, canceled, \
                generation in progress or failed), targeting, times, and recovered device counts.
                """,
            arguments: [packageArgument, versionCodeArgument("Version code the recovery actions target.")],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let versionCode = try requiredInt(arguments, "versionCode")
            let actions = try await client().listAppRecoveries(packageName: packageName, versionCode: versionCode)
            let output = ToolOutput.AppRecoveries(packageName: packageName, versionCode: versionCode, recoveryActions: actions)
            return try .rendered(render(appRecoveries: output), structured: output)
        },

        ToolSpec(
            name: "play_list_device_tier_configs",
            description: """
                List the app's device tier configs (device groups, tiers, and user country sets used to \
                target asset delivery), newest first, or read one by deviceTierConfigId. structuredContent \
                carries each config in full.
                """,
            arguments: [
                packageArgument,
                .string("deviceTierConfigId", "Read only this config."),
                .integer(
                    "pageSize", "Configs per page (1-\(GooglePlayClient.deviceTierConfigsMaxPageSize), default the maximum).",
                    minimum: 1, maximum: GooglePlayClient.deviceTierConfigsMaxPageSize),
                .string("pageToken", "nextPageToken from the previous call."),
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let output: ToolOutput.DeviceTierConfigs
            if let id = try arguments.string("deviceTierConfigId") {
                guard try arguments.string("pageToken") == nil, try arguments.optionalInt("pageSize") == nil else {
                    throw GoogleAPIError.invalidConfiguration(reason: "deviceTierConfigId reads one config; drop pageSize and pageToken.")
                }
                let config = try await client().getDeviceTierConfig(packageName: packageName, deviceTierConfigId: id)
                output = ToolOutput.DeviceTierConfigs(packageName: packageName, deviceTierConfigs: [config], nextPageToken: nil)
            } else {
                let page = try await client().listDeviceTierConfigs(
                    packageName: packageName,
                    pageSize: arguments.boundedInt(
                        "pageSize", default: GooglePlayClient.deviceTierConfigsMaxPageSize,
                        in: 1...GooglePlayClient.deviceTierConfigsMaxPageSize),
                    pageToken: arguments.string("pageToken"))
                output = ToolOutput.DeviceTierConfigs(
                    packageName: packageName, deviceTierConfigs: page.items, nextPageToken: page.nextPageToken)
            }
            return try .rendered(render(deviceTierConfigs: output), structured: output)
        },

        ToolSpec(
            name: "play_list_system_apk_variants",
            description: """
                List the system APK variants (APKs built from a bundle for inclusion in a device's system \
                image) created for one bundle version, or read one by variantId: device spec (ABIs, screen \
                density, locales) and options.
                """,
            arguments: [
                packageArgument,
                versionCodeArgument("Version code of the app bundle."),
                .integer("variantId", "Read only this variant.", minimum: 0),
            ],
            title: "List System APK Variants",
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let versionCode = try requiredInt(arguments, "versionCode")
            let variants: [GooglePlaySystemApkVariant]
            if let variantId = try arguments.optionalInt("variantId") {
                variants = [
                    try await client().getSystemApkVariant(packageName: packageName, versionCode: versionCode, variantId: variantId)
                ]
            } else {
                variants = try await client().listSystemApkVariants(packageName: packageName, versionCode: versionCode)
            }
            let output = ToolOutput.SystemApkVariants(packageName: packageName, versionCode: versionCode, variants: variants)
            return try .rendered(render(systemApkVariants: output), structured: output)
        },
    ]

    // MARK: - Rendering

    /// Google's enum value without its type prefix, lowercased with spaces: `RELEASE_LIFECYCLE_STATE_IN_REVIEW`
    /// reads as `in review`.
    static func readableEnum(_ value: String?, prefix: String) -> String {
        guard let value else { return "unknown" }
        let stripped = value.hasPrefix(prefix) ? String(value.dropFirst(prefix.count)) : value
        return stripped.lowercased().replacingOccurrences(of: "_", with: " ")
    }

    static func render(trackReleases output: ToolOutput.TrackReleases) -> String {
        guard !output.releases.isEmpty else {
            return "Track '\(output.track)' of \(output.packageName) has no current releases."
        }
        var lines = ["Releases on '\(output.track)' of \(output.packageName) (\(output.releases.count)):"]
        for release in output.releases {
            let codes = (release.activeArtifacts ?? []).compactMap(\.versionCode).map(String.init)
            lines.append(
                "- \(release.releaseName ?? "(unnamed)"): "
                    + readableEnum(release.releaseLifecycleState, prefix: "RELEASE_LIFECYCLE_STATE_")
                    + "  versionCodes=[\(codes.joined(separator: ", "))]")
        }
        return lines.joined(separator: "\n")
    }

    static func render(expansionFiles output: ToolOutput.ExpansionFiles) -> String {
        var lines = ["Expansion files of APK \(output.apkVersionCode) (\(output.packageName)):"]
        for state in output.files {
            let detail: String
            if let file = state.file, let size = file.fileSize {
                detail = "uploaded, \(size) bytes"
            } else if let file = state.file, let version = file.referencesVersion {
                detail = "uses the file of APK \(version)"
            } else {
                detail = "none"
            }
            lines.append("- \(state.type.rawValue): \(detail)")
        }
        return lines.joined(separator: "\n")
    }

    static func render(generatedApks output: ToolOutput.GeneratedApks) -> String {
        guard output.totalApks > 0 else {
            let filter = output.kind.map { " of kind \($0)" } ?? ""
            return "No generated APKs\(filter) for version \(output.versionCode) of \(output.packageName)."
        }
        var lines = [
            "Generated APKs for version \(output.versionCode) of \(output.packageName): \(output.totalApks)"
                + (output.truncated ? ", showing \(output.apks.count)" : "")
                + " across \(output.certificateSha256Hashes.count) signing key(s)."
        ]
        for apk in output.apks {
            var parts = ["- \(apk.kind.rawValue)"]
            if let module = apk.moduleName { parts.append("module=\(module)") }
            if let split = apk.splitId { parts.append("split=\(split.isEmpty ? "(base)" : split)") }
            if let variant = apk.variantId { parts.append("variant=\(variant)") }
            if let slice = apk.sliceId { parts.append("slice=\(slice)") }
            if let recovery = apk.recoveryId {
                parts.append("recovery=\(recovery) (\(readableEnum(apk.recoveryStatus, prefix: "RECOVERY_STATUS_")))")
            }
            parts.append("downloadId=\(apk.downloadId ?? "—")")
            lines.append(parts.joined(separator: "  "))
        }
        if output.truncated {
            lines.append("[truncated: \(output.totalApks - output.apks.count) more; raise limit or filter by kind]")
        }
        return lines.joined(separator: "\n")
    }

    static func render(appRecoveries output: ToolOutput.AppRecoveries) -> String {
        guard !output.recoveryActions.isEmpty else {
            return "No app recovery actions target version \(output.versionCode) of \(output.packageName)."
        }
        var lines = ["App recovery actions for version \(output.versionCode) of \(output.packageName):"]
        for action in output.recoveryActions {
            var parts = [
                "- \(action.appRecoveryId ?? "?"): \(readableEnum(action.status, prefix: "RECOVERY_STATUS_"))"
            ]
            if let created = action.createTime { parts.append("created \(created)") }
            if let deployed = action.deployTime { parts.append("deployed \(deployed)") }
            if let cancelled = action.cancelTime { parts.append("canceled \(cancelled)") }
            lines.append(parts.joined(separator: "  "))
            if let targeting = action.targeting {
                lines.append("    targeting: \(summary(of: targeting))")
            }
            for count in action.deviceCounts {
                lines.append(
                    "    bundle \(count.versionCode ?? "?"): \(count.recoveredDeviceCount ?? "?") of "
                        + "\(count.totalDeviceCount ?? "?") devices recovered")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// A one-line reading of a recovery action's targeting.
    static func summary(of targeting: [String: GooglePlayJSON]) -> String {
        var parts: [String] = []
        if targeting["allUsers"]?["isAllUsersRequested"]?.boolValue == true { parts.append("all users") }
        if let codes = targeting["versionList"]?["versionCodes"]?.arrayValue {
            parts.append("versions \(codes.compactMap(\.stringValue).joined(separator: ", "))")
        }
        if let range = targeting["versionRange"]?.objectValue {
            parts.append(
                "versions \(range["versionCodeStart"]?.stringValue ?? "?")-\(range["versionCodeEnd"]?.stringValue ?? "?")")
        }
        if let regions = targeting["regions"]?["regionCode"]?.arrayValue {
            parts.append("regions \(regions.compactMap(\.stringValue).joined(separator: ", "))")
        }
        if let sdks = targeting["androidSdks"]?["sdkLevels"]?.arrayValue {
            parts.append("API levels \(sdks.compactMap(\.stringValue).joined(separator: ", "))")
        }
        return parts.isEmpty ? "see structuredContent" : parts.joined(separator: "; ")
    }

    static func render(deviceTierConfigs output: ToolOutput.DeviceTierConfigs) -> String {
        guard !output.deviceTierConfigs.isEmpty else { return "No device tier configs for \(output.packageName)." }
        var lines = ["Device tier configs for \(output.packageName):"]
        for config in output.deviceTierConfigs {
            let groups = config.deviceGroupNames
            let countrySets = config.userCountrySetNames
            lines.append(
                "- \(config.deviceTierConfigId ?? "?"): \(groups.count) device group(s)"
                    + (groups.isEmpty ? "" : " (\(groups.joined(separator: ", ")))")
                    + ", tiers \(config.tierLevels.map(String.init).joined(separator: ", "))"
                    + (countrySets.isEmpty ? "" : ", country sets \(countrySets.joined(separator: ", "))"))
        }
        if let token = output.nextPageToken { lines.append("More configs: pass pageToken \(token).") }
        return lines.joined(separator: "\n")
    }

    static func render(systemApkVariants output: ToolOutput.SystemApkVariants) -> String {
        guard !output.variants.isEmpty else {
            return "No system APK variants for version \(output.versionCode) of \(output.packageName)."
        }
        var lines = ["System APK variants for version \(output.versionCode) of \(output.packageName):"]
        for variant in output.variants {
            var parts = ["- variant \(variant.variantId.map(String.init) ?? "?")"]
            if !variant.supportedAbis.isEmpty { parts.append("ABIs \(variant.supportedAbis.joined(separator: ", "))") }
            if let density = variant.screenDensity { parts.append("\(density) dpi") }
            if !variant.supportedLocales.isEmpty { parts.append("locales \(variant.supportedLocales.joined(separator: ", "))") }
            if !variant.enabledOptions.isEmpty { parts.append("options \(variant.enabledOptions.joined(separator: ", "))") }
            lines.append(parts.joined(separator: "  "))
        }
        return lines.joined(separator: "\n")
    }
}
