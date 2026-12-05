import Foundation
import GoogleAuthKit
import GooglePlayKit
import GooglePlayMCPSDK

/// Write tools over orders, purchases, and external transactions.
///
/// These act on customers' purchases and money, and none can be undone, so they need a second
/// switch, ``Capability/purchaseWrites``, on top of the write switch: a server that only allows
/// release changes never advertises or serves them. Each call also needs `confirm: true`, but the
/// model fills that in itself, so it is a check against slips, not the safeguard. None is
/// edit-scoped, every request is a `POST` that is never retried, and each call addresses exactly
/// one order, purchase, or transaction.
extension PlayTools {

    /// Said in every purchase write result.
    static let purchaseAppliedImmediately = "Applied immediately: purchase changes are not edit-scoped and cannot be undone."

    /// Put in every purchase write tool's description.
    static let explicitRequestOnly = """
        Use only when the user explicitly asks for this action on an order or purchase they name; \
        never on your own initiative, and one order or purchase per call.
        """

    static let confirmArgument = ToolArgument.boolean(
        "confirm",
        "Must be true: set it only after the user has approved this exact action on this order or purchase. Refused without it.")

    static let etagArgument = ToolArgument.string(
        "etag",
        "The subscription's etag from play_get_subscription_purchase; Google then acts only if the subscription has not changed since.")

    static let purchaseWriteSpecs: [ToolSpec] = [
        ToolSpec(
            name: "play_manage_order",
            description: """
                Refund an order, or answer Google's refund review of a chargeback on it. refund \
                (orders.refund) returns the customer's money; with revoke true it also ends their access \
                at once, and for a subscription stops every future payment (a consumed in-app item must \
                be taken back by the app itself). Orders older than three years cannot be refunded. \
                reviewRefund (orders.reviewrefund) sends your refund preference and evidence of use for \
                a pending refund review. \(explicitRequestOnly) Read it with play_get_orders first.
                """,
            arguments: [
                packageArgument,
                actionArgument(["refund", "reviewRefund"], "What to do."),
                .string("orderId", "The order id, e.g. GPA.1234-5678-9012-34567.", required: true),
                .boolean("revoke", "For refund: also end the customer's access now (and future subscription payments)."),
                .string(
                    "body",
                    """
                    For reviewRefund: Google's OrdersReviewRefundRequest as a JSON object, e.g. \
                    {"refundPreference":"DECLINE","pendingRefundToken":"<from the refund review notification>",\
                    "sampleContentProvided":false,"consumptionPercentageMilliunits":45200}. refundPreference is \
                    DECLINE, APPROVE, or NEUTRAL.
                    """),
                confirmArgument,
            ],
            isReadOnly: false,
            requires: [.purchaseWrites]
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(arguments, ["refund", "reviewRefund"])
            let orderId = try arguments.require("orderId")
            let short = GooglePlayClient.abbreviatedIdentifier(orderId)
            let output = ToolOutput.PurchaseWrite(packageName: packageName, resource: "order", action: action, ids: ["orderId": orderId])
            if action == "refund" {
                try rejectUnused(arguments, action: action, allowed: ["orderId", "revoke", "confirm"])
                let revoke = try arguments.bool("revoke")
                let revoking = revoke == true ? " and ends their access to what they bought at once" : ""
                try requireConfirmation(
                    arguments, "confirm",
                    "This refunds order \(short) of \(packageName) to the customer\(revoking). It cannot be undone.")
                try await client().refundOrder(packageName: packageName, orderId: orderId, revoke: revoke)
                return try .rendered(
                    "Refunded order \(orderId) of \(packageName)\(revoke == true ? " and revoked access" : ""). "
                        + purchaseAppliedImmediately,
                    structured: output)
            }
            try rejectUnused(arguments, action: action, allowed: ["orderId", "body", "confirm"])
            let review = try refundReviewBody(arguments)
            let preference = review.json["refundPreference"]?.stringValue ?? "?"
            try requireConfirmation(
                arguments, "confirm",
                "This tells Google your refund preference (\(preference)) for the pending refund of order \(short) of \(packageName). "
                    + "It cannot be withdrawn.")
            try await client().reviewOrderRefund(packageName: packageName, orderId: orderId, review: review)
            return try .rendered(
                "Sent refund preference \(preference) for order \(orderId) of \(packageName). \(purchaseAppliedImmediately)",
                structured: output)
        },

        ToolSpec(
            name: "play_manage_product_purchase",
            description: """
                Acknowledge or consume a one-time product purchase. acknowledge \
                (purchases.products.acknowledge) confirms the customer received the item; Google refunds \
                a purchase not acknowledged within three days, and after this it no longer will. consume \
                (purchases.products.consume) marks the item used up so the customer can buy it again; \
                the purchase no longer counts as owned. \(explicitRequestOnly) Read it with \
                play_get_product_purchase first.
                """,
            arguments: [
                packageArgument,
                actionArgument(["acknowledge", "consume"], "What to do."),
                .string("productId", "The product id (SKU) the purchase is for, e.g. coins_100.", required: true),
                purchaseTokenArgument,
                .string("developerPayload", "For acknowledge: an optional payload to attach to the purchase."),
                confirmArgument,
            ],
            isReadOnly: false,
            requires: [.purchaseWrites]
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(arguments, ["acknowledge", "consume"])
            let productId = try arguments.require("productId")
            let token = try arguments.require("token")
            let short = GooglePlayClient.abbreviatedIdentifier(token)
            let output = ToolOutput.PurchaseWrite(
                packageName: packageName, resource: "productPurchase", action: action,
                ids: ["productId": productId, "token": short])
            let name = "the purchase of '\(productId)' (token \(short)) in \(packageName)"
            if action == "acknowledge" {
                try rejectUnused(arguments, action: action, allowed: ["productId", "token", "developerPayload", "confirm"])
                try requireConfirmation(
                    arguments, "confirm",
                    "This acknowledges \(name): Google will no longer refund it automatically. It cannot be undone.")
                try await client().acknowledgeProductPurchase(
                    packageName: packageName, productId: productId, token: token,
                    developerPayload: arguments.string("developerPayload"))
                return try .rendered("Acknowledged \(name). \(purchaseAppliedImmediately)", structured: output)
            }
            try rejectUnused(arguments, action: action, allowed: ["productId", "token", "confirm"])
            try requireConfirmation(
                arguments, "confirm",
                "This consumes \(name): it no longer counts as owned, and the customer can buy it again. It cannot be undone.")
            try await client().consumeProductPurchase(packageName: packageName, productId: productId, token: token)
            return try .rendered("Consumed \(name). \(purchaseAppliedImmediately)", structured: output)
        },

        ToolSpec(
            name: "play_manage_subscription_purchase",
            description: """
                Act on one customer's subscription. cancel (purchases.subscriptionsv2.cancel): \
                USER_REQUESTED_STOP_RENEWALS stops renewal and the customer keeps access until the paid \
                period ends; DEVELOPER_REQUESTED_STOP_PAYMENTS also stops remaining installment payments. \
                revoke (purchases.subscriptionsv2.revoke) ends access at once and refunds the latest \
                charge: refundType full, prorated (the unused time), or item (one add-on, named by \
                productId). defer (purchases.subscriptionsv2.defer) pushes the next renewal back by \
                deferDays, giving that time free; it needs the etag, and validateOnly true checks it \
                without changing anything. acknowledge (purchases.subscriptions.acknowledge, the only \
                acknowledgement method for subscriptions) confirms a new purchase, which Google \
                otherwise refunds after three days; it needs the subscription's productId. \
                \(explicitRequestOnly) Read it with play_get_subscription_purchase first.
                """,
            arguments: [
                packageArgument,
                actionArgument(["cancel", "revoke", "defer", "acknowledge"], "What to do."),
                purchaseTokenArgument,
                .string(
                    "cancellationType", "For cancel: how to cancel.",
                    allowedValues: GooglePlaySubscriptionCancellationType.allCases.map(\.rawValue)),
                .string("refundType", "For revoke: full, prorated, or item.", allowedValues: ["full", "prorated", "item"]),
                .string(
                    "productId",
                    "For acknowledge: the subscription product id (e.g. premium_monthly). For revoke with refundType item: the add-on to refund."
                ),
                .integer("deferDays", "For defer: how many days to push the next renewal back (1-365).", minimum: 1, maximum: 365),
                .boolean("validateOnly", "For defer: have Google check the deferral without applying it."),
                .string("developerPayload", "For acknowledge: an optional payload to attach to the purchase."),
                etagArgument,
                confirmArgument,
            ],
            isReadOnly: false,
            requires: [.purchaseWrites]
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(arguments, ["cancel", "revoke", "defer", "acknowledge"])
            let token = try arguments.require("token")
            let short = GooglePlayClient.abbreviatedIdentifier(token)
            let name = "subscription purchase \(short) of \(packageName)"
            var output = ToolOutput.PurchaseWrite(
                packageName: packageName, resource: "subscriptionPurchase", action: action, ids: ["token": short])
            let etag = arguments.string("etag")
            switch action {
            case "cancel":
                try rejectUnused(arguments, action: action, allowed: ["token", "cancellationType", "etag", "confirm"])
                guard
                    let raw = try arguments.choice(
                        "cancellationType", from: GooglePlaySubscriptionCancellationType.allCases.map(\.rawValue)),
                    let type = GooglePlaySubscriptionCancellationType(rawValue: raw)
                else {
                    throw GoogleAPIError.invalidConfiguration(
                        reason:
                            "Missing required argument 'cancellationType' (USER_REQUESTED_STOP_RENEWALS or DEVELOPER_REQUESTED_STOP_PAYMENTS)."
                    )
                }
                let effect =
                    type == .userRequestedStopRenewals
                    ? "stops its renewal; the customer keeps access until the paid period ends"
                    : "stops its renewal and every remaining payment"
                try requireConfirmation(arguments, "confirm", "This cancels \(name): it \(effect). It cannot be undone.")
                try await client().cancelSubscriptionPurchase(
                    packageName: packageName, token: token, cancellationType: type, etag: etag)
                return try .rendered("Canceled \(name) (\(raw)). \(purchaseAppliedImmediately)", structured: output)
            case "revoke":
                try rejectUnused(arguments, action: action, allowed: ["token", "refundType", "productId", "etag", "confirm"])
                guard let refundType = try arguments.choice("refundType", from: ["full", "prorated", "item"]) else {
                    throw GoogleAPIError.invalidConfiguration(reason: "Missing required argument 'refundType' (full, prorated, or item).")
                }
                let refund: GooglePlayRevocationRefund
                switch refundType {
                case "full":
                    refund = .full
                case "prorated":
                    refund = .prorated
                default:
                    refund = .item(productId: try arguments.require("productId"))
                }
                if refundType != "item", arguments.string("productId") != nil {
                    throw GoogleAPIError.invalidConfiguration(reason: "productId is only for refundType item; remove it.")
                }
                let item = arguments.string("productId").map { " of add-on '\($0)'" } ?? ""
                try requireConfirmation(
                    arguments, "confirm",
                    "This revokes \(name): the customer loses access at once and gets a \(refundType) refund\(item). It cannot be undone.")
                try await client().revokeSubscriptionPurchase(packageName: packageName, token: token, refund: refund, etag: etag)
                if let productId = arguments.string("productId") { output = output.adding(id: "productId", productId) }
                return try .rendered(
                    "Revoked \(name) with a \(refundType) refund\(item). \(purchaseAppliedImmediately)", structured: output)
            case "defer":
                try rejectUnused(arguments, action: action, allowed: ["token", "deferDays", "validateOnly", "etag", "confirm"])
                let days = try arguments.boundedInt("deferDays", default: 0, in: 0...365)
                guard days > 0 else {
                    throw GoogleAPIError.invalidConfiguration(reason: "Missing required argument 'deferDays' (1-365).")
                }
                guard let etag else {
                    throw GoogleAPIError.invalidConfiguration(
                        reason: "Missing required argument 'etag': read it with play_get_subscription_purchase.")
                }
                let validateOnly = try arguments.bool("validateOnly") == true
                if !validateOnly {
                    try requireConfirmation(
                        arguments, "confirm",
                        "This defers the next renewal of \(name) by \(days) days, giving the customer that time free. It cannot be undone.")
                }
                let deferral = try await client().deferSubscriptionPurchase(
                    packageName: packageName, token: token, duration: .seconds(days * 86_400), etag: etag,
                    validateOnly: validateOnly ? true : nil)
                output.deferral = deferral
                output.applied = !validateOnly
                let expiries = (deferral.itemExpiryTimeDetails ?? []).map { "\($0.productId ?? "?") until \($0.expiryTime ?? "?")" }
                let summary = expiries.isEmpty ? "" : " New expiry: \(expiries.joined(separator: ", "))."
                return try .rendered(
                    validateOnly
                        ? "Google accepted a \(days)-day deferral of \(name) as valid; nothing was changed.\(summary)"
                        : "Deferred \(name) by \(days) days.\(summary) \(purchaseAppliedImmediately)",
                    structured: output)
            default:
                try rejectUnused(arguments, action: action, allowed: ["token", "productId", "developerPayload", "confirm"])
                let productId = try arguments.require("productId")
                try requireConfirmation(
                    arguments, "confirm",
                    "This acknowledges \(name) for '\(productId)': Google will no longer refund it automatically. It cannot be undone.")
                try await client().acknowledgeSubscriptionPurchase(
                    packageName: packageName, subscriptionId: productId, token: token,
                    developerPayload: arguments.string("developerPayload"))
                return try .rendered(
                    "Acknowledged \(name) for \(productId). \(purchaseAppliedImmediately)",
                    structured: output.adding(id: "productId", productId))
            }
        },

        ToolSpec(
            name: "play_manage_subscriber_plan",
            description: """
                Change what one customer's subscription moves to or is offered. schedulePlanTransition \
                (purchases.subscriptionsv2.scheduleplantransition) moves one item (productId) to a new \
                plan at the first renewal on or after earliestTransitionEffectiveTime; transitionMode \
                definite cannot be canceled later, tentative can. cancelPlanTransition \
                (purchases.subscriptionsv2.cancelplantransition) cancels one in progress. \
                activateOfferTargeting and deactivateOfferTargeting \
                (purchases.subscriptionsv2.activateoffertargeting / deactivateoffertargeting) make a \
                developer-targeted offer (offerId) available to this customer, or withdraw it. \
                \(explicitRequestOnly) Read it with play_get_subscription_purchase first.
                """,
            arguments: [
                packageArgument,
                actionArgument(
                    ["schedulePlanTransition", "cancelPlanTransition", "activateOfferTargeting", "deactivateOfferTargeting"],
                    "What to do."),
                purchaseTokenArgument,
                .string("productId", "For plan transitions: the subscription item to change, e.g. premium_monthly."),
                .string("earliestTransitionEffectiveTime", "For schedulePlanTransition: RFC 3339 time, e.g. 2026-12-01T00:00:00Z."),
                .string(
                    "transitionMode", "For schedulePlanTransition: definite or tentative. Omit for Google's default.",
                    allowedValues: GooglePlayPlanTransitionMode.allCases.map(\.rawValue)),
                .string("offerId", "For offer targeting: the developer-created offer id, e.g. winback-50."),
                etagArgument,
                confirmArgument,
            ],
            isReadOnly: false,
            requires: [.purchaseWrites]
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(
                arguments, ["schedulePlanTransition", "cancelPlanTransition", "activateOfferTargeting", "deactivateOfferTargeting"])
            let token = try arguments.require("token")
            let short = GooglePlayClient.abbreviatedIdentifier(token)
            let name = "subscription purchase \(short) of \(packageName)"
            var output = ToolOutput.PurchaseWrite(
                packageName: packageName, resource: "subscriptionPurchase", action: action, ids: ["token": short])
            switch action {
            case "schedulePlanTransition":
                try rejectUnused(
                    arguments, action: action,
                    allowed: ["token", "productId", "earliestTransitionEffectiveTime", "transitionMode", "etag", "confirm"])
                let productId = try arguments.require("productId")
                let time = try arguments.require("earliestTransitionEffectiveTime")
                guard rfc3339Date(time) != nil else {
                    throw GoogleAPIError.invalidConfiguration(
                        reason: "earliestTransitionEffectiveTime must be an RFC 3339 time such as 2026-12-01T00:00:00Z.")
                }
                let mode = try arguments.choice("transitionMode", from: GooglePlayPlanTransitionMode.allCases.map(\.rawValue))
                    .flatMap(GooglePlayPlanTransitionMode.init(rawValue:))
                let lock = mode == .definite ? " It cannot be canceled afterwards." : ""
                try requireConfirmation(
                    arguments, "confirm",
                    "This schedules a plan transition of item '\(productId)' of \(name) from \(time).\(lock)")
                let transition = try await client().schedulePlanTransition(
                    packageName: packageName, token: token, productId: productId, earliestTransitionEffectiveTime: time,
                    mode: mode, etag: arguments.string("etag"))
                output.planTransition = transition
                let target = [transition?.productId, transition?.basePlanId, transition?.offerId].compactMap { $0 }
                let state = transition?.transitionState.map { ", state \($0)" } ?? ""
                return try .rendered(
                    "Scheduled a plan transition of \(productId) in \(name)"
                        + (target.isEmpty ? "" : " to \(target.joined(separator: "/"))") + "\(state). \(purchaseAppliedImmediately)",
                    structured: output.adding(id: "productId", productId))
            case "cancelPlanTransition":
                try rejectUnused(arguments, action: action, allowed: ["token", "productId", "etag", "confirm"])
                let productId = try arguments.require("productId")
                try requireConfirmation(
                    arguments, "confirm", "This cancels the plan transition in progress for item '\(productId)' of \(name).")
                try await client().cancelPlanTransition(
                    packageName: packageName, token: token, productId: productId, etag: arguments.string("etag"))
                return try .rendered(
                    "Canceled the plan transition of \(productId) in \(name). \(purchaseAppliedImmediately)",
                    structured: output.adding(id: "productId", productId))
            default:
                try rejectUnused(arguments, action: action, allowed: ["token", "offerId", "confirm"])
                let offerId = try arguments.require("offerId")
                let activate = action == "activateOfferTargeting"
                try requireConfirmation(
                    arguments, "confirm",
                    activate
                        ? "This makes offer '\(offerId)' available to the customer of \(name)."
                        : "This withdraws offer '\(offerId)' from the customer of \(name).")
                let play = try client()
                if activate {
                    try await play.activateOfferTargeting(packageName: packageName, token: token, offerId: offerId)
                } else {
                    try await play.deactivateOfferTargeting(packageName: packageName, token: token, offerId: offerId)
                }
                return try .rendered(
                    "\(activate ? "Targeted" : "Withdrew") offer \(offerId) \(activate ? "at" : "from") \(name). "
                        + purchaseAppliedImmediately,
                    structured: output.adding(id: "offerId", offerId))
            }
        },

        ToolSpec(
            name: "play_manage_external_transaction",
            description: """
                Report or refund a transaction made through an alternative billing system. create \
                (externaltransactions.createexternaltransaction) reports a new transaction to Google, \
                which bills its service fee on it; the id must be new. refund \
                (externaltransactions.refundexternaltransaction) records a full or partial refund the \
                customer received. \(explicitRequestOnly)
                """,
            arguments: [
                packageArgument,
                actionArgument(["create", "refund"], "What to do."),
                .string(
                    "externalTransactionId", "1-63 characters from a-z, A-Z, 0-9, _ and -, unique in the app, e.g. txn-0001.",
                    required: true),
                .string(
                    "body",
                    """
                    For create: Google's ExternalTransaction as a JSON object, e.g. \
                    {"originalPreTaxAmount":{"priceMicros":"9990000","currency":"USD"},\
                    "originalTaxAmount":{"priceMicros":"800000","currency":"USD"},"transactionTime":"2026-11-01T10:00:00Z",\
                    "userTaxAddress":{"regionCode":"US"},"oneTimeTransaction":{"externalTransactionToken":"<from the app>"}}. \
                    Use recurringTransaction instead of oneTimeTransaction for a subscription payment.
                    """),
                .string("refundTime", "For refund: when the customer was refunded, RFC 3339, e.g. 2026-11-05T00:00:00Z."),
                .string("refundType", "For refund: full (what remains) or partial.", allowedValues: ["full", "partial"]),
                .string("refundId", "For a partial refund: an id unique among this transaction's refunds, e.g. refund-1."),
                .string("refundAmount", "For a partial refund: the pre-tax amount refunded, e.g. 1.99."),
                .string("currency", "For a partial refund: the ISO 4217 currency of refundAmount, e.g. USD."),
                confirmArgument,
            ],
            isReadOnly: false,
            requires: [.purchaseWrites]
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let action = try requiredAction(arguments, ["create", "refund"])
            let transactionId = try arguments.require("externalTransactionId")
            var output = ToolOutput.PurchaseWrite(
                packageName: packageName, resource: "externalTransaction", action: action,
                ids: ["externalTransactionId": transactionId])
            let name = "external transaction \(GooglePlayClient.abbreviatedIdentifier(transactionId)) of \(packageName)"
            let saved: GooglePlayExternalTransaction
            if action == "create" {
                try rejectUnused(arguments, action: action, allowed: ["externalTransactionId", "body", "confirm"])
                let transaction = try externalTransactionBody(arguments, packageName: packageName, id: transactionId)
                try requireConfirmation(
                    arguments, "confirm",
                    "This reports \(name) to Google, which bills its service fee on it. It cannot be withdrawn, only refunded.")
                saved = try await client().createExternalTransaction(
                    packageName: packageName, externalTransactionId: transactionId, transaction: transaction)
            } else {
                try rejectUnused(
                    arguments, action: action,
                    allowed: ["externalTransactionId", "refundTime", "refundType", "refundId", "refundAmount", "currency", "confirm"])
                let refundTime = try arguments.require("refundTime")
                guard rfc3339Date(refundTime) != nil else {
                    throw GoogleAPIError.invalidConfiguration(reason: "refundTime must be an RFC 3339 time such as 2026-11-05T00:00:00Z.")
                }
                let refund = try externalRefund(arguments)
                let what: String
                switch refund {
                case .full: what = "a full refund"
                case .partial(_, let amount): what = "a partial refund of \(amount.display)"
                }
                try requireConfirmation(arguments, "confirm", "This records \(what) of \(name). It cannot be undone.")
                saved = try await client().refundExternalTransaction(
                    packageName: packageName, externalTransactionId: transactionId, refundTime: refundTime, refund: refund)
            }
            let transaction = ToolOutput.ExternalTransaction(packageName: packageName, saved)
            output.externalTransaction = transaction
            return try .rendered(
                "\(action == "create" ? "Reported" : "Refunded") external transaction \(transactionId) for \(packageName). "
                    + "\(purchaseAppliedImmediately)\n" + render(externalTransaction: transaction),
                structured: output)
        },
    ]

    // MARK: - Body helpers

    /// The `body` of a refund review, checked against Google's `OrdersReviewRefundRequest`.
    static func refundReviewBody(_ arguments: ToolArguments) throws -> GooglePlayOrderRefundReview {
        let body = try GooglePlayJSON.object(parsing: try arguments.require("body"), name: "body")
        let known: Set<String> = [
            "refundPreference", "pendingRefundToken", "sampleContentProvided", "consumptionPercentageMilliunits",
            "consumptionUsageEvents",
        ]
        let unknown = Set(body.keys).subtracting(known)
        guard unknown.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(reason: "body has unknown field(s) \(unknown.sorted().joined(separator: ", ")).")
        }
        guard let preference = body["refundPreference"]?.stringValue,
            GooglePlayOrderRefundReview.refundPreferences.contains(preference)
        else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "body.refundPreference must be one of \(GooglePlayOrderRefundReview.refundPreferences.joined(separator: ", ")).")
        }
        guard let token = body["pendingRefundToken"]?.stringValue, !token.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "body.pendingRefundToken is required: the token from the pending refund review notification.")
        }
        guard body["sampleContentProvided"]?.boolValue != nil else {
            throw GoogleAPIError.invalidConfiguration(reason: "body.sampleContentProvided must be true or false.")
        }
        if let value = body["consumptionPercentageMilliunits"] {
            guard let number = value.numberValue, number.rounded() == number, (0...100_000).contains(number) else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "body.consumptionPercentageMilliunits must be a whole number from 0 to 100000 (45200 is 45.2%).")
            }
        }
        if let value = body["consumptionUsageEvents"] {
            guard let events = value.arrayValue, events.count <= 1_000, events.allSatisfy({ $0.objectValue != nil }) else {
                throw GoogleAPIError.invalidConfiguration(reason: "body.consumptionUsageEvents must be a list of at most 1000 objects.")
            }
        }
        return GooglePlayOrderRefundReview(json: body)
    }

    /// The `body` of a new external transaction, with Google's required fields present and any
    /// identifier it repeats matching the arguments.
    static func externalTransactionBody(
        _ arguments: ToolArguments, packageName: String, id: String
    ) throws -> GooglePlayExternalTransaction {
        let body = try GooglePlayJSON.object(parsing: try arguments.require("body"), name: "body")
        for (key, expected) in [("externalTransactionId", id), ("packageName", packageName)] {
            if let value = body[key], value != .null, value.stringValue != expected {
                throw GoogleAPIError.invalidConfiguration(reason: "body.\(key) must match the \(key) argument, or be left out.")
            }
        }
        let missing = ["originalPreTaxAmount", "originalTaxAmount", "transactionTime", "userTaxAddress"].filter { body[$0] == nil }
        guard missing.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(reason: "body is missing required field(s) \(missing.joined(separator: ", ")).")
        }
        guard (body["oneTimeTransaction"] == nil) != (body["recurringTransaction"] == nil) else {
            throw GoogleAPIError.invalidConfiguration(reason: "body needs exactly one of oneTimeTransaction and recurringTransaction.")
        }
        guard let time = body["transactionTime"]?.stringValue, rfc3339Date(time) != nil else {
            throw GoogleAPIError.invalidConfiguration(reason: "body.transactionTime must be an RFC 3339 time such as 2026-11-01T10:00:00Z.")
        }
        return GooglePlayExternalTransaction(json: body)
    }

    /// The refund the `refundType`, `refundId`, `refundAmount`, and `currency` arguments describe.
    static func externalRefund(_ arguments: ToolArguments) throws -> GooglePlayExternalTransactionRefund {
        guard let type = try arguments.choice("refundType", from: ["full", "partial"]) else {
            throw GoogleAPIError.invalidConfiguration(reason: "Missing required argument 'refundType' (full or partial).")
        }
        if type == "full" {
            let extra = ["refundId", "refundAmount", "currency"].filter { arguments.string($0) != nil }
            guard extra.isEmpty else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "A full refund does not take \(extra.joined(separator: ", ")); remove it.")
            }
            return .full
        }
        let refundId = try arguments.require("refundId")
        let money = try GooglePlayMoney.parse(
            amount: try arguments.require("refundAmount"), currencyCode: try arguments.require("currency"))
        let nanos = money.nanos ?? 0
        guard nanos % 1_000 == 0, let units = Int64(money.units ?? "0") else {
            throw GoogleAPIError.invalidConfiguration(reason: "refundAmount can have at most six decimal places.")
        }
        // Both steps report overflow instead of trapping: the amount is the caller's text, and one
        // just under Int64.max micros would otherwise crash the server on the addition.
        let (wholeMicros, multiplyOverflow) = units.multipliedReportingOverflow(by: 1_000_000)
        let (micros, addOverflow) = wholeMicros.addingReportingOverflow(Int64(nanos / 1_000))
        guard !multiplyOverflow, !addOverflow else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "refundAmount '\(money.decimal)' is too large to send as micros of a unit.")
        }
        guard micros > 0 else {
            throw GoogleAPIError.invalidConfiguration(reason: "refundAmount must be greater than zero.")
        }
        return .partial(
            refundId: refundId,
            preTaxAmount: GooglePlayLegacyPrice(priceMicros: String(micros), currency: money.currencyCode))
    }
}

extension ToolOutput.PurchaseWrite {
    /// A copy with one more identifier.
    func adding(id key: String, _ value: String) -> Self {
        var copy = self
        copy.ids[key] = value
        return copy
    }
}
