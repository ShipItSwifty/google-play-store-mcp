import Foundation

/// A failure reported by `GoogleAuthKit` or `GooglePlayKit`.
///
/// Every Google failure conforms, so a consumer can catch `any GoogleServiceError` once instead of
/// naming each type. ``GoogleAPIError`` covers request, response, and configuration failures; a
/// type of its own exists only where a failure carries more than that, such as a release whose
/// commit outcome is unknown. More types and more ``GoogleAPIError`` cases may be added.
///
/// Other errors, such as `CancellationError`, do not conform, so keep a fallback.
public protocol GoogleServiceError: LocalizedError, Sendable {
    /// The API error at the root of this failure, when there is one.
    ///
    /// Use it to classify the failure, by HTTP status for example. Report the failure's own
    /// `errorDescription`, which can say more than the root does.
    var googleAPIError: GoogleAPIError? { get }
}
