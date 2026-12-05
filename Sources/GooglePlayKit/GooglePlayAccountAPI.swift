import Foundation
import GoogleAuthKit
import Logging

private let accountLogger = Logger(label: "GooglePlayKit.Account")

/// Developer account users, their per-app grants, and app signing with a self-hosted Cloud KMS
/// key.
///
/// None of these are edit-scoped: a change applies the moment Google accepts it. Users and grants
/// are addressed by the developer account id and the user's email address
/// (`developers/{developer}/users/{email}`). Email addresses are personal data: they are never
/// logged (``loggablePath(_:)`` replaces the segment after `users/`), and an error names one only
/// by ``abbreviatedEmail(_:)``, even when Google's error body repeats it.
extension GooglePlayClient {

    /// The largest PEM certificate file the signing helpers read. A certificate is a few kilobytes.
    public static let pemCertificateByteLimit = 65_536

    /// The largest signing certificate lineage file the signing helpers read.
    public static let signingLineageByteLimit = 1_048_576

    // MARK: - Identifiers

    /// The first character of an email address's local part, then `…@` and the domain, such as
    /// `u…@example.com`: enough to tell two people apart in a message, not the address itself.
    public static func abbreviatedEmail(_ email: String) -> String {
        guard let at = email.lastIndex(of: "@"), at != email.startIndex else { return abbreviatedIdentifier(email) }
        return "\(email.prefix(1))…\(email[at...])"
    }

    /// Whether `value` looks like an email address: one `@` with text on both sides, a dot in
    /// the domain, and none of whitespace, control characters, `/`, `\`, `?`, `#`, `%`, or `:`.
    public static func isPlausibleEmail(_ value: String) -> Bool {
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."), !parts[1].hasPrefix("."),
            !parts[1].hasSuffix(".")
        else { return false }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            .union(CharacterSet(charactersIn: "/\\?#%:"))
        return value.unicodeScalars.allSatisfy { !forbidden.contains($0) }
    }

    /// `email` as one path segment, refused unless ``isPlausibleEmail(_:)``. A refusal names the
    /// address only by ``abbreviatedEmail(_:)``.
    public static func userSegment(_ email: String) throws -> String {
        guard isPlausibleEmail(email) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: """
                    Google Play: '\(abbreviatedEmail(email))' is not a usable email address; it needs one '@', a \
                    domain with a dot, and no whitespace, '/', '\\', '?', '#', '%', or ':'.
                    """
            )
        }
        return try pathSegment(email, name: "email")
    }

    /// `developers/{developerId}`, the id encoded as one segment.
    func developerPath(_ developerId: String) throws -> String {
        "/developers/" + (try Self.monetizationSegment(developerId, name: "developerId"))
    }

    /// `developers/{developerId}/users/{email}`.
    func userPath(_ developerId: String, _ email: String) throws -> String {
        try developerPath(developerId) + "/users/" + Self.userSegment(email)
    }

    /// `developers/{developerId}/users/{email}/grants/{packageName}`.
    func grantPath(_ developerId: String, _ email: String, _ packageName: String) throws -> String {
        try userPath(developerId, email) + "/grants/" + Self.monetizationSegment(packageName, name: "packageName")
    }

    /// The resource name Google uses for the user, unencoded, as it appears in a body.
    static func userName(_ developerId: String, _ email: String) -> String {
        "developers/\(developerId)/users/\(email)"
    }

    /// Runs one request, logging before, after, and on failure without the email address, and
    /// shortening it in a thrown error.
    private func accountCall<T>(_ description: String, email: String?, _ body: () async throws -> T) async throws -> T {
        accountLogger.info("\(description)")
        do {
            let result = try await body()
            accountLogger.info("Done: \(description)")
            return result
        } catch let error as GoogleAPIError {
            let status: Int
            if case .apiError(let code, _) = error { status = code } else { status = 0 }
            accountLogger.error("Failed: \(description) (status \(status))")
            throw Self.redacting(error, [email].compactMap { $0 }, abbreviation: Self.abbreviatedEmail)
        }
    }

    // MARK: - Users

    /// One page of the users with access to a developer account (`users.list`), each with their
    /// account-wide permissions and per-app grants.
    ///
    /// - Parameters:
    ///   - developerId: The developer account id: the number after `/developers/` in a Play
    ///     Console URL.
    ///   - pageSize: How many users to return; `nil` for Google's default.
    ///   - pageToken: `nextPageToken` from the previous page.
    public func listUsers(
        developerId: String, pageSize: Int? = nil, pageToken: String? = nil
    ) async throws -> GooglePlayCatalogPage<GooglePlayUser> {
        let query = Self.catalogQuery([("pageSize", pageSize.map { String($0) }), ("pageToken", pageToken)])
        let path = try developerPath(developerId) + "/users" + query
        let response: UsersResponse = try await accountCall("Listing the users of developer account \(developerId)", email: nil) {
            try await get(path)
        }
        return GooglePlayCatalogPage(items: response.users ?? [], nextPageToken: response.nextPageToken)
    }

    /// Invites a user to a developer account (`users.create`). Google emails them an invitation;
    /// per-app access is added afterwards with ``createGrant(developerId:email:packageName:appLevelPermissions:)``.
    /// Never retried.
    ///
    /// - Parameters:
    ///   - developerId: The developer account id: the number after `/developers/` in a Play
    ///     Console URL.
    ///   - email: The address to invite, such as `user@example.com`. Refused before any request
    ///     unless ``isPlausibleEmail(_:)``.
    ///   - developerAccountPermissions: Account-wide permissions to give them. Empty, the
    ///     default, gives none.
    ///   - expirationTime: When their access ends, as an RFC 3339 time in the future. `nil`
    ///     sets no expiry.
    public func createUser(
        developerId: String, email: String,
        developerAccountPermissions: [GooglePlayDeveloperAccountPermission] = [],
        expirationTime: String? = nil
    ) async throws -> GooglePlayUser {
        let path = try developerPath(developerId) + "/users"
        _ = try Self.userSegment(email)
        let body = UserBody(
            name: Self.userName(developerId, email), email: email,
            developerAccountPermissions: developerAccountPermissions.isEmpty ? nil : developerAccountPermissions.map(\.rawValue),
            expirationTime: expirationTime)
        return try await accountCall("Inviting a user to developer account \(developerId)", email: email) {
            try await post(path, body: body)
        }
    }

    /// Changes a user's account-wide permissions, the expiry of their access, or both
    /// (`users.patch`). The update mask names only what is given. Never retried.
    ///
    /// - Parameters:
    ///   - developerId: The developer account id: the number after `/developers/` in a Play
    ///     Console URL.
    ///   - email: The email address of the user to change.
    ///   - developerAccountPermissions: The complete new list, replacing the current one; an
    ///     empty list removes every account-wide permission. `nil` leaves them unchanged.
    ///   - expiration: The new expiry, or `nil` to leave it unchanged.
    /// - Throws: Before any request, when both are `nil`.
    public func updateUser(
        developerId: String, email: String,
        developerAccountPermissions: [GooglePlayDeveloperAccountPermission]? = nil,
        expiration: GooglePlayUserExpiration? = nil
    ) async throws -> GooglePlayUser {
        var mask: [String] = []
        if developerAccountPermissions != nil { mask.append("developerAccountPermissions") }
        if expiration != nil { mask.append("expirationTime") }
        guard !mask.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: a user update needs new account permissions, a new expiry, or both.")
        }
        var expirationTime: String?
        if case .at(let time) = expiration { expirationTime = time }
        let body = UserBody(
            name: Self.userName(developerId, email), email: nil,
            developerAccountPermissions: developerAccountPermissions?.map(\.rawValue), expirationTime: expirationTime)
        let path = try userPath(developerId, email) + Self.catalogQuery([("updateMask", mask.joined(separator: ","))])
        return try await accountCall("Updating a user of developer account \(developerId)", email: email) {
            try await patch(path, body: body)
        }
    }

    /// Removes every permission a user holds in a developer account, account-wide and on every
    /// app (`users.delete`). Retried on a transient failure, like every `DELETE`.
    public func deleteUser(developerId: String, email: String) async throws {
        let path = try userPath(developerId, email)
        try await accountCall("Removing a user from developer account \(developerId)", email: email) {
            try await delete(path)
        }
    }

    // MARK: - Grants

    /// Gives a user permissions on one app (`grants.create`). Never retried.
    public func createGrant(
        developerId: String, email: String, packageName: String,
        appLevelPermissions: [GooglePlayAppLevelPermission]
    ) async throws -> GooglePlayGrant {
        let path = try userPath(developerId, email) + "/grants"
        let name = try grantName(developerId, email, packageName)
        let body = GooglePlayGrant(name: name, packageName: packageName, appLevelPermissions: appLevelPermissions.map(\.rawValue))
        return try await accountCall("Granting a user access to \(packageName) in developer account \(developerId)", email: email) {
            try await post(path, body: body)
        }
    }

    /// Replaces a user's permissions on one app (`grants.patch`, update mask
    /// `appLevelPermissions`). Never retried.
    public func updateGrant(
        developerId: String, email: String, packageName: String,
        appLevelPermissions: [GooglePlayAppLevelPermission]
    ) async throws -> GooglePlayGrant {
        let path = try grantPath(developerId, email, packageName) + Self.catalogQuery([("updateMask", "appLevelPermissions")])
        let body = GooglePlayGrant(
            name: try grantName(developerId, email, packageName), appLevelPermissions: appLevelPermissions.map(\.rawValue))
        return try await accountCall(
            "Changing a user's access to \(packageName) in developer account \(developerId)", email: email
        ) {
            try await patch(path, body: body)
        }
    }

    /// Removes a user's permissions on one app (`grants.delete`). Retried on a transient failure,
    /// like every `DELETE`.
    public func deleteGrant(developerId: String, email: String, packageName: String) async throws {
        let path = try grantPath(developerId, email, packageName)
        try await accountCall(
            "Removing a user's access to \(packageName) in developer account \(developerId)", email: email
        ) {
            try await delete(path)
        }
    }

    private func grantName(_ developerId: String, _ email: String, _ packageName: String) throws -> String {
        _ = try grantPath(developerId, email, packageName)
        return "\(Self.userName(developerId, email))/grants/\(packageName)"
    }

    // MARK: - App signing (self-hosted Cloud KMS keys only)

    /// Enrolls an app in Play App Signing with a self-hosted Cloud KMS key
    /// (`appsigning.enrollApp`).
    ///
    /// Google's warning applies: this is not standard enrollment, which the API cannot do. It is
    /// only for organizations that must keep the key in their own Cloud KMS, and the key must
    /// already grant Google Play's service account Decrypt and Sign. Never retried.
    ///
    /// - Throws: Before any request, unless exactly one of `enrollExistingApp` and
    ///   `enrollNewApp` is set and the key version resource is well formed.
    public func enrollAppSigning(
        packageName: String, request: GooglePlayEnrollAppRequest
    ) async throws -> GooglePlayEnrollAppResponse {
        let keys = [request.enrollExistingApp?.cloudKmsKey, request.enrollNewApp?.cloudKmsKeyAndCert.cloudKmsKey].compactMap { $0 }
        guard keys.count == 1, let key = keys.first else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: an app signing enrollment sets exactly one of enrollExistingApp and enrollNewApp.")
        }
        _ = try Self.validatedKmsKeyVersion(key.cryptoKeyVersionResource)
        let path = "/applications/" + (try Self.monetizationSegment(packageName, name: "packageName")) + "/appSigning:enrollApp"
        return try await accountCall("Enrolling \(packageName) in Play App Signing with a Cloud KMS key", email: nil) {
            try await post(path, body: request)
        }
    }

    /// Rotates an app's signing key to a new self-hosted Cloud KMS key
    /// (`appsigning.rotateAppSigningKey`).
    ///
    /// Google's warning applies: this works only for apps enrolled with a self-hosted Cloud KMS
    /// key; apps on standard Google-managed Play App Signing rotate their key in the Play Console.
    /// Never retried.
    public func rotateAppSigningKey(
        packageName: String, request: GooglePlayRotateAppSigningKeyRequest
    ) async throws -> GooglePlayRotateAppSigningKeyResponse {
        _ = try Self.validatedKmsKeyVersion(request.rotatedCloudKmsKey.cloudKmsKeyAndCert.cloudKmsKey.cryptoKeyVersionResource)
        guard !request.rotatedCloudKmsKey.signingCertificateLineage.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: the signing certificate lineage is empty.")
        }
        let path =
            "/applications/" + (try Self.monetizationSegment(packageName, name: "packageName")) + "/appSigning:rotateAppSigningKey"
        return try await accountCall("Rotating the app signing key of \(packageName)", email: nil) {
            try await post(path, body: request)
        }
    }

    /// `value`, or a failure unless it is a Cloud KMS key version resource:
    /// `projects/{project}/locations/{location}/keyRings/{ring}/cryptoKeys/{key}/cryptoKeyVersions/{version}`,
    /// each id non-empty and free of whitespace.
    public static func validatedKmsKeyVersion(_ value: String) throws -> String {
        let segments = value.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let labels = ["projects", "locations", "keyRings", "cryptoKeys", "cryptoKeyVersions"]
        let wellFormed =
            segments.count == labels.count * 2
            && labels.enumerated().allSatisfy { index, label in
                let id = segments[index * 2 + 1]
                return segments[index * 2] == label && !id.isEmpty && id != "." && id != ".."
                    && id.unicodeScalars.allSatisfy { !CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }
            }
        guard wellFormed else {
            throw GoogleAPIError.invalidConfiguration(
                reason: """
                    Google Play: '\(value)' is not a Cloud KMS key version. Expected \
                    projects/<project>/locations/<location>/keyRings/<ring>/cryptoKeys/<key>/cryptoKeyVersions/<version>.
                    """
            )
        }
        return value
    }

    /// The bytes of a PEM certificate file, checked: at most ``pemCertificateByteLimit`` bytes of
    /// UTF-8 text holding one `BEGIN CERTIFICATE` block.
    public static func pemCertificate(at url: URL) throws -> Data {
        let size = try checkedFileSize(at: url, what: "PEM certificate")
        guard size > 0, size <= pemCertificateByteLimit else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: the PEM certificate is \(size) bytes; expected 1 to \(pemCertificateByteLimit).")
        }
        let data = try readFile(at: url, what: "PEM certificate")
        guard let text = String(data: data, encoding: .utf8), text.contains("-----BEGIN CERTIFICATE-----"),
            text.contains("-----END CERTIFICATE-----")
        else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: '\(url.lastPathComponent)' is not a PEM certificate (no BEGIN/END CERTIFICATE block).")
        }
        return data
    }

    /// The bytes of a signing certificate lineage file (`apksigner rotate --out`), checked: not
    /// empty, at most ``signingLineageByteLimit`` bytes.
    public static func signingCertificateLineage(at url: URL) throws -> Data {
        let size = try checkedFileSize(at: url, what: "signing certificate lineage")
        guard size > 0, size <= signingLineageByteLimit else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: the signing certificate lineage is \(size) bytes; expected 1 to \(signingLineageByteLimit).")
        }
        return try readFile(at: url, what: "signing certificate lineage")
    }

    private static func readFile(at url: URL, what: String) throws -> Data {
        do {
            return try Data(contentsOf: url)
        } catch {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: could not read the \(what) at '\(url.path)': \(error.localizedDescription)")
        }
    }
}

/// A `User` request body. `nil` fields are left out.
private struct UserBody: Encodable {
    let name: String
    let email: String?
    let developerAccountPermissions: [String]?
    let expirationTime: String?
}

private struct UsersResponse: Decodable {
    let users: [GooglePlayUser]?
    let nextPageToken: String?
}
