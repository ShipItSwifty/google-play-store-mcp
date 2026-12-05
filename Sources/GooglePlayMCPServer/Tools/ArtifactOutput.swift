import GooglePlayKit

/// The `structuredContent` payloads of the release artifact and device tooling tools.
extension ToolOutput {

    struct TrackReleases: Codable {
        let packageName: String
        let track: String
        let releases: [GooglePlayReleaseSummary]
    }

    struct ExpansionFiles: Codable {
        let packageName: String
        let apkVersionCode: Int
        /// One entry per type read; `file` is absent when the APK has none of that type.
        let files: [GooglePlayExpansionFileState]
    }

    struct GeneratedApks: Codable {
        let packageName: String
        let versionCode: Int
        /// The SHA-256 of each signing certificate Google generated APKs with.
        let certificateSha256Hashes: [String]
        /// The kind the list was narrowed to, if any.
        let kind: String?
        /// The APKs, up to the call's limit, without Google's targeting details.
        let apks: [GooglePlayGeneratedApk]
        /// How many APKs matched before the limit.
        let totalApks: Int
        let truncated: Bool
    }

    struct AppRecoveries: Codable {
        let packageName: String
        let versionCode: Int
        let recoveryActions: [GooglePlayAppRecoveryAction]
    }

    struct DeviceTierConfigs: Codable {
        let packageName: String
        let deviceTierConfigs: [GooglePlayDeviceTierConfig]
        let nextPageToken: String?
    }

    struct SystemApkVariants: Codable {
        let packageName: String
        let versionCode: Int
        let variants: [GooglePlaySystemApkVariant]
    }

    struct TrackCreation: Codable {
        let packageName: String
        /// The committed edit.
        let editId: String
        let formFactor: String
        let track: GooglePlayTrack
    }

    struct DeobfuscationUpload: Codable {
        let packageName: String
        let editId: String
        let versionCode: Int
        let deobfuscationFileType: String
        let fileName: String
        let byteCount: Int
        /// What Play reported attaching, when it said.
        let deobfuscationFile: GooglePlayDeobfuscationFile?
    }

    struct ExpansionFileChange: Codable {
        let packageName: String
        let editId: String
        /// `upload` or `reference`.
        let action: String
        let apkVersionCode: Int
        let expansionFileType: String
        let expansionFile: GooglePlayExpansionFile?
        var fileName: String? = nil
        var byteCount: Int? = nil
    }

    struct ExternallyHostedApkAdded: Codable {
        let packageName: String
        let editId: String
        let versionCode: Int
        /// The track the version code was released to, if any.
        let track: String?
        let status: String?
        let userFraction: Double?
        let externallyHostedApk: GooglePlayExternallyHostedApk?
    }

    struct InternalSharingUpload: Codable {
        let packageName: String
        /// `apk` or `bundle`.
        let kind: String
        let fileName: String
        let byteCount: Int
        let artifact: GooglePlayInternalAppSharingArtifact
    }

    struct AppRecoveryChange: Codable {
        let packageName: String
        /// `create`, `deploy`, `cancel`, or `addTargeting`.
        let action: String
        let appRecoveryId: String?
        /// The action Google created, for `create`.
        let recoveryAction: GooglePlayAppRecoveryAction?
    }

    struct DeviceTierConfigCreation: Codable {
        let packageName: String
        let deviceTierConfig: GooglePlayDeviceTierConfig
    }

    struct SystemApkVariantCreation: Codable {
        let packageName: String
        let versionCode: Int
        let variant: GooglePlaySystemApkVariant
    }

    struct ApkDownload: Codable {
        let packageName: String
        /// `generated` or `systemApk`.
        let source: String
        let versionCode: Int
        let downloadId: String?
        let variantId: Int?
        let file: GooglePlayDownloadedFile
    }
}
