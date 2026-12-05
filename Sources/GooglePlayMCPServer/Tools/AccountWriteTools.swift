import Foundation
import GoogleAuthKit
import GooglePlayKit
import GooglePlayMCPSDK

/// Write tools over developer account users, their per-app grants, and app signing keys.
///
/// These decide who can reach the Play Console and who can ship an app, and a mistake can lock
/// people out of the account, so they need a switch of their own, ``Capability/accountAdmin``, on
/// top of the write switch. Each call also needs `confirm: true`, refused with a message naming
/// the person or app and the exact change; the model fills that in itself, so it is a check
/// against slips, not the safeguard. None is edit-scoped: a change applies when Google accepts it.
extension PlayTools {

    /// Said in every account administration write result.
    static let accountChangeApplied = "Applied immediately: account changes are not edit-scoped, so there is nothing to commit."

    /// Put in every account administration write tool's description.
    static let accountAdminRequestOnly = """
        Use only when the user explicitly asks for this change to a person or app they name; never \
        on your own initiative. Read play_list_users first. Removing or demoting the service account \
        this server runs as, or the last admin, can lock everyone out of these tools.
        """

    static let accountConfirmArgument = ToolArgument.boolean(
        "confirm",
        "Must be true: set it only after the user has approved this exact change. Refused without it.")

    static let emailArgument = ToolArgument.string(
        "email", "The user's email address, e.g. user@example.com.", required: true)

    static let grantablePermissionNames = GooglePlayDeveloperAccountPermission.grantable.map(\.rawValue)
    static let grantableAppPermissionNames = GooglePlayAppLevelPermission.grantable.map(\.rawValue)

    static let accountWriteSpecs: [ToolSpec] = [
        ToolSpec(
            name: "play_manage_user",
            description: """
                Invite, change, or remove a user of a developer account. invite (users.create) sends \
                Google's invitation email and sets account-wide permissions and an optional expiry; \
                give access to single apps afterwards with play_manage_user_grant. update (users.patch) \
                replaces the account-wide permission list (clearDeveloperAccountPermissions empties it) \
                and sets or removes the expiry. remove (users.delete) takes away every permission the \
                user holds, account-wide and on every app, at once. CAN_MANAGE_PERMISSIONS_GLOBAL is \
                admin: it can manage every user. \(accountAdminRequestOnly)
                """,
            arguments: [
                developerIdArgument,
                actionArgument(["invite", "update", "remove"], "What to do."),
                emailArgument,
                .stringArray(
                    "developerAccountPermissions",
                    "For invite and update: the complete list of account-wide permissions, e.g. "
                        + "[\"CAN_VIEW_NON_FINANCIAL_DATA_GLOBAL\",\"CAN_REPLY_TO_REVIEWS_GLOBAL\"]. Update replaces the current list.",
                    allowedValues: grantablePermissionNames),
                .boolean("clearDeveloperAccountPermissions", "For update: remove every account-wide permission (per-app grants stay)."),
                .string(
                    "expirationTime",
                    "For invite and update: when the user's access ends, an RFC 3339 time in the future, e.g. 2027-06-30T00:00:00Z."),
                .boolean("removeExpiration", "For update: make the user's access stop expiring."),
                accountConfirmArgument,
            ],
            isReadOnly: false,
            requires: [.accountAdmin]
        ) { arguments, client in
            let developerId = try developerId(arguments)
            let action = try requiredAction(arguments, ["invite", "update", "remove"])
            try refuseAccountPackageName(arguments, tool: "play_manage_user")
            let email = try accountEmail(arguments)
            var output = ToolOutput.AccountWrite(developerId: developerId, resource: "user", action: action, email: email)
            let account = "developer account \(developerId)"
            switch action {
            case "invite":
                try rejectUnused(
                    arguments, action: action,
                    allowed: ["developerId", "email", "developerAccountPermissions", "expirationTime", "confirm"])
                let permissions = try developerPermissions(arguments) ?? []
                let expiry = try expirationTime(arguments)
                try requireConfirmation(
                    arguments, "confirm",
                    "This invites \(email) to \(account) with account-wide permissions \(describe(permissions.map(\.rawValue)))"
                        + "\(expiry.map { ", access ending \($0)" } ?? ""). Google emails them an invitation."
                        + adminWarning(permissions.map(\.rawValue)))
                let user = try await client().createUser(
                    developerId: developerId, email: email, developerAccountPermissions: permissions, expirationTime: expiry)
                output.user = user
                return try .rendered(
                    "Invited \(email) to \(account). \(accountChangeApplied)\n" + render(user: user).joined(separator: "\n"),
                    structured: output)
            case "update":
                try rejectUnused(
                    arguments, action: action,
                    allowed: [
                        "developerId", "email", "developerAccountPermissions", "clearDeveloperAccountPermissions", "expirationTime",
                        "removeExpiration", "confirm",
                    ])
                let listed = try developerPermissions(arguments)
                let clear = try arguments.bool("clearDeveloperAccountPermissions") == true
                if listed != nil, clear {
                    throw GoogleAPIError.invalidConfiguration(
                        reason: "Pass developerAccountPermissions or clearDeveloperAccountPermissions, not both.")
                }
                let permissions = clear ? [] : listed
                let expiryTime = try expirationTime(arguments)
                let removeExpiry = try arguments.bool("removeExpiration") == true
                if expiryTime != nil, removeExpiry {
                    throw GoogleAPIError.invalidConfiguration(reason: "Pass expirationTime or removeExpiration, not both.")
                }
                let expiration: GooglePlayUserExpiration? = removeExpiry ? .never : expiryTime.map { .at($0) }
                guard permissions != nil || expiration != nil else {
                    throw GoogleAPIError.invalidConfiguration(
                        reason: """
                            Nothing to update: pass developerAccountPermissions (or clearDeveloperAccountPermissions), \
                            expirationTime, or removeExpiration.
                            """
                    )
                }
                var changes: [String] = []
                if let permissions {
                    changes.append(
                        "replaces the account-wide permissions of \(email) in \(account) with \(describe(permissions.map(\.rawValue)))")
                }
                switch expiration {
                case .at(let time)?: changes.append("makes the access of \(email) end \(time)")
                case .never?: changes.append("makes the access of \(email) stop expiring")
                case nil: break
                }
                try requireConfirmation(
                    arguments, "confirm",
                    "This \(changes.joined(separator: " and ")). Per-app grants are unchanged."
                        + adminWarning((permissions ?? []).map(\.rawValue)))
                let user = try await client().updateUser(
                    developerId: developerId, email: email, developerAccountPermissions: permissions, expiration: expiration)
                output.user = user
                return try .rendered(
                    "Updated \(email) in \(account). \(accountChangeApplied)\n" + render(user: user).joined(separator: "\n"),
                    structured: output)
            default:
                try rejectUnused(arguments, action: action, allowed: ["developerId", "email", "confirm"])
                try requireConfirmation(
                    arguments, "confirm",
                    """
                    This removes \(email) from \(account): every account-wide permission and every app grant they hold \
                    is taken away at once. Inviting them again does not restore their app grants.
                    """)
                let outcome = try await deleteOutcome {
                    try await client().deleteUser(developerId: developerId, email: email)
                }
                output.deleteOutcome = outcome
                let text = deletionText(
                    outcome, confirmed: "Removed \(email) from \(account).", subject: "User \(email) of \(account)")
                return try .rendered("\(text) \(accountChangeApplied)", structured: output)
            }
        },

        ToolSpec(
            name: "play_manage_user_grant",
            description: """
                Give, change, or take away a user's permissions on one app. grant (grants.create) \
                gives an existing user of the developer account permissions on the app; update \
                (grants.patch) replaces that app's permission list; revoke (grants.delete) removes \
                all of their access to that app. Account-wide permissions are changed with \
                play_manage_user. CAN_MANAGE_PERMISSIONS is admin on the app. For a draft app, pass \
                its app id as packageName. \(accountAdminRequestOnly)
                """,
            arguments: [
                developerIdArgument,
                actionArgument(["grant", "update", "revoke"], "What to do."),
                emailArgument,
                .string(
                    "packageName",
                    "The app the permissions are for, e.g. com.example.app. Optional when the server has GOOGLE_PLAY_PACKAGE_NAME set."),
                .stringArray(
                    "appLevelPermissions",
                    "For grant and update: the complete list of permissions on this app, e.g. "
                        + "[\"CAN_VIEW_APP_QUALITY\",\"CAN_REPLY_TO_REVIEWS\"]. Update replaces the current list.",
                    allowedValues: grantableAppPermissionNames),
                accountConfirmArgument,
            ],
            isReadOnly: false,
            requires: [.accountAdmin]
        ) { arguments, client in
            let developerId = try developerId(arguments)
            let action = try requiredAction(arguments, ["grant", "update", "revoke"])
            let email = try accountEmail(arguments)
            let packageName = try grantApp(arguments)
            var output = ToolOutput.AccountWrite(
                developerId: developerId, resource: "grant", action: action, email: email, packageName: packageName)
            let account = "developer account \(developerId)"
            if action == "revoke" {
                try rejectUnused(arguments, action: action, allowed: ["developerId", "email", "confirm"])
                try requireConfirmation(
                    arguments, "confirm",
                    "This removes all access \(email) has to \(packageName) in \(account). Account-wide permissions are unchanged.")
                let outcome = try await deleteOutcome {
                    try await client().deleteGrant(developerId: developerId, email: email, packageName: packageName)
                }
                output.deleteOutcome = outcome
                let text = deletionText(
                    outcome, confirmed: "Removed the access of \(email) to \(packageName).",
                    subject: "The grant of \(email) on \(packageName)")
                return try .rendered("\(text) \(accountChangeApplied)", structured: output)
            }
            try rejectUnused(arguments, action: action, allowed: ["developerId", "email", "appLevelPermissions", "confirm"])
            guard let permissions = try appPermissions(arguments) else {
                throw GoogleAPIError.invalidConfiguration(
                    reason:
                        "Missing required argument 'appLevelPermissions' for \(action). To remove all access to the app, use action revoke."
                )
            }
            let names = permissions.map(\.rawValue)
            let admin = permissions.contains(.canManagePermissions) ? " This includes CAN_MANAGE_PERMISSIONS: admin on the app." : ""
            let change =
                action == "grant"
                ? "gives \(email) these permissions on \(packageName) in \(account): \(describe(names))"
                : "replaces the permissions \(email) has on \(packageName) in \(account) with \(describe(names))"
            try requireConfirmation(arguments, "confirm", "This \(change).\(admin)")
            let play = try client()
            let grant =
                action == "grant"
                ? try await play.createGrant(
                    developerId: developerId, email: email, packageName: packageName, appLevelPermissions: permissions)
                : try await play.updateGrant(
                    developerId: developerId, email: email, packageName: packageName, appLevelPermissions: permissions)
            output.grant = grant
            let saved = grant.appLevelPermissions ?? names
            return try .rendered(
                "\(action == "grant" ? "Granted" : "Updated") \(email) on \(packageName): \(describe(saved)). \(accountChangeApplied)",
                structured: output)
        },

        ToolSpec(
            name: "play_manage_app_signing",
            description: """
                Enroll an app in Play App Signing with a self-hosted Google Cloud KMS key \
                (appsigning.enrollApp), or rotate such an app's signing key to a new self-hosted key \
                (appsigning.rotateAppSigningKey). Google's warning: these are NOT for standard Play App \
                Signing. Standard enrollment with Google-generated or Google-managed keys cannot be \
                done through the API, and apps on Google-managed signing rotate their key in the Play \
                Console. They are only for organizations that must keep custody of the key in their own \
                Cloud KMS, whose key already grants Google Play's service account Decrypt and Sign. \
                enrollment existingApp enrolls an existing app; newApp changes the key of an app never \
                published to open testing or production and needs the key's certificatePath. Rotation \
                needs the new key's certificatePath, the lineagePath that apksigner rotate wrote, and a \
                keyRotationReason. An enrollment or rotation cannot be undone through this server. \(accountAdminRequestOnly)
                """,
            arguments: [
                packageArgument,
                actionArgument(["enrollApp", "rotateAppSigningKey"], "What to do."),
                .string(
                    "cryptoKeyVersionResource",
                    "The Cloud KMS key version, e.g. "
                        + "projects/example-project/locations/global/keyRings/signing/cryptoKeys/app/cryptoKeyVersions/1.",
                    required: true),
                .string(
                    "enrollment", "For enrollApp: existingApp or newApp (never published to open testing or production).",
                    allowedValues: ["existingApp", "newApp"]),
                .string(
                    "certificatePath",
                    "Absolute path to the KMS key's certificate in PEM format. Required for enrollment newApp and for rotation."),
                .string("uploadCertificatePath", "For enrollApp: absolute path to the upload key's certificate in PEM format, if any."),
                .string(
                    "lineagePath",
                    "For rotateAppSigningKey: absolute path to the signing certificate lineage (proof of rotation) from apksigner rotate."),
                .string(
                    "keyRotationReason", "For rotateAppSigningKey: why the key is rotated.",
                    allowedValues: GooglePlayKeyRotationReason.allCases.map(\.rawValue)),
                accountConfirmArgument,
            ],
            isReadOnly: false,
            requires: [.accountAdmin]
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(arguments, ["enrollApp", "rotateAppSigningKey"])
            let key = try GooglePlayClient.validatedKmsKeyVersion(try arguments.require("cryptoKeyVersionResource"))
            var output = ToolOutput.AppSigningWrite(packageName: packageName, action: action, cryptoKeyVersionResource: key)
            let kmsKey = GooglePlayCloudKmsKey(cryptoKeyVersionResource: key)
            let noUndo = "It cannot be undone through this server."
            if action == "enrollApp" {
                guard let enrollment = try arguments.choice("enrollment", from: ["existingApp", "newApp"]) else {
                    throw GoogleAPIError.invalidConfiguration(reason: "Missing required argument 'enrollment' (existingApp or newApp).")
                }
                let allowed: Set<String> =
                    enrollment == "newApp"
                    ? ["cryptoKeyVersionResource", "enrollment", "certificatePath", "uploadCertificatePath", "confirm"]
                    : ["cryptoKeyVersionResource", "enrollment", "uploadCertificatePath", "confirm"]
                try rejectUnused(arguments, action: "enrollApp with enrollment \(enrollment)", allowed: allowed)
                // Paths are checked as text and named in the refusal, but no file is touched until the
                // call is confirmed: a refusal must not reveal whether a file exists or how large it is.
                let uploadURL = try arguments.string("uploadCertificatePath").map(localFile)
                let certificateURL = enrollment == "newApp" ? try localFile(try arguments.require("certificatePath")) : nil
                try requireConfirmation(
                    arguments, "confirm",
                    """
                    This enrolls \(packageName) (\(enrollment)) in Play App Signing with the self-hosted Cloud KMS key \
                    \(key): Google then signs the app's releases with it. Use it only if the app must keep its signing \
                    key in your own Cloud KMS. \(noUndo)\(filesNote([("certificatePath", certificateURL), ("uploadCertificatePath", uploadURL)]))
                    """)
                let upload = try uploadURL.map { try GooglePlayClient.pemCertificate(at: $0) }
                var request = GooglePlayEnrollAppRequest(pemUploadCertificate: upload)
                if let certificateURL {
                    let certificate = try GooglePlayClient.pemCertificate(at: certificateURL)
                    request.enrollNewApp = .init(cloudKmsKeyAndCert: .init(cloudKmsKey: kmsKey, pemCertificate: certificate))
                } else {
                    request.enrollExistingApp = .init(cloudKmsKey: kmsKey)
                }
                let response = try await client().enrollAppSigning(packageName: packageName, request: request)
                output.signingCertificate = response.signingCertificate
                output.uploadCertificate = response.uploadCertificate
                var lines = ["Enrolled \(packageName) in Play App Signing with \(key). \(noUndo)"]
                lines.append("Signing certificate SHA-256: \(response.signingCertificate?.certificateHashSha256 ?? "not returned")")
                if let upload = response.uploadCertificate {
                    lines.append("Upload certificate SHA-256: \(upload.certificateHashSha256 ?? "not returned")")
                }
                return try .rendered(lines.joined(separator: "\n"), structured: output)
            }
            try rejectUnused(
                arguments, action: action,
                allowed: ["cryptoKeyVersionResource", "certificatePath", "lineagePath", "keyRotationReason", "confirm"])
            guard
                let rawReason = try arguments.choice(
                    "keyRotationReason", from: GooglePlayKeyRotationReason.allCases.map(\.rawValue)),
                let reason = GooglePlayKeyRotationReason(rawValue: rawReason)
            else {
                throw GoogleAPIError.invalidConfiguration(
                    reason:
                        "Missing required argument 'keyRotationReason' (\(GooglePlayKeyRotationReason.allCases.map(\.rawValue).joined(separator: ", ")))."
                )
            }
            let certificateURL = try localFile(try arguments.require("certificatePath"))
            let lineageURL = try localFile(try arguments.require("lineagePath"))
            try requireConfirmation(
                arguments, "confirm",
                """
                This rotates the app signing key of \(packageName) to the self-hosted Cloud KMS key \(key) \
                (\(rawReason)): Google signs new releases with it. It applies only to apps already enrolled with a \
                self-hosted Cloud KMS key. \(noUndo)\(filesNote([("certificatePath", certificateURL), ("lineagePath", lineageURL)]))
                """)
            let certificate = try GooglePlayClient.pemCertificate(at: certificateURL)
            let lineage = try GooglePlayClient.signingCertificateLineage(at: lineageURL)
            let request = GooglePlayRotateAppSigningKeyRequest(
                rotatedCloudKmsKey: .init(
                    cloudKmsKeyAndCert: .init(cloudKmsKey: kmsKey, pemCertificate: certificate), signingCertificateLineage: lineage),
                keyRotationReason: reason)
            let response = try await client().rotateAppSigningKey(packageName: packageName, request: request)
            output.rotatedKeyCertificate = response.rotatedKeyCertificate
            return try .rendered(
                """
                Rotated the app signing key of \(packageName) to \(key). \(noUndo)
                New key certificate SHA-256: \(response.rotatedKeyCertificate?.certificateHashSha256 ?? "not returned")
                """,
                structured: output)
        },
    ]

    // MARK: - Argument helpers

    /// The `email` argument, checked as an email address before it reaches a path.
    static func accountEmail(_ arguments: ToolArguments) throws -> String {
        let email = try arguments.require("email")
        guard GooglePlayClient.isPlausibleEmail(email) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "email '\(email)' is not an email address such as user@example.com.")
        }
        return email
    }

    /// The app a grant is for: a draft app's id (digits only), which Google takes in place of a
    /// package name, or else the package name from ``ToolArguments/packageName()``.
    static func grantApp(_ arguments: ToolArguments) throws -> String {
        if let explicit = arguments.string("packageName"), explicit.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) {
            return explicit
        }
        return try arguments.packageName()
    }

    /// Fails when a user tool, which acts on the whole developer account, is given a package name.
    static func refuseAccountPackageName(_ arguments: ToolArguments, tool: String) throws {
        guard arguments.string("packageName") == nil else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "\(tool) acts on the whole developer account and takes no packageName; use play_manage_user_grant for one app.")
        }
    }

    /// The `developerAccountPermissions` argument, each checked against Google's grantable values.
    static func developerPermissions(_ arguments: ToolArguments) throws -> [GooglePlayDeveloperAccountPermission]? {
        try permissions(arguments, "developerAccountPermissions", allowed: grantablePermissionNames) { raw in
            GooglePlayDeveloperAccountPermission(rawValue: raw).flatMap { $0.isDeprecated ? nil : $0 }
        }
    }

    /// The `appLevelPermissions` argument, each checked against Google's grantable values.
    static func appPermissions(_ arguments: ToolArguments) throws -> [GooglePlayAppLevelPermission]? {
        try permissions(arguments, "appLevelPermissions", allowed: grantableAppPermissionNames) { raw in
            GooglePlayAppLevelPermission(rawValue: raw).flatMap { $0.isDeprecated ? nil : $0 }
        }
    }

    private static func permissions<Permission: Equatable>(
        _ arguments: ToolArguments, _ key: String, allowed: [String], parse: (String) -> Permission?
    ) throws -> [Permission]? {
        guard let values = try arguments.stringList(key) else { return nil }
        var result: [Permission] = []
        for value in values {
            guard let permission = parse(value) else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "\(key) has '\(value)', which cannot be granted. Expected any of: \(allowed.joined(separator: ", ")).")
            }
            guard !result.contains(permission) else {
                throw GoogleAPIError.invalidConfiguration(reason: "\(key) lists '\(value)' more than once.")
            }
            result.append(permission)
        }
        return result
    }

    /// The `expirationTime` argument: an RFC 3339 time in the future, as Google requires.
    static func expirationTime(_ arguments: ToolArguments, now: Date = Date()) throws -> String? {
        guard let value = arguments.string("expirationTime") else { return nil }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = plain.date(from: value) ?? fractional.date(from: value) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "expirationTime '\(value)' must be an RFC 3339 time such as 2027-06-30T00:00:00Z.")
        }
        guard date > now else {
            throw GoogleAPIError.invalidConfiguration(reason: "expirationTime '\(value)' is not in the future; Google requires that.")
        }
        return value
    }

    /// The local files a confirmation refusal names, as the call gave them: ` It reads …`, or
    /// nothing when there are none. Built from the paths alone, so the refusal reads the same
    /// whether or not a file exists.
    static func filesNote(_ files: [(argument: String, url: URL?)]) -> String {
        let named = files.compactMap { file in file.url.map { "\(file.argument) \($0.path)" } }
        return named.isEmpty ? "" : " It reads \(named.joined(separator: " and ")) once confirmed."
    }

    /// `path` as a file URL, refused unless absolute.
    ///
    /// Touches nothing on the file system: the URL is built with `isDirectory: false`, since
    /// `URL(fileURLWithPath:)` alone checks whether the path is a directory.
    static func localFile(_ path: String) throws -> URL {
        guard path.hasPrefix("/") else {
            throw GoogleAPIError.invalidConfiguration(reason: "'\(path)' must be an absolute path.")
        }
        return URL(fileURLWithPath: path, isDirectory: false)
    }

    /// A permission list for a message: the names, or "none".
    static func describe(_ permissions: [String]) -> String {
        permissions.isEmpty ? "none" : "[\(permissions.joined(separator: ", "))]"
    }

    /// A warning when the account-wide list includes admin.
    static func adminWarning(_ permissions: [String]) -> String {
        permissions.contains(GooglePlayDeveloperAccountPermission.canManagePermissionsGlobal.rawValue)
            ? " This includes CAN_MANAGE_PERMISSIONS_GLOBAL: admin, able to manage every user of the account."
            : ""
    }
}
