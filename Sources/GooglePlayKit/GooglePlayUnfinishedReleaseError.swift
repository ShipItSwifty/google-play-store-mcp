import Foundation
import GoogleAuthKit

/// An upload stopped because the track has a release that is not completed.
///
/// Thrown only when ``GooglePlayUploadService`` is asked to reject unfinished releases. Nothing
/// was uploaded. Finish or remove the release first, or turn the check off.
public struct GooglePlayUnfinishedReleaseError: Error, Sendable {
    /// The app's package name.
    public let packageName: String
    /// The track that was to be released to.
    public let track: String
    /// The track's draft, staged, and halted releases.
    public let releases: [GooglePlayRelease]

    /// Creates the error, for example to test how a caller handles it.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name.
    ///   - track: The track that was to be released to.
    ///   - releases: The track's releases that are not completed.
    public init(packageName: String, track: String, releases: [GooglePlayRelease]) {
        self.packageName = packageName
        self.track = track
        self.releases = releases
    }
}

extension GooglePlayUnfinishedReleaseError: GoogleServiceError {
    /// A `GoogleAPIError.invalidConfiguration` naming the releases.
    public var googleAPIError: GoogleAPIError? { .invalidConfiguration(reason: reason) }

    /// A human-readable description of the error.
    public var errorDescription: String? { googleAPIError?.errorDescription }

    private var reason: String {
        let found = releases.map { release in
            "\(release.status.rawValue) (version codes \((release.versionCodes ?? []).joined(separator: ", ")))"
        }
        return """
            Google Play: track '\(track)' has a release that is not completed: \(found.joined(separator: "; ")). \
            Finish or remove it first, or turn the check off. Nothing was uploaded.
            """
    }
}
