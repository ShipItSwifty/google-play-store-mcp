import Foundation
import GoogleAuthKit
import Logging

/// Orchestrates the Google Play edit → upload → track → commit workflow.
///
/// This mirrors the transactional model required by the Play Developer API v3:
/// all changes must be made within an edit session and committed atomically.
///
/// ## Workflow
/// ```
/// 1. POST /edits               → create edit (editId)
/// 2. POST /edits/{id}/bundles  → upload AAB
///    or POST /edits/{id}/apks  → upload APK
/// 3. PUT  /edits/{id}/tracks   → assign version codes to a track
/// 4. POST /edits/{id}:commit   → commit changes
/// ```
///
/// ## Usage
/// ```swift
/// let client = try GooglePlayClient(serviceAccountJSONPath: "./service-account.json")
/// let uploader = GooglePlayUploadService(client: client, packageName: "com.example.app")
/// let versionCode = try await uploader.uploadAndRelease(
///     aabPath: "./build/app-release.aab",
///     track: "internal",
///     releaseNotes: [GooglePlayReleaseNote(language: "en-US", text: "Bug fixes")],
///     status: .completed
/// )
/// ```
public struct GooglePlayUploadService: Sendable {

    private let client: GooglePlayClient
    private let packageName: String
    private let logger = Logger(label: "GooglePlayKit.UploadService")

    /// Creates a `GooglePlayUploadService`.
    ///
    /// - Parameters:
    ///   - client: Authenticated Google Play client.
    ///   - packageName: Android package name (e.g. `com.example.app`).
    public init(client: GooglePlayClient, packageName: String) {
        self.client = client
        self.packageName = packageName
    }

    /// Full upload-and-release workflow: create edit, upload artifact, assign track, commit.
    ///
    /// - Parameters:
    ///   - aabPath: Path to the `.aab` file. Use `apkPath` instead for APK uploads.
    ///   - apkPath: Path to the `.apk` file. Mutually exclusive with `aabPath`.
    ///   - track: Play Store track (e.g. `"internal"`, `"alpha"`, `"beta"`, `"production"`).
    ///   - releaseName: Internal release name shown in the Play Console.
    ///   - releaseNotes: Per-language release notes.
    ///   - status: Release status (`.completed`, `.inProgress`, `.halted`, `.draft`).
    ///   - userFraction: Fraction strictly between 0 and 1, used with `.inProgress` or `.halted`.
    ///   - commitOptions: How the commit treats changes already in review. The default is Play's:
    ///     cancel them and resubmit everything.
    ///   - rejectUnfinishedReleases: Fail before uploading when the track has a draft, staged or
    ///     halted release, which the new release would be sent in place of. Off by default.
    /// - Throws: ``GooglePlayCommitUnconfirmedError`` when the commit was sent but its outcome is
    ///   not known. The edit is then left alone: check the track before trying again.
    ///   ``GooglePlayUnfinishedReleaseError`` when `rejectUnfinishedReleases` stops the upload.
    ///   Other Google failures are a `GoogleAPIError`; all of these are a `GoogleServiceError`.
    /// - Returns: The version code of the uploaded artifact.
    @discardableResult
    public func uploadAndRelease(
        aabPath: String? = nil,
        apkPath: String? = nil,
        track: String,
        releaseName: String? = nil,
        releaseNotes: [GooglePlayReleaseNote] = [],
        status: GooglePlayReleaseStatus = .completed,
        userFraction: Double? = nil,
        commitOptions: GooglePlayCommitOptions = .default,
        rejectUnfinishedReleases: Bool = false
    ) async throws -> Int {
        guard aabPath == nil || apkPath == nil else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "GooglePlayUploadService: provide either aabPath or apkPath, not both")
        }
        try Self.validateRollout(status: status, userFraction: userFraction)

        // Check the artifact before creating an edit, so a missing or unreadable file fails
        // without leaving an orphaned edit behind in the Play Console. The file itself is
        // streamed during the upload, never loaded into memory.
        let artifactURL: URL
        let isBundle: Bool
        if let aab = aabPath {
            artifactURL = try checkedArtifact(path: aab)
            isBundle = true
        } else if let apk = apkPath {
            artifactURL = try checkedArtifact(path: apk)
            isBundle = false
        } else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "GooglePlayUploadService: provide either aabPath or apkPath")
        }

        // 1. Create edit
        logger.info("Creating Play Store edit for package '\(packageName)'")
        await OperationProgress.report?(10, "Creating release edit")
        let edit = try await client.createEdit(packageName: packageName)
        logger.info("Created edit: \(edit.id)")

        do {
            if rejectUnfinishedReleases {
                try await checkNoUnfinishedRelease(editId: edit.id, track: track)
            }

            // 2. Upload artifact
            await OperationProgress.report?(25, "Uploading artifact")
            let versionCode: Int
            if isBundle {
                versionCode = try await uploadBundle(editId: edit.id, fileURL: artifactURL).versionCode
                logger.info("Uploaded AAB versionCode=\(versionCode)")
            } else {
                versionCode = try await uploadApk(editId: edit.id, fileURL: artifactURL).versionCode
                logger.info("Uploaded APK versionCode=\(versionCode)")
            }

            // 3. Assign to track
            logger.info("Assigning versionCode=\(versionCode) to track '\(track)'")
            await OperationProgress.report?(70, "Assigning release to track")
            try await assignToTrack(
                editId: edit.id,
                track: track,
                versionCode: versionCode,
                releaseName: releaseName,
                releaseNotes: releaseNotes,
                status: status,
                userFraction: userFraction
            )

            // 4. Commit edit
            logger.info("Committing Play Store edit \(edit.id)")
            await OperationProgress.report?(90, "Committing release")
            do {
                try await client.commitEdit(packageName: packageName, editId: edit.id, options: commitOptions)
            } catch {
                if Self.wasRefused(error) { throw error }
                throw GooglePlayCommitUnconfirmedError(
                    packageName: packageName, track: track, versionCode: versionCode, editID: edit.id,
                    underlying: error)
            }
            logger.info("Play Store edit committed. versionCode=\(versionCode) is committed to track '\(track)'")

            return versionCode
        } catch let error as GooglePlayCommitUnconfirmedError {
            logger.error("\(error.localizedDescription)")
            throw error
        } catch {
            // An uncommitted edit lingers in the Play Console and blocks a human from starting
            // their own, so a failed run cleans up after itself, even when the failure is that the
            // task was cancelled. Cleanup errors are discarded so they cannot mask the failure that
            // actually matters.
            logger.info("Discarding Play Store edit \(edit.id) after a failed upload")
            try? await client.discardEdit(packageName: packageName, editId: edit.id)
            throw error
        }
    }

    // MARK: - Validation

    /// Whether a commit is known not to have applied: Google refused it, or it was never sent
    /// because the request could not be signed or built. A lost response, a timeout or a server error
    /// leaves that unknown.
    static func wasRefused(_ error: any Error) -> Bool {
        switch error as? GoogleAPIError {
        case .apiError(let status, _): (400..<500).contains(status) && status != 408
        case .jwtGenerationFailed, .invalidConfiguration: true
        default: false
        }
    }

    private func checkNoUnfinishedRelease(editId: String, track: String) async throws {
        let current: GooglePlayTrack = try await client.get(try client.trackPath(packageName, editId, track))
        let unfinished = (current.releases ?? []).filter { $0.status != .completed }
        guard unfinished.isEmpty else {
            throw GooglePlayUnfinishedReleaseError(packageName: packageName, track: track, releases: unfinished)
        }
    }

    /// Checks the status/fraction pairing before any network call.
    ///
    /// Both directions matter. A staged release with no fraction is rejected by Play with an
    /// opaque 400, and a fraction supplied alongside a `.completed` release used to be dropped
    /// silently — meaning a caller who asked for a 50% rollout shipped to 100% of users and got
    /// a success back. Failing loudly is the only safe answer to that second case.
    static func validateRollout(status: GooglePlayReleaseStatus, userFraction: Double?) throws {
        let isStaged = status == .inProgress || status == .halted

        if let userFraction {
            guard isStaged else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: """
                        Google Play: userFraction is only valid on a staged release (inProgress or \
                        halted), but status is '\(status.rawValue)'. Drop the fraction, or use \
                        status inProgress to stage the rollout.
                        """
                )
            }
            guard userFraction > 0, userFraction < 1 else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: """
                        Google Play: userFraction must be greater than 0 and less than 1 \
                        (exclusive), got \(userFraction). Use status completed for a full rollout.
                        """
                )
            }
        } else if status == .inProgress {
            throw GoogleAPIError.invalidConfiguration(
                reason: """
                    Google Play: status inProgress stages a partial rollout and requires a \
                    userFraction between 0 and 1 (exclusive). Use status completed to release to \
                    every user.
                    """
            )
        }
    }

    // MARK: - Private

    private func uploadBundle(editId: String, fileURL: URL) async throws -> GooglePlayBundle {
        let responseData = try await client.uploadFile(
            path: try client.editPath(packageName, editId, "/bundles"),
            fileURL: fileURL,
            contentType: "application/octet-stream"
        )
        return try decode(GooglePlayBundle.self, from: responseData, path: "edits/\(editId)/bundles")
    }

    private func uploadApk(editId: String, fileURL: URL) async throws -> GooglePlayApk {
        let responseData = try await client.uploadFile(
            path: try client.editPath(packageName, editId, "/apks"),
            fileURL: fileURL,
            contentType: "application/vnd.android.package-archive"
        )
        return try decode(GooglePlayApk.self, from: responseData, path: "edits/\(editId)/apks")
    }

    private func assignToTrack(
        editId: String,
        track: String,
        versionCode: Int,
        releaseName: String?,
        releaseNotes: [GooglePlayReleaseNote],
        status: GooglePlayReleaseStatus,
        userFraction: Double?
    ) async throws {
        let release = GooglePlayRelease(
            name: releaseName,
            versionCodes: ["\(versionCode)"],
            status: status,
            // Play accepts userFraction only on a staged release — inProgress or halted. Sending
            // it on a completed or draft release is rejected.
            userFraction: (status == .inProgress || status == .halted) ? userFraction : nil,
            releaseNotes: releaseNotes.isEmpty ? nil : releaseNotes
        )
        // Setting a track replaces all of its releases. A staged, halted or draft release sits beside the one
        // users already have, so that one is sent back. A completed release takes over from all of them.
        var kept: [GooglePlayRelease] = []
        if status != .completed {
            let current: GooglePlayTrack = try await client.get(try client.trackPath(packageName, editId, track))
            let superseded = GooglePlayClient.supersededStatuses(by: status)
            kept = (current.releases ?? []).filter { !superseded.contains($0.status) }
        }
        _ = try await client.setTrack(
            packageName: packageName,
            editId: editId,
            track: GooglePlayTrack(track: track, releases: kept + [release])
        )
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data, path: String) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw GoogleAPIError.decodingFailed(path: path, type: "\(type)", underlying: error)
        }
    }

    /// Resolves the artifact path, failing unless it is a readable regular file.
    ///
    /// Reading the bytes used to prove this as a side effect; now that the upload streams the
    /// file, the checks have to be explicit to keep failing before an edit exists.
    private func checkedArtifact(path: String) throws -> URL {
        let url = URL(fileURLWithPath: path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: artifact not found at '\(path)'")
        }
        guard !isDirectory.boolValue else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: artifact path '\(path)' is a directory")
        }
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: artifact at '\(path)' is not readable")
        }
        return url
    }
}
