import Foundation
import GoogleAuthKit
import GooglePlayKit
import GooglePlayMCPSDK

/// Read tools over a developer account's users and their permissions.
extension PlayTools {

    /// The default page size of `play_list_users`.
    static let defaultUsersPageSize = 100

    /// The largest page `play_list_users` asks Google for.
    static let maxUsersPageSize = 1_000

    /// The most per-app grants the text of `play_list_users` shows for one user; the rest are
    /// counted, and `structuredContent` has them all.
    static let maxGrantsShownPerUser = 20

    static let developerIdArgument = ToolArgument.string(
        "developerId",
        "The developer account id: the number after /developers/ in a Play Console URL, e.g. 1234567890123456789.",
        required: true)

    /// The `developerId` argument, which must be digits only.
    static func developerId(_ arguments: ToolArguments) throws -> String {
        let value = try arguments.require("developerId")
        guard value.count <= 30, value.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "developerId '\(value)' must be the account's numeric id, e.g. 1234567890123456789 (from a Play Console URL).")
        }
        return value
    }

    static let accountReadSpecs: [ToolSpec] = [
        ToolSpec(
            name: "play_list_users",
            description: """
                List the people and service accounts with access to a developer account \
                (users.list): email address, access state (invited, invitation expired, access \
                granted, access expired), when access expires, account-wide permissions, and \
                permissions on each app. A user marked partial holds permissions this server's \
                service account cannot see or manage, or is the account owner, and cannot be fully \
                managed through the API. Returns the team's email addresses; pages with pageToken.
                """,
            arguments: [
                developerIdArgument,
                .integer(
                    "pageSize", "How many users per page (1-\(maxUsersPageSize), default \(defaultUsersPageSize)).",
                    minimum: 1, maximum: maxUsersPageSize),
                .string("pageToken", "nextPageToken from a previous call, for the next page."),
            ],
            isReadOnly: true
        ) { arguments, client in
            let developerId = try developerId(arguments)
            let pageSize = try arguments.boundedInt("pageSize", default: defaultUsersPageSize, in: 1...maxUsersPageSize)
            let page = try await client().listUsers(
                developerId: developerId, pageSize: pageSize, pageToken: arguments.string("pageToken"))
            let output = ToolOutput.Users(developerId: developerId, users: page.items, nextPageToken: page.nextPageToken)
            return try .rendered(render(users: output), structured: output)
        }
    ]

    static func render(users output: ToolOutput.Users) -> String {
        guard !output.users.isEmpty else {
            return "No users returned for developer account \(output.developerId)."
        }
        var lines = ["Users of developer account \(output.developerId) (\(output.users.count) on this page):"]
        for user in output.users {
            lines.append(contentsOf: render(user: user))
        }
        if let token = output.nextPageToken {
            lines.append("More users: pass pageToken \(token).")
        }
        return lines.joined(separator: "\n")
    }

    static func render(user: GooglePlayUser) -> [String] {
        var header = "- \(user.email ?? user.name ?? "?")  \(user.accessState ?? "ACCESS_STATE_UNSPECIFIED")"
        if let expiry = user.expirationTime { header += "  expires \(expiry)" }
        if user.partial == true { header += "  (partial: not fully manageable through the API)" }
        var lines = [header]
        let account = user.developerAccountPermissions ?? []
        lines.append("    account-wide: \(account.isEmpty ? "none" : account.joined(separator: ", "))")
        let grants = user.grants ?? []
        for grant in grants.prefix(maxGrantsShownPerUser) {
            let app = grant.packageName.flatMap { $0.isEmpty ? nil : $0 } ?? grant.name.map { "draft app \($0)" } ?? "?"
            let permissions = grant.appLevelPermissions ?? []
            lines.append("    \(app): \(permissions.isEmpty ? "none" : permissions.joined(separator: ", "))")
        }
        if grants.count > maxGrantsShownPerUser {
            lines.append("    +\(grants.count - maxGrantsShownPerUser) more apps (all in structuredContent)")
        }
        return lines
    }
}
