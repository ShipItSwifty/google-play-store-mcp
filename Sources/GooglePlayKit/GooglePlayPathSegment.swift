import Foundation
import GoogleAuthKit

extension GooglePlayClient {

    /// The characters a path segment keeps as-is: every character legal in a URL path except `/`.
    ///
    /// Identifiers Play hands out (edit ids, track names such as `wear:production`, review ids
    /// such as `gp:AOq…`, BCP 47 language tags, image ids) use only these, so encoding them
    /// changes nothing. `/`, `?`, `#`, `%`, whitespace, and non-ASCII characters are
    /// percent-encoded, so a value can never add a segment, start a query, or end the path.
    static let pathSegmentAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))

    /// `value` encoded as exactly one URL path segment.
    ///
    /// Use it for every identifier interpolated into a request path. A value Play issued comes
    /// back byte for byte; anything that could address a different resource is encoded or
    /// refused.
    ///
    /// - Parameters:
    ///   - value: The identifier, such as a track name, language tag, or edit id.
    ///   - name: What the identifier is, for the error message.
    /// - Throws: ``GoogleAPIError/invalidConfiguration(reason:)`` when `value` is empty, `.`, or
    ///   `..`: each would make the path name a different resource, and no encoding prevents that
    ///   once a server normalizes the path.
    public static func pathSegment(_ value: String, name: String = "identifier") throws -> String {
        guard !value.isEmpty, value != ".", value != ".." else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: \(name) '\(value)' cannot be used in a request path.")
        }
        guard let encoded = value.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: \(name) '\(value)' could not be percent-encoded.")
        }
        return encoded
    }

    /// `/applications/{packageName}/edits/{editId}` followed by `rest`, with the edit id encoded
    /// as one segment.
    func editPath(_ packageName: String, _ editId: String, _ rest: String = "") throws -> String {
        "/applications/\(packageName)/edits/\(try Self.pathSegment(editId, name: "editId"))\(rest)"
    }
}
