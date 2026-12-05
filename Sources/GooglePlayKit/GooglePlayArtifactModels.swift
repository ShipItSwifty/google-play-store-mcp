import Foundation

// Release artifacts and device tooling: custom tracks, expansion and deobfuscation files,
// externally hosted APKs, internal app sharing, APKs Google generates from a bundle, system APK
// variants, device tier configs, and app recovery actions.
//
// Resources whose shape is large or still growing are held as the JSON object Google sent
// (``GooglePlayJSONResource``), so fields Google adds survive a read and a write.

// MARK: - Tracks

/// The form factor of a track created with ``GooglePlayClient/createTrack(packageName:editId:config:)``
/// (Google's `TrackConfig.formFactor`).
public enum GooglePlayTrackFormFactor: String, Codable, Sendable, CaseIterable {
    /// A phone, tablet, or other default-form-factor track. Its name has no prefix.
    case `default` = "DEFAULT"
    /// A Wear OS track. Its name starts with `wear:`.
    case wear = "WEAR"
    /// An Android Automotive OS track. Its name starts with `automotive:`.
    case automotive = "AUTOMOTIVE"

    /// The prefix Google requires on the name of a track of this form factor, without the `:`.
    public var trackPrefix: String? {
        switch self {
        case .default: nil
        case .wear: "wear"
        case .automotive: "automotive"
        }
    }
}

/// The configuration of a new track (`TrackConfig`). Google creates only closed testing tracks.
public struct GooglePlayTrackConfig: Codable, Sendable, Equatable {
    /// The track's name, such as `qa` or `wear:qa`.
    public var track: String
    /// Always `CLOSED_TESTING`, the only type Google accepts.
    public var type: String
    public var formFactor: GooglePlayTrackFormFactor

    /// The only track type `edits.tracks.create` accepts.
    public static let closedTesting = "CLOSED_TESTING"

    public init(track: String, formFactor: GooglePlayTrackFormFactor = .default, type: String = closedTesting) {
        self.track = track
        self.type = type
        self.formFactor = formFactor
    }
}

/// A release on a track as `applications.tracks.releases.list` summarizes it, read without an
/// edit (`ReleaseSummary`).
public struct GooglePlayReleaseSummary: Codable, Sendable, Equatable {
    /// One artifact in the release (`ArtifactSummary`).
    public struct Artifact: Codable, Sendable, Equatable {
        public let versionCode: Int?

        public init(versionCode: Int? = nil) {
            self.versionCode = versionCode
        }
    }

    public let track: String?
    public let releaseName: String?
    /// Google's lifecycle state, such as `RELEASE_LIFECYCLE_STATE_IN_REVIEW`.
    public let releaseLifecycleState: String?
    public let activeArtifacts: [Artifact]?

    public init(
        track: String? = nil, releaseName: String? = nil, releaseLifecycleState: String? = nil,
        activeArtifacts: [Artifact]? = nil
    ) {
        self.track = track
        self.releaseName = releaseName
        self.releaseLifecycleState = releaseLifecycleState
        self.activeArtifacts = activeArtifacts
    }
}

struct GooglePlayReleaseSummariesResponse: Decodable {
    let releases: [GooglePlayReleaseSummary]?
}

// MARK: - Expansion and deobfuscation files

/// Which of an APK's two expansion files (`expansionFileType`).
public enum GooglePlayExpansionFileType: String, Codable, Sendable, CaseIterable {
    case main
    case patch
}

/// An APK's expansion file configuration (`ExpansionFile`). Exactly one field is set: the size
/// of a file uploaded to this APK, or the version code of the APK whose file it references.
public struct GooglePlayExpansionFile: Codable, Sendable, Equatable {
    /// The version code of the APK whose expansion file this APK uses.
    public var referencesVersion: Int?
    /// The size of the file uploaded to this APK, in bytes, as Google's decimal string.
    public var fileSize: String?

    public init(referencesVersion: Int? = nil, fileSize: String? = nil) {
        self.referencesVersion = referencesVersion
        self.fileSize = fileSize
    }
}

struct GooglePlayExpansionFileUploadResponse: Decodable {
    let expansionFile: GooglePlayExpansionFile?
}

/// The kind of deobfuscation file (`deobfuscationFileType`).
public enum GooglePlayDeobfuscationFileType: String, Codable, Sendable, CaseIterable {
    /// A ProGuard or R8 mapping file (`mapping.txt`).
    case proguard
    /// Native debug symbols (`native-debug-symbols.zip`).
    case nativeCode

    /// The file extension the client accepts for this type.
    public var fileExtension: String {
        switch self {
        case .proguard: "txt"
        case .nativeCode: "zip"
        }
    }
}

/// A deobfuscation file Play attached to a version code (`DeobfuscationFile`).
public struct GooglePlayDeobfuscationFile: Codable, Sendable, Equatable {
    /// Google's name for the type: `proguard` or `nativeCode`.
    public let symbolType: String?

    public init(symbolType: String? = nil) {
        self.symbolType = symbolType
    }
}

struct GooglePlayDeobfuscationFileUploadResponse: Decodable {
    let deobfuscationFile: GooglePlayDeobfuscationFile?
}

/// The result of an expansion file read: one entry per type asked for. `file` is `nil` when Play
/// answered `404`, which means the APK has no file of that type.
public struct GooglePlayExpansionFileState: Codable, Sendable, Equatable {
    public let type: GooglePlayExpansionFileType
    public let file: GooglePlayExpansionFile?

    public init(type: GooglePlayExpansionFileType, file: GooglePlayExpansionFile?) {
        self.type = type
        self.file = file
    }
}

// MARK: - Externally hosted APKs

/// An APK hosted outside Google Play (`ExternallyHostedApk`), for Managed Play apps restricted to
/// an organization.
public struct GooglePlayExternallyHostedApk: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    public var packageName: String? { string("packageName") }
    public var versionName: String? { string("versionName") }
    public var externallyHostedUrl: String? { string("externallyHostedUrl") }
    public var versionCode: Int? { json["versionCode"]?.numberValue.flatMap { Int(exactly: $0) } }
}

struct GooglePlayExternallyHostedApkRequest: Encodable {
    let externallyHostedApk: GooglePlayExternallyHostedApk
}

struct GooglePlayExternallyHostedApkResponse: Decodable {
    let externallyHostedApk: GooglePlayExternallyHostedApk?
}

// MARK: - Internal app sharing

/// What `internalappsharingartifacts.uploadapk` and `uploadbundle` return
/// (`InternalAppSharingArtifact`).
public struct GooglePlayInternalAppSharingArtifact: Codable, Sendable, Equatable {
    /// The link testers open to install the artifact from the Play Store app.
    public let downloadUrl: String?
    /// The SHA-256 fingerprint of the certificate that signed the generated artifact.
    public let certificateFingerprint: String?
    /// The SHA-256 of the artifact, lowercase hex.
    public let sha256: String?

    public init(downloadUrl: String? = nil, certificateFingerprint: String? = nil, sha256: String? = nil) {
        self.downloadUrl = downloadUrl
        self.certificateFingerprint = certificateFingerprint
        self.sha256 = sha256
    }
}

/// Which kind of artifact to share through internal app sharing.
public enum GooglePlayInternalSharingArtifactKind: String, Codable, Sendable, CaseIterable {
    case apk
    case bundle

    /// The file extension the client accepts for this kind.
    public var fileExtension: String {
        switch self {
        case .apk: "apk"
        case .bundle: "aab"
        }
    }
}

// MARK: - Generated APKs

/// The APKs Google generated from one bundle and signed with one key
/// (`GeneratedApksPerSigningKey`), held as Google sent them.
public struct GooglePlayGeneratedApksPerSigningKey: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    /// The SHA-256 of the signing certificate.
    public var certificateSha256Hash: String? { string("certificateSha256Hash") }

    /// Every downloadable APK under this key, one entry each, without the (large) targeting
    /// information.
    public var apks: [GooglePlayGeneratedApk] {
        let certificate = certificateSha256Hash
        func entries(_ key: String, kind: GooglePlayGeneratedApk.Kind) -> [GooglePlayGeneratedApk] {
            objects(key).map { GooglePlayGeneratedApk(kind: kind, certificateSha256Hash: certificate, object: $0) }
        }
        var result = entries("generatedSplitApks", kind: .split)
        result += entries("generatedStandaloneApks", kind: .standalone)
        if let universal = json["generatedUniversalApk"]?.objectValue {
            result.append(GooglePlayGeneratedApk(kind: .universal, certificateSha256Hash: certificate, object: universal))
        }
        result += entries("generatedAssetPackSlices", kind: .assetPackSlice)
        result += entries("generatedRecoveryModules", kind: .recovery)
        result += entries("unprotectedGeneratedSplitApks", kind: .unprotectedSplit)
        result += entries("unprotectedGeneratedStandaloneApks", kind: .unprotectedStandalone)
        return result
    }
}

/// One APK Google generated from a bundle, flattened from the per-key lists.
public struct GooglePlayGeneratedApk: Codable, Sendable, Equatable {
    /// Which of Google's lists the APK came from.
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case split
        case standalone
        case universal
        case assetPackSlice
        case recovery
        /// A split APK without automatic protection, listed only when the app uses it.
        case unprotectedSplit
        /// A standalone APK without automatic protection, listed only when the app uses it.
        case unprotectedStandalone
    }

    public let kind: Kind
    public let certificateSha256Hash: String?
    /// What `generatedapks.download` takes to fetch this APK.
    public let downloadId: String?
    public let moduleName: String?
    /// Empty for the main split of the base module.
    public let splitId: String?
    public let variantId: Int?
    public let sliceId: String?
    /// The asset module version, for an asset pack slice.
    public let version: String?
    public let recoveryId: String?
    public let recoveryStatus: String?

    init(kind: Kind, certificateSha256Hash: String?, object: [String: GooglePlayJSON]) {
        self.kind = kind
        self.certificateSha256Hash = certificateSha256Hash
        self.downloadId = object["downloadId"]?.stringValue
        self.moduleName = object["moduleName"]?.stringValue
        self.splitId = object["splitId"]?.stringValue
        self.variantId = object["variantId"]?.numberValue.flatMap { Int(exactly: $0) }
        self.sliceId = object["sliceId"]?.stringValue
        self.version = object["version"]?.stringValue
        self.recoveryId = object["recoveryId"]?.stringValue
        self.recoveryStatus = object["recoveryStatus"]?.stringValue
    }
}

struct GooglePlayGeneratedApksResponse: Decodable {
    let generatedApks: [GooglePlayGeneratedApksPerSigningKey]?
}

// MARK: - System APKs

/// An APK built from a bundle for inclusion in a system image (`Variant`), held as Google sent it.
public struct GooglePlaySystemApkVariant: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    /// The id `systemapks.variants.get` and `download` take. Output only.
    public var variantId: Int? { json["variantId"]?.numberValue.flatMap { Int(exactly: $0) } }

    /// The ABIs of the device spec, in order of preference.
    public var supportedAbis: [String] {
        (json["deviceSpec"]?["supportedAbis"]?.arrayValue ?? []).compactMap(\.stringValue)
    }

    /// The screen density of the device spec, in dpi.
    public var screenDensity: Int? {
        json["deviceSpec"]?["screenDensity"]?.numberValue.flatMap { Int(exactly: $0) }
    }

    /// The locales of the device spec.
    public var supportedLocales: [String] {
        (json["deviceSpec"]?["supportedLocales"]?.arrayValue ?? []).compactMap(\.stringValue)
    }

    /// The options that are set to `true`, such as `uncompressedDexFiles`.
    public var enabledOptions: [String] {
        (json["options"]?.objectValue ?? [:]).filter { $0.value.boolValue == true }.keys.sorted()
    }
}

struct GooglePlaySystemApkVariantsResponse: Decodable {
    let variants: [GooglePlaySystemApkVariant]?
}

// MARK: - Device tier configs

/// Device targeting for an app's content (`DeviceTierConfig`), held as Google sent it.
public struct GooglePlayDeviceTierConfig: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    /// The id Google assigned. Output only.
    public var deviceTierConfigId: String? {
        if let text = string("deviceTierConfigId") { return text }
        return json["deviceTierConfigId"]?.numberValue.flatMap { Int(exactly: $0) }.map(String.init)
    }

    /// The names of the device groups the config defines.
    public var deviceGroupNames: [String] {
        objects("deviceGroups").compactMap { $0["name"]?.stringValue }
    }

    /// The levels of the tiers in the tier set, highest first.
    public var tierLevels: [Int] {
        ((json["deviceTierSet"]?["deviceTiers"]?.arrayValue) ?? [])
            .compactMap { $0["level"]?.numberValue.flatMap { Int(exactly: $0) } }
            .sorted(by: >)
    }

    /// The names of the user country sets the config defines.
    public var userCountrySetNames: [String] {
        objects("userCountrySets").compactMap { $0["name"]?.stringValue }
    }
}

struct GooglePlayDeviceTierConfigsResponse: Decodable {
    let deviceTierConfigs: [GooglePlayDeviceTierConfig]?
    let nextPageToken: String?
}

// MARK: - App recovery

/// An app recovery action (`AppRecoveryAction`), held as Google sent it.
public struct GooglePlayAppRecoveryAction: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    public var appRecoveryId: String? {
        if let text = string("appRecoveryId") { return text }
        return json["appRecoveryId"]?.numberValue.flatMap { Int(exactly: $0) }.map(String.init)
    }

    /// Google's status, such as `RECOVERY_STATUS_DRAFT` or `RECOVERY_STATUS_ACTIVE`.
    public var status: String? { string("status") }
    public var createTime: String? { string("createTime") }
    public var deployTime: String? { string("deployTime") }
    public var cancelTime: String? { string("cancelTime") }
    public var lastUpdateTime: String? { string("lastUpdateTime") }

    /// The targeting criteria, as Google sent them.
    public var targeting: [String: GooglePlayJSON]? { json["targeting"]?.objectValue }

    /// Recovered and affected device counts per bundle version code, for a remote in-app update.
    public var deviceCounts: [GooglePlayRecoveryDeviceCount] {
        let perBundle = json["remoteInAppUpdateData"]?["remoteAppUpdateDataPerBundle"]?.arrayValue ?? []
        return perBundle.compactMap { entry in
            guard let object = entry.objectValue else { return nil }
            return GooglePlayRecoveryDeviceCount(
                versionCode: object["versionCode"]?.stringValue,
                recoveredDeviceCount: object["recoveredDeviceCount"]?.stringValue,
                totalDeviceCount: object["totalDeviceCount"]?.stringValue)
        }
    }
}

/// How many devices a remote in-app update reached for one bundle (`RemoteInAppUpdateDataPerBundle`).
/// Google sends the counts as decimal strings.
public struct GooglePlayRecoveryDeviceCount: Codable, Sendable, Equatable {
    public let versionCode: String?
    public let recoveredDeviceCount: String?
    public let totalDeviceCount: String?

    public init(versionCode: String? = nil, recoveredDeviceCount: String? = nil, totalDeviceCount: String? = nil) {
        self.versionCode = versionCode
        self.recoveredDeviceCount = recoveredDeviceCount
        self.totalDeviceCount = totalDeviceCount
    }
}

struct GooglePlayAppRecoveriesResponse: Decodable {
    let recoveryActions: [GooglePlayAppRecoveryAction]?
}

// MARK: - Downloads

/// A file a download wrote to disk. The content never passes through the caller.
public struct GooglePlayDownloadedFile: Codable, Sendable, Equatable {
    /// The absolute path the file was written to.
    public let path: String
    public let byteCount: Int
    /// The SHA-256 of the bytes written, lowercase hex.
    public let sha256: String

    public init(path: String, byteCount: Int, sha256: String) {
        self.path = path
        self.byteCount = byteCount
        self.sha256 = sha256
    }
}
