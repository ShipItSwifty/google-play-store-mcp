import Foundation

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
}

extension GooglePlayCommitUnconfirmedError: LocalizedError {
    /// A human-readable description of the error.
    public var errorDescription: String? {
        """
        Google Play: it is not known whether version code \(versionCode) of \(packageName) was committed to \
        track '\(track)' (edit \(editID)). Check the track before trying again. \
        Cause: \(underlying.localizedDescription)
        """
    }
}
