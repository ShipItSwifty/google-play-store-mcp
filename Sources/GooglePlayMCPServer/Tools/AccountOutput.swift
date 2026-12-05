import Foundation
import GooglePlayKit

/// The `structuredContent` payloads of the account administration tools.
///
/// Users are the developer's own team, listed by email address: these payloads carry the
/// addresses the call asked about or listed, and nothing else about the person.
extension ToolOutput {

    struct Users: Codable {
        let developerId: String
        let users: [GooglePlayUser]
        /// Pass as `pageToken` for the next page; absent on the last page.
        let nextPageToken: String?
    }

    struct AccountWrite: Codable {
        let developerId: String
        /// `user` or `grant`.
        let resource: String
        let action: String
        let email: String
        /// The app, for a grant.
        var packageName: String?
        /// The user as Google returned it after an invite or update.
        var user: GooglePlayUser?
        /// The grant as Google returned it after a grant or update.
        var grant: GooglePlayGrant?
        /// For a remove or revoke: `deleted` when Google confirmed it, or `notFoundOnRetry` when a
        /// retry after a transient error answered 404, so the user or grant was either removed by
        /// the first attempt or never existed.
        var deleteOutcome: GooglePlayDeleteOutcome?
    }

    struct AppSigningWrite: Codable {
        let packageName: String
        let action: String
        let cryptoKeyVersionResource: String
        var signingCertificate: GooglePlayCertificateHashes?
        var uploadCertificate: GooglePlayCertificateHashes?
        var rotatedKeyCertificate: GooglePlayCertificateHashes?
    }
}
