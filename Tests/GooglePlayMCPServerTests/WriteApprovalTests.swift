import MCP
import Testing

@testable import GooglePlayMCPServer

/// What a person sees before approving a write. The model picks the arguments, so the prompt has to
/// show every one that decides what the write does, or say that it is not showing it.
@Suite("Write approval prompt")
struct WriteApprovalTests {
    private func prompt(
        _ tool: String, _ arguments: [String: Value], defaultPackage: String? = nil
    ) throws -> String {
        let spec = try #require(PlayTools.writeSpecs.first { $0.name == tool })
        return WriteApproval.message(for: spec, arguments: arguments, defaultPackage: defaultPackage)
    }

    @Test("a promotion names both tracks, the version codes, and the status")
    func promotion() throws {
        let text = try prompt(
            "play_promote_release",
            [
                "packageName": "com.example.app", "fromTrack": "beta", "toTrack": "production",
                "versionCodes": ["412", "413"], "status": "inProgress", "userFraction": 0.1,
            ])
        for line in [
            #"fromTrack = "beta""#, #"toTrack = "production""#, #"versionCodes = ["412","413"]"#,
            #"status = "inProgress""#, "userFraction = 0.1",
        ] {
            #expect(text.split(separator: "\n").contains { $0 == line }, "missing \(line)")
        }
    }

    @Test("a release that leaves its status out says that it goes to every user")
    func defaultStatus() throws {
        let promotion = try prompt(
            "play_promote_release", ["packageName": "com.example.app", "fromTrack": "beta", "toTrack": "production"])
        #expect(promotion.contains("status is not set: completed, which releases to every user"))
        #expect(promotion.contains("versionCodes is not set: "))

        let upload = try prompt(
            "play_upload_and_release", ["packageName": "com.example.app", "track": "production", "aabPath": "/tmp/app.aab"])
        #expect(upload.contains("status is not set: completed, which releases to every user"))
        #expect(upload.contains(#"aabPath = "/tmp/app.aab""#))

        // Without a track the APK is only registered, so no status applies.
        let registered = try prompt("play_add_externally_hosted_apk", ["packageName": "com.example.app", "body": "{}"])
        #expect(!registered.contains("status"))
    }

    @Test("a user change names the person and the permissions, however many there are")
    func userPermissions() throws {
        let permissions = PlayTools.grantablePermissionNames
        let text = try prompt(
            "play_manage_user",
            [
                "developerId": "1234567890", "action": "invite", "email": "user@example.com",
                "developerAccountPermissions": .array(permissions.map { .string($0) }), "confirm": true,
            ])
        #expect(text.contains(#"email = "user@example.com""#))
        #expect(permissions.allSatisfy { text.contains($0) })
    }

    @Test("a default package is shown even beside a developer id")
    func defaultPackage() throws {
        let grant = try prompt(
            "play_manage_user_grant", ["developerId": "1234567890", "action": "revoke", "email": "user@example.com"],
            defaultPackage: "com.example.app")
        #expect(grant.contains(#"packageName = "com.example.app" (server default)"#))
        // play_manage_user acts on the account and takes no package.
        let user = try prompt(
            "play_manage_user", ["developerId": "1234567890", "action": "remove", "email": "user@example.com"],
            defaultPackage: "com.example.app")
        #expect(!user.contains("com.example.app"))
    }

    @Test("purchase identifiers are abbreviated, and what decides the refund is shown")
    func purchases() throws {
        let refund = try prompt(
            "play_manage_order",
            ["packageName": "com.example.app", "action": "refund", "orderId": "GPA.1234-5678-9012-34567", "revoke": true])
        #expect(refund.contains(#"orderId = "GPA.12…""#))
        #expect(!refund.contains("5678"))
        #expect(refund.contains("revoke = true"))

        let review = try prompt(
            "play_manage_order",
            [
                "packageName": "com.example.app", "action": "reviewRefund", "orderId": "GPA.1234-5678-9012-34567",
                "body": #"{"refundPreference":"APPROVE","pendingRefundToken":"secret-refund-token"}"#,
            ])
        #expect(review.contains("APPROVE"))
        #expect(!review.contains("secret-refund-token"))

        let transaction = try prompt(
            "play_manage_external_transaction",
            [
                "packageName": "com.example.app", "action": "create", "externalTransactionId": "transaction-0001",
                "body": .string(
                    #"{"originalPreTaxAmount":{"priceMicros":"990000","currency":"USD"},"#
                        + #""oneTimeTransaction":{"externalTransactionToken":"secret-transaction-token"}}"#),
            ])
        #expect(transaction.contains("990000"))
        #expect(!transaction.contains("transaction-0001") && !transaction.contains("secret-transaction-token"))

        let purchase = try prompt(
            "play_manage_product_purchase",
            [
                "packageName": "com.example.app", "action": "acknowledge", "productId": "coins",
                "token": "secret-purchase-token", "developerPayload": "private note",
            ])
        #expect(purchase.contains(#"productId = "coins""#))
        #expect(!purchase.contains("secret-purchase-token") && !purchase.contains("private note"))
        #expect(purchase.contains("developerPayload"))
        // A body that does not parse cannot be checked for identifiers, so it is not shown.
        let broken = try prompt("play_manage_order", ["action": "reviewRefund", "body": "{secret-refund-token"])
        #expect(broken.contains("body") && !broken.contains("secret-refund-token"))
    }

    @Test("a long value is cut with a notice instead of being left out")
    func longValue() throws {
        let text = try prompt(
            "play_reply_to_review",
            ["packageName": "com.example.app", "reviewId": "r1", "replyText": .string(String(repeating: "x", count: 5_000))])
        #expect(text.contains("replyText = \"xxx"))
        #expect(text.contains("5002 characters"))
        #expect(text.count < 3_000)
    }

    @Test("a value cannot add a line of its own to the prompt")
    func forgedLine() throws {
        let text = try prompt(
            "play_reply_to_review",
            ["packageName": "com.example.app", "reviewId": "r1", "replyText": "Thanks\ntrack = \"internal\"\u{2028}status\u{202E}x"])
        #expect(!text.contains("\ntrack"))
        #expect(!text.contains("\u{2028}") && !text.contains("\u{202E}"))
    }

    @Test("an argument the tool does not take is named, so a typo is not approved unseen")
    func unknownArgument() throws {
        let text = try prompt(
            "play_promote_release",
            ["packageName": "com.example.app", "fromTrack": "beta", "toTrack": "production", "userFracton": 0.1])
        #expect(text.contains(#""userFracton" is not an argument of this tool"#))
    }

    @Test("every argument of every write tool is accounted for in its prompt")
    func everyArgument() throws {
        for spec in PlayTools.writeSpecs {
            let arguments = Dictionary(uniqueKeysWithValues: spec.arguments.map { ($0.name, Value.string("value")) })
            let text = WriteApproval.message(for: spec, arguments: arguments, defaultPackage: nil)
            for argument in spec.arguments {
                #expect(text.contains("\n\(argument.name) "), "\(spec.name) hides \(argument.name)")
            }
        }
    }
}
