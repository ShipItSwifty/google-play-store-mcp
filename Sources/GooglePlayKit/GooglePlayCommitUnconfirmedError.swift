import Foundation
import GoogleAuthKit

/// A release whose commit was sent without an answer that says whether it applied.
///
/// Do not upload again until the track has been checked: the release may already be on it.
public struct GooglePlayCommitUnconfirmedError: Error, Sendable {
    /// The app's package name.
    public let packageName: String
    /// The track the release was assigned to.
    public let track: String
    /// The version code of the uploaded artifact.
    public let versionCode: Int
    /// The edit that was being committed.
    public let editID: String
    /// What happened to the commit request.
    public let underlying: any Error

    /// Creates the error, for example to test how a caller handles it.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name.
    ///   - track: The track the release was assigned to.
    ///   - versionCode: The version code of the uploaded artifact.
    ///   - editID: The edit that was being committed.
    ///   - underlying: What happened to the commit request.
    public init(packageName: String, track: String, versionCode: Int, editID: String, underlying: any Error) {
        self.packageName = packageName
        self.track = track
        self.versionCode = versionCode
        self.editID = editID
        self.underlying = underlying
    }
}

extension GooglePlayCommitUnconfirmedError: GoogleServiceError {
    /// What happened to the commit request, when that was an API error.
    ///
    /// Do not report this in place of the error itself: it does not say that the release may
    /// already be on the track.
    public var googleAPIError: GoogleAPIError? { underlying as? GoogleAPIError }

    /// A human-readable description of the error.
    public var errorDescription: String? {
        """
        Google Play: it is not known whether version code \(versionCode) of \(packageName) was committed to \
        track '\(track)' (edit \(editID)). Check the track before trying again. \
        Cause: \(underlying.localizedDescription)
        """
    }
}
