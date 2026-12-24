import Foundation
import GoogleAuthKit

/// An edit whose commit was sent without an answer that says whether it applied.
///
/// Thrown by ``GooglePlayClient/withCommittedEdit(packageName:options:_:)`` and every write built on
/// it: rollout changes, promotions, store listings, images, app details, testers, tracks, and
/// release artifacts. An upload throws ``GooglePlayCommitUnconfirmedError`` instead, which also names
/// the track and version code.
///
/// Do not repeat the write until the app's state has been checked: the change may already be live.
public struct GooglePlayEditCommitUnconfirmedError: Error, Sendable {
    /// The app's package name.
    public let packageName: String
    /// The edit that was being committed.
    public let editID: String
    /// What happened to the commit request.
    public let underlying: any Error

    /// Creates the error, for example to test how a caller handles it.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name.
    ///   - editID: The edit that was being committed.
    ///   - underlying: What happened to the commit request.
    public init(packageName: String, editID: String, underlying: any Error) {
        self.packageName = packageName
        self.editID = editID
        self.underlying = underlying
    }
}

extension GooglePlayEditCommitUnconfirmedError: GoogleServiceError {
    /// What happened to the commit request, when that was an API error.
    ///
    /// Do not report this in place of the error itself: it does not say that the change may already
    /// be live.
    public var googleAPIError: GoogleAPIError? { underlying as? GoogleAPIError }

    /// A human-readable description of the error.
    public var errorDescription: String? {
        """
        Google Play: it is not known whether the changes to \(packageName) were committed (edit \(editID)). \
        They may already be live: check the app's current state before trying again. \
        Cause: \(underlying.localizedDescription)
        """
    }
}
