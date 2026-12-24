import Foundation
import GoogleAuthKit
import Logging

private let artifactLogger = Logger(label: "GooglePlayKit.Artifacts")

/// Release artifacts and device tooling.
///
/// Edit-scoped methods (they take an `editId`) map one-to-one onto Play's `edits.tracks.create`
/// and `patch`, `edits.expansionfiles`, `edits.deobfuscationfiles.upload`, and
/// `edits.apks.addexternallyhosted`, for callers managing their own edit. The other methods open
/// their own edit when they need one: reads inside ``withReadOnlyEdit(packageName:_:)``, writes
/// inside ``withCommittedEdit(packageName:options:_:)``, which deletes the edit if the change fails
/// and keeps it only when the commit's outcome is unknown.
///
/// Internal app sharing, generated APKs, system APK variants, device tier configs, app recovery
/// actions, and the edit-free release list are not edit-scoped: a write there applies as soon as
/// Google accepts it.
///
/// Uploads stream the file to the media-upload host and are never retried, like every upload.
/// Downloads write to a local file (see `GooglePlayMediaDownload.swift`).
extension GooglePlayClient {

    // MARK: - Limits from Google's discovery document

    /// The largest deobfuscation file `edits.deobfuscationfiles.upload` accepts, in bytes.
    public static let deobfuscationFileByteLimit = 2_097_152_000

    /// The largest expansion file `edits.expansionfiles.upload` accepts, in bytes (2 GiB).
    public static let expansionFileByteLimit = 2_147_483_648

    /// The largest APK `internalappsharingartifacts.uploadapk` accepts, in bytes (1 GiB).
    public static let internalSharingApkByteLimit = 1_073_741_824

    /// The largest bundle `internalappsharingartifacts.uploadbundle` accepts, in bytes (10 GiB).
    public static let internalSharingBundleByteLimit = 10_737_418_240

    /// The largest page `applications.deviceTierConfigs.list` returns.
    public static let deviceTierConfigsMaxPageSize = 100

    /// The first bytes of a ZIP archive, which APKs, bundles, and native symbol archives all are.
    static let zipSignature: [UInt8] = [0x50, 0x4B, 0x03, 0x04]

    // MARK: - Paths

    private func artifactAppPath(_ packageName: String, _ rest: String) -> String {
        "/applications/\(packageName)\(rest)"
    }

    /// Fails unless `versionCode` is a positive version code.
    static func validateVersionCode(_ versionCode: Int, name: String = "versionCode") throws {
        guard versionCode > 0 else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: \(name) must be a positive whole number, got \(versionCode).")
        }
    }

    func apkFilePath(_ packageName: String, _ editId: String, _ apkVersionCode: Int, _ rest: String) throws -> String {
        try Self.validateVersionCode(apkVersionCode, name: "apkVersionCode")
        return try editPath(packageName, editId, "/apks/\(apkVersionCode)\(rest)")
    }

    func expansionFilePath(
        _ packageName: String, _ editId: String, _ apkVersionCode: Int, _ type: GooglePlayExpansionFileType
    ) throws -> String {
        try apkFilePath(packageName, editId, apkVersionCode, "/expansionFiles/\(type.rawValue)")
    }

    private func logged<T>(_ description: String, _ body: () async throws -> T) async throws -> T {
        artifactLogger.info("\(description)")
        do {
            let result = try await body()
            artifactLogger.info("Done: \(description)")
            return result
        } catch {
            artifactLogger.error("Failed: \(description): \(error.localizedDescription)")
            throw error
        }
    }

    private func decoded<T: Decodable>(_ type: T.Type, from data: Data, path: String) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw GoogleAPIError.decodingFailed(path: Self.loggablePath(path), type: "\(type)", underlying: error)
        }
    }

    // MARK: - Tracks (edit-scoped)

    /// Creates a track (`edits.tracks.create`). Google creates only closed testing tracks.
    public func createTrack(packageName: String, editId: String, config: GooglePlayTrackConfig) async throws -> GooglePlayTrack {
        try await post(try editPath(packageName, editId, "/tracks"), body: config)
    }

    /// Changes a track's releases (`edits.tracks.patch`). Never retried.
    ///
    /// `Track` has only its name and `releases`, and the releases array is replaced whole either
    /// way, so this sends the same change as ``setTrack(packageName:editId:track:)``, which is
    /// retryable.
    public func patchTrack(packageName: String, editId: String, track: GooglePlayTrack) async throws -> GooglePlayTrack {
        try await patch(try trackPath(packageName, editId, track.track), body: track)
    }

    /// Checks a new track's name against its form factor, returning the form factor to use.
    ///
    /// A Wear OS or Automotive track's name carries the form factor's prefix (`wear:qa`); a
    /// default track's name has none. With `formFactor` `nil`, the prefix decides.
    public static func validatedTrackConfig(track: String, formFactor: GooglePlayTrackFormFactor?) throws -> GooglePlayTrackConfig {
        let name = track.trimmingCharacters(in: .whitespaces)
        _ = try pathSegment(name, name: "track")
        let parts = name.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let prefix = parts.count == 2 ? parts[0] : nil
        guard parts.last.map({ !$0.isEmpty }) == true else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: track '\(track)' has no name after its prefix.")
        }
        let implied: GooglePlayTrackFormFactor
        switch prefix {
        case nil: implied = .default
        case let prefix? where prefix == GooglePlayTrackFormFactor.wear.trackPrefix: implied = .wear
        case let prefix? where prefix == GooglePlayTrackFormFactor.automotive.trackPrefix: implied = .automotive
        case let prefix?:
            throw GoogleAPIError.invalidConfiguration(
                reason: """
                    Google Play: track prefix '\(prefix):' is not one edits.tracks.create accepts. It creates default \
                    tracks (no prefix), Wear OS tracks (wear:), and Automotive tracks (automotive:).
                    """
            )
        }
        if let formFactor, formFactor != implied {
            let expected = formFactor.trackPrefix.map { "start with '\($0):'" } ?? "have no prefix"
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: a \(formFactor.rawValue) track's name must \(expected); got '\(track)'.")
        }
        return GooglePlayTrackConfig(track: name, formFactor: implied)
    }

    /// Creates a closed testing track in one edit, and commits.
    ///
    /// The name and form factor are checked with ``validatedTrackConfig(track:formFactor:)``
    /// before the edit is opened.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - track: The new track's name, such as `qa`, or `wear:qa` for a Wear OS track.
    ///   - formFactor: The track's form factor, which must agree with the name's prefix. `nil`
    ///     takes the form factor from the prefix.
    ///   - commitOptions: How the commit treats changes already in review.
    public func createClosedTestingTrack(
        packageName: String,
        track: String,
        formFactor: GooglePlayTrackFormFactor? = nil,
        commitOptions: GooglePlayCommitOptions = .default
    ) async throws -> GooglePlayCommittedEdit<GooglePlayTrack> {
        let config = try Self.validatedTrackConfig(track: track, formFactor: formFactor)
        return try await logged("Creating a \(config.formFactor.rawValue) closed testing track for \(packageName)") {
            try await withCommittedEdit(packageName: packageName, options: commitOptions) { editId in
                let created = try await createTrack(packageName: packageName, editId: editId, config: config)
                return GooglePlayCommittedEdit(editId: editId, value: created)
            }
        }
    }

    /// The releases on a track that are not obsolete (`applications.tracks.releases.list`), read
    /// without an edit. Google returns at most 20, with their review and publishing state.
    public func listTrackReleases(packageName: String, track: String) async throws -> [GooglePlayReleaseSummary] {
        let segment = try Self.pathSegment(track, name: "track")
        let response: GooglePlayReleaseSummariesResponse = try await logged("Listing releases of a track for \(packageName)") {
            try await get(artifactAppPath(packageName, "/tracks/\(segment)/releases"))
        }
        return response.releases ?? []
    }

    // MARK: - Expansion files (edit-scoped)

    /// An APK's expansion file configuration (`edits.expansionfiles.get`).
    public func getExpansionFile(
        packageName: String, editId: String, apkVersionCode: Int, type: GooglePlayExpansionFileType
    ) async throws -> GooglePlayExpansionFile {
        try await get(try expansionFilePath(packageName, editId, apkVersionCode, type))
    }

    /// Points an APK's expansion file at another APK's (`edits.expansionfiles.update`). Retried,
    /// since a `PUT` is safe to repeat.
    public func updateExpansionFile(
        packageName: String, editId: String, apkVersionCode: Int, type: GooglePlayExpansionFileType,
        file: GooglePlayExpansionFile
    ) async throws -> GooglePlayExpansionFile {
        try await put(try expansionFilePath(packageName, editId, apkVersionCode, type), body: file)
    }

    /// The same change as ``updateExpansionFile(packageName:editId:apkVersionCode:type:file:)``
    /// as a `PATCH` (`edits.expansionfiles.patch`). Never retried.
    public func patchExpansionFile(
        packageName: String, editId: String, apkVersionCode: Int, type: GooglePlayExpansionFileType,
        file: GooglePlayExpansionFile
    ) async throws -> GooglePlayExpansionFile {
        try await patch(try expansionFilePath(packageName, editId, apkVersionCode, type), body: file)
    }

    /// Uploads an expansion file and attaches it to an APK (`edits.expansionfiles.upload`).
    /// Streams the file; never retried.
    @discardableResult
    public func uploadExpansionFile(
        packageName: String, editId: String, apkVersionCode: Int, type: GooglePlayExpansionFileType, fileURL: URL
    ) async throws -> GooglePlayExpansionFile? {
        let path = try expansionFilePath(packageName, editId, apkVersionCode, type)
        let data = try await uploadFile(path: path, fileURL: fileURL, contentType: "application/octet-stream")
        return try decoded(GooglePlayExpansionFileUploadResponse.self, from: data, path: path).expansionFile
    }

    /// The expansion file configuration of one APK, for each type in `types`, from one throwaway
    /// edit. A type Play answers `404` for is returned with a `nil` file.
    public func expansionFiles(
        packageName: String, apkVersionCode: Int, types: [GooglePlayExpansionFileType] = GooglePlayExpansionFileType.allCases
    ) async throws -> [GooglePlayExpansionFileState] {
        try Self.validateVersionCode(apkVersionCode, name: "apkVersionCode")
        return try await logged("Reading expansion files of an APK for \(packageName)") {
            try await withReadOnlyEdit(packageName: packageName) { editId in
                try await withThrowingTaskGroup(of: GooglePlayExpansionFileState.self) { group in
                    for type in types {
                        group.addTask {
                            do {
                                let file = try await getExpansionFile(
                                    packageName: packageName, editId: editId, apkVersionCode: apkVersionCode, type: type)
                                return GooglePlayExpansionFileState(type: type, file: file)
                            } catch GoogleAPIError.apiError(let status, _) where status == 404 {
                                return GooglePlayExpansionFileState(type: type, file: nil)
                            }
                        }
                    }
                    var states: [GooglePlayExpansionFileState] = []
                    for try await state in group { states.append(state) }
                    return types.compactMap { type in states.first { $0.type == type } }
                }
            }
        }
    }

    /// Uploads an expansion file for an APK in one edit, and commits. The file is checked with
    /// ``checkedExpansionFile(at:)`` before the edit is opened.
    public func uploadExpansionFile(
        packageName: String,
        apkVersionCode: Int,
        type: GooglePlayExpansionFileType,
        fileURL: URL,
        commitOptions: GooglePlayCommitOptions = .default
    ) async throws -> GooglePlayCommittedEdit<GooglePlayExpansionFile?> {
        try Self.validateVersionCode(apkVersionCode, name: "apkVersionCode")
        let size = try Self.checkedExpansionFile(at: fileURL)
        return try await logged("Uploading a \(type.rawValue) expansion file (\(size) bytes) for \(packageName)") {
            try await withCommittedEdit(packageName: packageName, options: commitOptions) { editId in
                let file = try await uploadExpansionFile(
                    packageName: packageName, editId: editId, apkVersionCode: apkVersionCode, type: type, fileURL: fileURL)
                return GooglePlayCommittedEdit(editId: editId, value: file)
            }
        }
    }

    /// Points an APK's expansion file at the one uploaded for `referencesVersion`, in one edit,
    /// and commits.
    public func referenceExpansionFile(
        packageName: String,
        apkVersionCode: Int,
        type: GooglePlayExpansionFileType,
        referencesVersion: Int,
        commitOptions: GooglePlayCommitOptions = .default
    ) async throws -> GooglePlayCommittedEdit<GooglePlayExpansionFile> {
        try Self.validateVersionCode(apkVersionCode, name: "apkVersionCode")
        try Self.validateVersionCode(referencesVersion, name: "referencesVersion")
        guard referencesVersion != apkVersionCode else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: an APK's expansion file cannot reference the APK itself (\(apkVersionCode)).")
        }
        return try await logged("Pointing a \(type.rawValue) expansion file at another APK for \(packageName)") {
            try await withCommittedEdit(packageName: packageName, options: commitOptions) { editId in
                let file = try await updateExpansionFile(
                    packageName: packageName, editId: editId, apkVersionCode: apkVersionCode, type: type,
                    file: GooglePlayExpansionFile(referencesVersion: referencesVersion))
                return GooglePlayCommittedEdit(editId: editId, value: file)
            }
        }
    }

    /// The size of an expansion file: a readable, non-empty `.obb` file of at most
    /// ``expansionFileByteLimit`` bytes.
    public static func checkedExpansionFile(at url: URL) throws -> Int {
        try checkedUploadFile(at: url, what: "expansion file", extensions: ["obb"], limit: expansionFileByteLimit)
    }

    // MARK: - Deobfuscation files (edit-scoped)

    /// Uploads a deobfuscation file and attaches it to a version code
    /// (`edits.deobfuscationfiles.upload`). Streams the file; never retried.
    @discardableResult
    public func uploadDeobfuscationFile(
        packageName: String, editId: String, apkVersionCode: Int, type: GooglePlayDeobfuscationFileType, fileURL: URL
    ) async throws -> GooglePlayDeobfuscationFile? {
        let path = try apkFilePath(packageName, editId, apkVersionCode, "/deobfuscationFiles/\(type.rawValue)")
        let data = try await uploadFile(path: path, fileURL: fileURL, contentType: "application/octet-stream")
        return try decoded(GooglePlayDeobfuscationFileUploadResponse.self, from: data, path: path).deobfuscationFile
    }

    /// Uploads a ProGuard/R8 mapping file or native debug symbols for a version code (of a bundle
    /// or an APK) in one edit, and commits. The file is checked with
    /// ``checkedDeobfuscationFile(at:type:)`` before the edit is opened.
    public func uploadDeobfuscationFile(
        packageName: String,
        versionCode: Int,
        type: GooglePlayDeobfuscationFileType,
        fileURL: URL,
        commitOptions: GooglePlayCommitOptions = .default
    ) async throws -> GooglePlayCommittedEdit<GooglePlayDeobfuscationFile?> {
        try Self.validateVersionCode(versionCode)
        let size = try Self.checkedDeobfuscationFile(at: fileURL, type: type)
        return try await logged("Uploading a \(type.rawValue) deobfuscation file (\(size) bytes) for \(packageName)") {
            try await withCommittedEdit(packageName: packageName, options: commitOptions) { editId in
                let file = try await uploadDeobfuscationFile(
                    packageName: packageName, editId: editId, apkVersionCode: versionCode, type: type, fileURL: fileURL)
                return GooglePlayCommittedEdit(editId: editId, value: file)
            }
        }
    }

    /// The size of a deobfuscation file: a readable, non-empty file of at most
    /// ``deobfuscationFileByteLimit`` bytes, a `.txt` mapping file for `proguard` or a `.zip`
    /// archive (checked by content too) for `nativeCode`.
    public static func checkedDeobfuscationFile(at url: URL, type: GooglePlayDeobfuscationFileType) throws -> Int {
        try checkedUploadFile(
            at: url, what: "\(type.rawValue) deobfuscation file", extensions: [type.fileExtension],
            limit: deobfuscationFileByteLimit, zip: type == .nativeCode)
    }

    // MARK: - Externally hosted APKs (edit-scoped)

    /// Registers an APK hosted outside Google Play (`edits.apks.addexternallyhosted`). Only for
    /// Managed Play apps restricted to an organization. Never retried.
    public func addExternallyHostedApk(
        packageName: String, editId: String, apk: GooglePlayExternallyHostedApk
    ) async throws -> GooglePlayExternallyHostedApk? {
        let response: GooglePlayExternallyHostedApkResponse = try await post(
            try editPath(packageName, editId, "/apks/externallyHosted"),
            body: GooglePlayExternallyHostedApkRequest(externallyHostedApk: apk))
        return response.externallyHostedApk
    }

    /// Registers an externally hosted APK in one edit, optionally releases it to a track in the
    /// same edit, and commits.
    ///
    /// The release replaces only the releases it supersedes, as a promotion does: a `completed`
    /// release replaces the completed and staged ones, a staged or halted release replaces the other
    /// staged or halted one and keeps the completed release users already have, and a `draft`
    /// replaces the existing draft.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - apk: Its `packageName` must match, `externallyHostedUrl` must be `https`, and
    ///     `versionCode` must be set.
    ///   - track: The track to release the version code to, or `nil` to only register it.
    ///   - releaseName: The release's name in the Play Console. Ignored without a `track`.
    ///   - status: The release's status. Ignored without a `track`.
    ///   - userFraction: The rollout fraction, strictly between 0 and 1. Required when `status` is
    ///     `.inProgress`, optional for `.halted`, rejected otherwise. Ignored without a `track`.
    ///   - commitOptions: How the commit treats changes already in review.
    public func addExternallyHostedApk(
        packageName: String,
        apk: GooglePlayExternallyHostedApk,
        track: String? = nil,
        releaseName: String? = nil,
        status: GooglePlayReleaseStatus = .completed,
        userFraction: Double? = nil,
        commitOptions: GooglePlayCommitOptions = .default
    ) async throws -> GooglePlayCommittedEdit<GooglePlayExternallyHostedApk?> {
        guard apk.packageName == packageName else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: the APK's packageName must be \(packageName), got \(apk.packageName ?? "none").")
        }
        guard let url = apk.externallyHostedUrl.flatMap(URL.init(string:)), url.scheme?.lowercased() == "https", url.host != nil
        else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: externallyHostedUrl must be an https URL.")
        }
        guard let versionCode = apk.versionCode, versionCode > 0 else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: the APK needs a positive versionCode.")
        }
        if let track {
            _ = try Self.pathSegment(track, name: "track")
            try GooglePlayUploadService.validateRollout(status: status, userFraction: userFraction)
        }
        return try await logged("Adding an externally hosted APK for \(packageName)") {
            try await withCommittedEdit(packageName: packageName, options: commitOptions) { editId in
                let added = try await addExternallyHostedApk(packageName: packageName, editId: editId, apk: apk)
                if let track {
                    let release = GooglePlayRelease(
                        name: releaseName, versionCodes: ["\(versionCode)"], status: status,
                        userFraction: (status == .inProgress || status == .halted) ? userFraction : nil)
                    // Setting a track replaces all of its releases, so the ones that stay are sent back.
                    let current: GooglePlayTrack = try await get(try trackPath(packageName, editId, track))
                    let superseded = Self.supersededStatuses(by: status)
                    let kept = (current.releases ?? []).filter { !superseded.contains($0.status) }
                    _ = try await setTrack(
                        packageName: packageName, editId: editId,
                        track: GooglePlayTrack(track: track, releases: kept + [release]))
                }
                return GooglePlayCommittedEdit(editId: editId, value: added)
            }
        }
    }

    // MARK: - Internal app sharing

    /// Uploads an APK or bundle to internal app sharing (`internalappsharingartifacts.uploadapk`
    /// or `uploadbundle`) and returns the link testers install it from. Not edit-scoped; streams
    /// the file and is never retried. The file is checked with
    /// ``checkedInternalSharingArtifact(at:kind:)`` first.
    public func uploadInternalSharingArtifact(
        packageName: String, kind: GooglePlayInternalSharingArtifactKind, fileURL: URL
    ) async throws -> GooglePlayInternalAppSharingArtifact {
        let size = try Self.checkedInternalSharingArtifact(at: fileURL, kind: kind)
        let path = "/applications/internalappsharing/\(packageName)/artifacts/\(kind.rawValue)"
        let contentType = kind == .apk ? "application/vnd.android.package-archive" : "application/octet-stream"
        return try await logged("Uploading an \(kind.rawValue) (\(size) bytes) to internal app sharing for \(packageName)") {
            let data = try await uploadFile(path: path, fileURL: fileURL, contentType: contentType)
            return try decoded(GooglePlayInternalAppSharingArtifact.self, from: data, path: path)
        }
    }

    /// The size of an internal app sharing artifact: a readable `.apk` or `.aab` ZIP archive
    /// within Google's limit for its kind.
    public static func checkedInternalSharingArtifact(at url: URL, kind: GooglePlayInternalSharingArtifactKind) throws -> Int {
        try checkedUploadFile(
            at: url, what: kind.rawValue, extensions: [kind.fileExtension],
            limit: kind == .apk ? internalSharingApkByteLimit : internalSharingBundleByteLimit, zip: true)
    }

    // MARK: - Generated APKs

    /// The APKs Google generated from one bundle version, grouped by signing key
    /// (`generatedapks.list`).
    public func listGeneratedApks(packageName: String, versionCode: Int) async throws -> [GooglePlayGeneratedApksPerSigningKey] {
        try Self.validateVersionCode(versionCode)
        let response: GooglePlayGeneratedApksResponse = try await logged("Listing generated APKs for \(packageName)") {
            try await get(artifactAppPath(packageName, "/generatedApks/\(versionCode)"))
        }
        return response.generatedApks ?? []
    }

    /// Downloads one generated APK (`generatedapks.download`) to `path`, which must end in
    /// `.apk`; see ``checkedDownloadDestination(_:overwrite:requiredExtension:)``.
    public func downloadGeneratedApk(
        packageName: String, versionCode: Int, downloadId: String, to path: String, overwrite: Bool = false
    ) async throws -> GooglePlayDownloadedFile {
        try Self.validateVersionCode(versionCode)
        let id = try Self.monetizationSegment(downloadId, name: "downloadId")
        let destination = try Self.checkedDownloadDestination(path, overwrite: overwrite, requiredExtension: "apk")
        return try await downloadMedia(
            artifactAppPath(packageName, "/generatedApks/\(versionCode)/downloads/\(id):download"), to: destination,
            overwrite: overwrite)
    }

    // MARK: - System APKs

    private func systemApkVariantsPath(_ packageName: String, _ versionCode: Int) throws -> String {
        try Self.validateVersionCode(versionCode)
        return artifactAppPath(packageName, "/systemApks/\(versionCode)/variants")
    }

    /// The system APK variants created from one bundle version (`systemapks.variants.list`).
    public func listSystemApkVariants(packageName: String, versionCode: Int) async throws -> [GooglePlaySystemApkVariant] {
        let path = try systemApkVariantsPath(packageName, versionCode)
        let response: GooglePlaySystemApkVariantsResponse = try await logged("Listing system APK variants for \(packageName)") {
            try await get(path)
        }
        return response.variants ?? []
    }

    /// One system APK variant (`systemapks.variants.get`).
    public func getSystemApkVariant(packageName: String, versionCode: Int, variantId: Int) async throws -> GooglePlaySystemApkVariant {
        try Self.validateVariantId(variantId)
        let path = try systemApkVariantsPath(packageName, versionCode) + "/\(variantId)"
        return try await logged("Reading a system APK variant for \(packageName)") { try await get(path) }
    }

    /// Builds a system APK from an uploaded bundle (`systemapks.variants.create`). Not
    /// edit-scoped; never retried.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - versionCode: The version code of the uploaded bundle to build from; must be positive.
    ///   - variant: Its `deviceSpec` and optional `options`; `variantId` is output only.
    public func createSystemApkVariant(
        packageName: String, versionCode: Int, variant: GooglePlaySystemApkVariant
    ) async throws -> GooglePlaySystemApkVariant {
        guard variant.json["variantId"] == nil else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: variantId is assigned by Google; leave it out.")
        }
        guard variant.json["deviceSpec"]?.objectValue != nil else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: a system APK variant needs a deviceSpec object.")
        }
        let path = try systemApkVariantsPath(packageName, versionCode)
        return try await logged("Creating a system APK variant for \(packageName)") { try await post(path, body: variant) }
    }

    /// Downloads a system APK variant (`systemapks.variants.download`) to `path`, which must end
    /// in `.apk`; see ``checkedDownloadDestination(_:overwrite:requiredExtension:)``.
    public func downloadSystemApk(
        packageName: String, versionCode: Int, variantId: Int, to path: String, overwrite: Bool = false
    ) async throws -> GooglePlayDownloadedFile {
        try Self.validateVariantId(variantId)
        let variants = try systemApkVariantsPath(packageName, versionCode)
        let destination = try Self.checkedDownloadDestination(path, overwrite: overwrite, requiredExtension: "apk")
        return try await downloadMedia("\(variants)/\(variantId):download", to: destination, overwrite: overwrite)
    }

    static func validateVariantId(_ variantId: Int) throws {
        guard variantId >= 0 else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: variantId must not be negative, got \(variantId).")
        }
    }

    // MARK: - Device tier configs

    /// One page of the app's device tier configs, newest first (`applications.deviceTierConfigs.list`).
    public func listDeviceTierConfigs(
        packageName: String, pageSize: Int? = nil, pageToken: String? = nil
    ) async throws -> GooglePlayCatalogPage<GooglePlayDeviceTierConfig> {
        if let pageSize, !(1...Self.deviceTierConfigsMaxPageSize).contains(pageSize) {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: pageSize must be between 1 and \(Self.deviceTierConfigsMaxPageSize), got \(pageSize)")
        }
        let query = Self.catalogQuery([("pageSize", pageSize.map(String.init)), ("pageToken", pageToken)])
        let response: GooglePlayDeviceTierConfigsResponse = try await logged("Listing device tier configs for \(packageName)") {
            try await get(artifactAppPath(packageName, "/deviceTierConfigs\(query)"))
        }
        let token = response.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
        return GooglePlayCatalogPage(items: response.deviceTierConfigs ?? [], nextPageToken: token)
    }

    /// One device tier config (`applications.deviceTierConfigs.get`).
    public func getDeviceTierConfig(packageName: String, deviceTierConfigId: String) async throws -> GooglePlayDeviceTierConfig {
        let id = try Self.monetizationSegment(deviceTierConfigId, name: "deviceTierConfigId")
        return try await logged("Reading a device tier config for \(packageName)") {
            try await get(artifactAppPath(packageName, "/deviceTierConfigs/\(id)"))
        }
    }

    /// Creates a device tier config (`applications.deviceTierConfigs.create`). Not edit-scoped;
    /// never retried. A config cannot be changed or deleted afterwards through the API.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - config: The `DeviceTierConfig` to create; `deviceTierConfigId` is assigned by Google
    ///     and must be left out.
    ///   - allowUnknownDevices: Accept device ids Play's device catalog does not know. `nil`
    ///     leaves Google's default.
    public func createDeviceTierConfig(
        packageName: String, config: GooglePlayDeviceTierConfig, allowUnknownDevices: Bool? = nil
    ) async throws -> GooglePlayDeviceTierConfig {
        guard config.json["deviceTierConfigId"] == nil else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: deviceTierConfigId is assigned by Google; leave it out.")
        }
        let query = Self.catalogQuery([("allowUnknownDevices", allowUnknownDevices.map { String($0) })])
        return try await logged("Creating a device tier config for \(packageName)") {
            try await post(artifactAppPath(packageName, "/deviceTierConfigs\(query)"), body: config)
        }
    }

    // MARK: - App recovery

    private func appRecoveryPath(_ packageName: String, _ appRecoveryId: String, _ method: String) throws -> String {
        let id = try Self.monetizationSegment(appRecoveryId, name: "appRecoveryId")
        return artifactAppPath(packageName, "/appRecoveries/\(id):\(method)")
    }

    /// The app recovery actions targeting one version code (`apprecovery.list`).
    public func listAppRecoveries(packageName: String, versionCode: Int) async throws -> [GooglePlayAppRecoveryAction] {
        try Self.validateVersionCode(versionCode)
        let response: GooglePlayAppRecoveriesResponse = try await logged("Listing app recovery actions for \(packageName)") {
            try await get(artifactAppPath(packageName, "/appRecoveries?versionCode=\(versionCode)"))
        }
        return response.recoveryActions ?? []
    }

    /// Creates an app recovery action in draft (`apprecovery.create`). It reaches no user until
    /// deployed. Never retried.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - request: A `CreateDraftAppRecoveryRequest`: `targeting` and the action type
    ///     (`remoteInAppUpdate`).
    public func createAppRecovery(
        packageName: String, request: [String: GooglePlayJSON]
    ) async throws -> GooglePlayAppRecoveryAction {
        guard request["targeting"]?.objectValue != nil else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: an app recovery action needs a targeting object.")
        }
        return try await logged("Creating a draft app recovery action for \(packageName)") {
            try await post(artifactAppPath(packageName, "/appRecoveries"), body: request)
        }
    }

    /// Deploys a draft app recovery action (`apprecovery.deploy`): it becomes active for every
    /// targeted user at once. Never retried.
    public func deployAppRecovery(packageName: String, appRecoveryId: String) async throws {
        let path = try appRecoveryPath(packageName, appRecoveryId, "deploy")
        try await logged("Deploying an app recovery action for \(packageName)") {
            try await postExpectingNoContent(path, body: [String: GooglePlayJSON]())
        }
    }

    /// Cancels an app recovery action (`apprecovery.cancel`). Never retried.
    public func cancelAppRecovery(packageName: String, appRecoveryId: String) async throws {
        let path = try appRecoveryPath(packageName, appRecoveryId, "cancel")
        try await logged("Cancelling an app recovery action for \(packageName)") {
            try await postExpectingNoContent(path, body: [String: GooglePlayJSON]())
        }
    }

    /// Widens an app recovery action's targeting (`apprecovery.addTargeting`). Only criteria the
    /// action was created with can be extended. Never retried.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - appRecoveryId: The action's ``GooglePlayAppRecoveryAction/appRecoveryId``.
    ///   - targetingUpdate: A `TargetingUpdate`, such as `{"regions":{"regionCode":["CA"]}}`.
    public func addAppRecoveryTargeting(
        packageName: String, appRecoveryId: String, targetingUpdate: [String: GooglePlayJSON]
    ) async throws {
        guard !targetingUpdate.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: the targeting update is empty.")
        }
        let path = try appRecoveryPath(packageName, appRecoveryId, "addTargeting")
        try await logged("Adding targeting to an app recovery action for \(packageName)") {
            try await postExpectingNoContent(path, body: ["targetingUpdate": GooglePlayJSON.object(targetingUpdate)])
        }
    }

    // MARK: - Local files

    /// The size of a file to upload: readable, non-empty, with one of `extensions`, at most
    /// `limit` bytes, and (when `zip`) starting with a ZIP signature.
    static func checkedUploadFile(
        at url: URL, what: String, extensions: [String], limit: Int, zip: Bool = false
    ) throws -> Int {
        guard extensions.contains(url.pathExtension.lowercased()) else {
            let names = extensions.map { ".\($0)" }.joined(separator: " or ")
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: '\(url.lastPathComponent)' is not a \(names) file, as a \(what) must be.")
        }
        let size = try checkedFileSize(at: url, what: what)
        guard size > 0 else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: \(what) '\(url.lastPathComponent)' is empty.")
        }
        guard size <= limit else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: \(what) '\(url.lastPathComponent)' is \(size) bytes; Google accepts at most \(limit).")
        }
        if zip {
            let head = try leadingBytes(of: url, count: zipSignature.count)
            guard head == zipSignature else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "Google Play: '\(url.lastPathComponent)' is not a ZIP archive, as a \(what) must be.")
            }
        }
        return size
    }
}
