import Foundation
import GoogleAuthKit
import GooglePlayKit
import GooglePlayMCPSDK

/// Read tools over orders, purchases, voided purchases, and external transactions. None is
/// edit-scoped. Their results hold customer purchase data, so each returns only what was asked
/// for, the text shortens purchase tokens, and the structured payloads leave personal fields out
/// (see ``ToolOutput/Orders``).
extension PlayTools {

    /// The most orders one `play_get_orders` call reads, to keep a result a reasonable size.
    static let maxOrdersPerCall = 100

    /// The default page size of `play_list_voided_purchases`.
    static let defaultVoidedPurchases = 100

    static let purchaseTokenArgument = ToolArgument.string(
        "token", "The purchase token, as the app received it from Google Play Billing.", required: true)

    static let purchaseReadSpecs: [ToolSpec] = [
        ToolSpec(
            name: "play_get_orders",
            description: """
                Look up orders by order id (such as GPA.1234-5678-9012-34567): state (processed, \
                refunded, partially refunded, canceled), when it was placed, what was bought (product, \
                base plan, offer, quantity), the price paid, tax, developer revenue, buyer country, and \
                refund and cancellation history. Read only the orders the user asks about. Google fails \
                the whole call when any id is unknown or belongs to another app.
                """,
            arguments: [
                packageArgument,
                .stringArray(
                    "orderIds", "One to \(maxOrdersPerCall) distinct order ids, e.g. [\"GPA.1234-5678-9012-34567\"].",
                    required: true),
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            guard let orderIds = try arguments.stringList("orderIds") else {
                throw GoogleAPIError.invalidConfiguration(reason: "Missing required argument 'orderIds'.")
            }
            guard orderIds.count <= maxOrdersPerCall else {
                throw GoogleAPIError.invalidConfiguration(
                    reason: "orderIds has \(orderIds.count) ids; pass at most \(maxOrdersPerCall) per call.")
            }
            let play = try client()
            let orders =
                orderIds.count == 1
                ? [try await play.getOrder(packageName: packageName, orderId: orderIds[0])]
                : try await play.getOrders(packageName: packageName, orderIds: orderIds)
            let outputs = orders.map(ToolOutput.Order.init)
            return try .rendered(
                render(orders: outputs, packageName: packageName),
                structured: ToolOutput.Orders(packageName: packageName, orders: outputs))
        },

        ToolSpec(
            name: "play_get_product_purchase",
            description: """
                Look up a one-time product purchase by purchase token: purchase state (purchased, \
                pending, cancelled), acknowledgement, consumption, products and quantities, refundable \
                quantity, order id, completion time, billing region, and whether it is a test purchase. \
                Uses Google's current method (api v2) by default; api v1 (Google's older method, needs \
                productId) is only worth it to tell a promo-code or rewarded purchase from a paid one.
                """,
            arguments: [
                packageArgument,
                purchaseTokenArgument,
                .string("api", "v2 (default) or v1.", allowedValues: ["v2", "v1"]),
                .string("productId", "For api v1 only: the product id (SKU), e.g. coins_100."),
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let token = try arguments.require("token")
            let api = try arguments.choice("api", from: ["v2", "v1"]) ?? "v2"
            if api == "v2" {
                guard try arguments.string("productId") == nil else {
                    throw GoogleAPIError.invalidConfiguration(
                        reason: "productId is only for api v1; the v2 lookup needs the token alone.")
                }
                let purchase = try await client().getProductPurchaseV2(packageName: packageName, token: token)
                let output = ToolOutput.ProductPurchase(
                    packageName: packageName, api: "productsv2", orderId: purchase.orderId,
                    purchaseState: purchase.purchaseState, acknowledgementState: purchase.acknowledgementState,
                    purchaseTime: purchase.purchaseCompletionTime, regionCode: purchase.regionCode,
                    testPurchase: purchase.isTestPurchase, lineItems: purchase.lineItems)
                return try .rendered(render(productPurchase: output, token: token), structured: output)
            }
            let productId = try arguments.require("productId")
            let purchase = try await client().getProductPurchase(packageName: packageName, productId: productId, token: token)
            let output = ToolOutput.ProductPurchase(
                packageName: packageName, api: "products", orderId: purchase.orderId,
                purchaseState: purchase.purchaseStateName, acknowledgementState: purchase.acknowledgementStateName,
                purchaseTime: rfc3339(millis: purchase.purchaseTimeMillis), regionCode: purchase.regionCode,
                testPurchase: purchase.purchaseType == 0, purchaseType: purchase.purchaseTypeName,
                productId: purchase.productId ?? productId, quantity: purchase.quantity,
                refundableQuantity: purchase.refundableQuantity, consumptionState: purchase.consumptionStateName)
            return try .rendered(render(productPurchase: output, token: token), structured: output)
        },

        ToolSpec(
            name: "play_get_subscription_purchase",
            description: """
                Look up a subscription purchase by purchase token: state (active, in grace period, on \
                hold, paused, canceled, expired), each item's product, base plan, offer, expiry, \
                auto-renewal, recurring price, latest order id, pending plan change or price change, and \
                how and when it was canceled. structuredContent carries the etag that \
                play_manage_subscription_purchase defer needs. Account identifiers and profile fields \
                are left out.
                """,
            arguments: [packageArgument, purchaseTokenArgument],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let token = try arguments.require("token")
            let purchase = try await client().getSubscriptionPurchase(packageName: packageName, token: token)
            var omitted: [String] = []
            if purchase.hasExternalAccountIdentifiers { omitted.append("externalAccountIdentifiers") }
            if purchase.hasSubscribeWithGoogleInfo { omitted.append("subscribeWithGoogleInfo") }
            if purchase.json["outOfAppPurchaseContext"] != nil { omitted.append("outOfAppPurchaseContext") }
            let output = ToolOutput.SubscriptionPurchase(
                packageName: packageName, subscriptionState: purchase.subscriptionState,
                acknowledgementState: purchase.acknowledgementState, startTime: purchase.startTime,
                regionCode: purchase.regionCode, testPurchase: purchase.isTestPurchase, etag: purchase.etag,
                linkedPurchaseToken: purchase.linkedPurchaseToken.map(GooglePlayClient.abbreviatedIdentifier),
                autoResumeTime: purchase.autoResumeTime, pendingOrderId: purchase.pendingOrderId,
                cancellation: purchase.cancellation, lineItems: purchase.lineItems, omittedFields: omitted)
            return try .rendered(render(subscriptionPurchase: output, token: token), structured: output)
        },

        ToolSpec(
            name: "play_list_voided_purchases",
            description: """
                List purchases that were refunded, canceled, or charged back: order id, purchase and \
                voided times, who voided it (user, developer, Google), and why (remorse, not received, \
                fraud, chargeback, unacknowledged purchase, …). Google looks back at most 30 days (the \
                default window) and filters on when it recorded the void. type 1 adds subscription \
                purchases to the default one-time ones. Pages with pageToken.
                """,
            arguments: [
                packageArgument,
                .string(
                    "startTime",
                    "Oldest void to include: RFC 3339 (2026-11-01T00:00:00Z) or milliseconds since the epoch. Default 30 days ago."),
                .string("endTime", "Newest void to include, in the same forms. Default now."),
                .integer(
                    "type", "0 (default): voided one-time purchases only. 1: one-time and subscription purchases.",
                    minimum: 0, maximum: 1),
                .boolean(
                    "includeQuantityBasedPartialRefund",
                    "Also list partial refunds of multi-quantity purchases, with the quantity refunded."),
                .integer(
                    "maxResults",
                    "How many to return (1-\(GooglePlayClient.voidedPurchasesMaxResults), default \(defaultVoidedPurchases)).",
                    minimum: 1, maximum: GooglePlayClient.voidedPurchasesMaxResults),
                .string("pageToken", "nextPageToken from a previous call, for the next page. The time window is then ignored."),
                .integer("startIndex", "Index of the first result, for indexed paging. Not with pageToken.", minimum: 0),
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let query = GooglePlayVoidedPurchasesQuery(
                startTimeMillis: try epochMillis(arguments, "startTime"),
                endTimeMillis: try epochMillis(arguments, "endTime"),
                includeSubscriptions: try arguments.boundedInt("type", default: 0, in: 0...1) == 1,
                includeQuantityBasedPartialRefund: try arguments.bool("includeQuantityBasedPartialRefund"),
                maxResults: try arguments.boundedInt(
                    "maxResults", default: defaultVoidedPurchases, in: 1...GooglePlayClient.voidedPurchasesMaxResults),
                pageToken: try arguments.string("pageToken"),
                startIndex: try arguments.optionalInt("startIndex"))
            let page = try await client().listVoidedPurchases(packageName: packageName, query: query)
            let output = ToolOutput.VoidedPurchases(
                packageName: packageName,
                voidedPurchases: page.voidedPurchases.map {
                    ToolOutput.VoidedPurchase(
                        orderId: $0.orderId, purchaseToken: $0.purchaseToken, purchaseTime: rfc3339(millis: $0.purchaseTimeMillis),
                        voidedTime: rfc3339(millis: $0.voidedTimeMillis), voidedSource: $0.voidedSourceName,
                        voidedReason: $0.voidedReasonName, voidedQuantity: $0.voidedQuantity)
                },
                nextPageToken: page.nextPageToken)
            return try .rendered(render(voidedPurchases: output), structured: output)
        },

        ToolSpec(
            name: "play_get_external_transaction",
            description: """
                Look up a transaction reported to Google from an alternative billing system: its state \
                (reported or canceled), one-time or recurring, transaction time, original and current \
                (after refunds) pre-tax and tax amounts, the user's tax region, and whether it was a test.
                """,
            arguments: [
                packageArgument,
                .string("externalTransactionId", "The id the transaction was reported with, e.g. txn-0001.", required: true),
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let transaction = try await client().getExternalTransaction(
                packageName: packageName, externalTransactionId: try arguments.require("externalTransactionId"))
            let output = ToolOutput.ExternalTransaction(packageName: packageName, transaction)
            return try .rendered(render(externalTransaction: output), structured: output)
        },
    ]

    // MARK: - Argument helpers

    /// A time argument as milliseconds since the epoch: digits are taken as milliseconds, anything
    /// else must be an RFC 3339 time.
    static func epochMillis(_ arguments: ToolArguments, _ key: String) throws -> Int64? {
        guard let raw = try arguments.string(key)?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if raw.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) {
            guard let millis = Int64(raw) else {
                throw GoogleAPIError.invalidConfiguration(reason: "\(key) '\(raw)' is too large to be milliseconds since the epoch.")
            }
            return millis
        }
        guard let date = rfc3339Date(raw) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "\(key) '\(raw)' must be an RFC 3339 time such as 2026-11-01T00:00:00Z, or milliseconds since the epoch.")
        }
        return Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    static func rfc3339Date(_ value: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return plain.date(from: value) ?? fractional.date(from: value)
    }

    /// Milliseconds since the epoch, as Google's decimal string, as an RFC 3339 UTC time.
    static func rfc3339(millis: String?) -> String? {
        guard let millis, let value = Int64(millis) else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date(timeIntervalSince1970: Double(value) / 1_000))
    }

    // MARK: - Rendering

    static func render(orders: [ToolOutput.Order], packageName: String) -> String {
        guard !orders.isEmpty else { return "Google returned no orders for \(packageName)." }
        var lines: [String] = []
        for order in orders {
            lines.append("Order \(order.orderId ?? "?") (\(packageName)): \(order.state ?? "state unknown")")
            var facts: [String] = []
            if let created = order.createTime { facts.append("created \(created)") }
            if let last = order.lastEventTime { facts.append("last event \(last)") }
            if let channel = order.salesChannel { facts.append("channel \(channel)") }
            if let country = order.buyerCountry { facts.append("buyer country \(country)") }
            if !facts.isEmpty { lines.append("  " + facts.joined(separator: "; ")) }
            var money: [String] = []
            if let total = order.total { money.append("total \(total.display)") }
            if let tax = order.tax {
                money.append("tax \(tax.display)\(order.taxInclusive == true ? " (included in the price)" : "")")
            }
            if let revenue = order.developerRevenueInBuyerCurrency { money.append("developer revenue \(revenue.display)") }
            if !money.isEmpty { lines.append("  " + money.joined(separator: ", ")) }
            if let token = order.purchaseToken {
                lines.append("  purchase token \(GooglePlayClient.abbreviatedIdentifier(token)) (full token in structuredContent)")
            }
            for item in order.lineItems {
                var parts = ["  - \(item.productId ?? "?")"]
                if let title = item.productTitle { parts.append("\"\(title)\"") }
                if let kind = item.kind { parts.append(kind) }
                let plan = [item.basePlanId, item.offerId, item.purchaseOptionId].compactMap { $0 }
                if !plan.isEmpty { parts.append(plan.joined(separator: "/")) }
                if let phase = item.offerPhase { parts.append("phase \(phase)") }
                if let quantity = item.quantity { parts.append("x\(quantity)") }
                if let start = item.servicePeriodStartTime, let end = item.servicePeriodEndTime {
                    parts.append("service \(start) to \(end)")
                }
                if let total = item.total { parts.append("paid \(total.display)") }
                lines.append(parts.joined(separator: " "))
            }
            let history = order.history
            if let processed = history.processedTime { lines.append("  processed \(processed)") }
            if let canceled = history.cancellationTime { lines.append("  canceled \(canceled)") }
            if let refunded = history.refundTime {
                let reason = history.refundReason.map { " (\($0))" } ?? ""
                let amount = history.refundTotal.map { " \($0.display)" } ?? ""
                lines.append("  refunded \(refunded)\(reason)\(amount)")
            }
            for refund in history.partialRefunds {
                lines.append(
                    "  partial refund \(refund.total?.display ?? "?") \(refund.state ?? "") created \(refund.createTime ?? "?")")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func render(productPurchase output: ToolOutput.ProductPurchase, token: String) -> String {
        let short = GooglePlayClient.abbreviatedIdentifier(token)
        var lines = [
            "One-time purchase \(short) (\(output.packageName), \(output.api == "products" ? "older v1 method" : "v2")): "
                + "\(output.purchaseState ?? "state unknown")"
        ]
        var facts: [String] = []
        if let acknowledgement = output.acknowledgementState { facts.append("acknowledgement \(acknowledgement)") }
        if let consumption = output.consumptionState { facts.append(consumption) }
        if let time = output.purchaseTime { facts.append("purchased \(time)") }
        if let region = output.regionCode { facts.append("region \(region)") }
        if output.testPurchase { facts.append("TEST purchase") }
        if let type = output.purchaseType, type != "test" { facts.append("\(type) purchase") }
        if let order = output.orderId { facts.append("order \(order)") }
        if !facts.isEmpty { lines.append("  " + facts.joined(separator: "; ")) }
        if let productId = output.productId {
            var parts = ["  - \(productId)"]
            if let quantity = output.quantity { parts.append("x\(quantity)") }
            if let refundable = output.refundableQuantity { parts.append("refundable \(refundable)") }
            lines.append(parts.joined(separator: " "))
        }
        for item in output.lineItems ?? [] {
            var parts = ["  - \(item.productId ?? "?")"]
            let option = [item.purchaseOptionId, item.offerId].compactMap { $0 }
            if !option.isEmpty { parts.append(option.joined(separator: "/")) }
            if let quantity = item.quantity { parts.append("x\(quantity)") }
            if let refundable = item.refundableQuantity { parts.append("refundable \(refundable)") }
            if let consumption = item.consumptionState { parts.append(consumption) }
            if item.isRental { parts.append("rental") }
            if let release = item.preorderReleaseTime { parts.append("pre-order released \(release)") }
            lines.append(parts.joined(separator: " "))
        }
        return lines.joined(separator: "\n")
    }

    static func render(subscriptionPurchase output: ToolOutput.SubscriptionPurchase, token: String) -> String {
        var lines = [
            "Subscription purchase \(GooglePlayClient.abbreviatedIdentifier(token)) (\(output.packageName)): "
                + "\(output.subscriptionState ?? "state unknown")"
        ]
        var facts: [String] = []
        if let start = output.startTime { facts.append("started \(start)") }
        if let acknowledgement = output.acknowledgementState { facts.append("acknowledgement \(acknowledgement)") }
        if let region = output.regionCode { facts.append("region \(region)") }
        if output.testPurchase { facts.append("TEST purchase") }
        if !facts.isEmpty { lines.append("  " + facts.joined(separator: "; ")) }
        if let resume = output.autoResumeTime { lines.append("  paused; resumes \(resume)") }
        if let pending = output.pendingOrderId { lines.append("  renewal payment declined; pending order \(pending)") }
        if let cancellation = output.cancellation {
            var parts = ["  canceled by \(cancellation.initiator ?? "unknown")"]
            if let time = cancellation.cancelTime { parts.append("at \(time)") }
            if let reason = cancellation.surveyReason { parts.append("survey reason \(reason)") }
            lines.append(parts.joined(separator: " "))
        }
        for item in output.lineItems {
            var parts = ["  - \(item.productId ?? "?")"]
            let plan = [item.basePlanId, item.offerId].compactMap { $0 }
            if !plan.isEmpty { parts.append(plan.joined(separator: "/")) }
            if let kind = item.plan { parts.append(kind) }
            if let renew = item.autoRenewEnabled { parts.append(renew ? "auto-renew on" : "auto-renew OFF") }
            if let expiry = item.expiryTime { parts.append("expires \(expiry)") }
            if let price = item.recurringPrice { parts.append("price \(price.display)") }
            if let phase = item.offerPhase { parts.append("phase \(phase)") }
            if let order = item.latestSuccessfulOrderId { parts.append("latest order \(order)") }
            lines.append(parts.joined(separator: " "))
            if let state = item.priceChangeState {
                let price = item.priceChangeNewPrice.map { " to \($0.display)" } ?? ""
                let time = item.priceChangeTime.map { " from \($0)" } ?? ""
                lines.append("    price change \(state) (\(item.priceChangeMode ?? "?"))\(price)\(time)")
            }
            if let transition = item.planTransition {
                let target = [transition.productId, transition.basePlanId, transition.offerId].compactMap { $0 }
                lines.append(
                    "    plan transition \(transition.transitionState ?? "?") to \(target.joined(separator: "/"))"
                        + (transition.expectedTransitionTime.map { " at \($0)" } ?? ""))
            }
            if !item.targetedOfferIds.isEmpty { lines.append("    targeted offers: \(item.targetedOfferIds.joined(separator: ", "))") }
            if let replacement = item.deferredReplacementProductId { lines.append("    to be replaced by \(replacement)") }
            if item.deferredRemoval { lines.append("    to be removed at next renewal") }
        }
        if let linked = output.linkedPurchaseToken { lines.append("  replaced an earlier purchase (token \(linked))") }
        if !output.omittedFields.isEmpty {
            lines.append("  Account and profile fields omitted: \(output.omittedFields.joined(separator: ", ")).")
        }
        return lines.joined(separator: "\n")
    }

    static func render(voidedPurchases output: ToolOutput.VoidedPurchases) -> String {
        guard !output.voidedPurchases.isEmpty else {
            return "No voided purchases for \(output.packageName) in this window."
        }
        var lines = ["Voided purchases for \(output.packageName) (\(output.voidedPurchases.count)):"]
        for voided in output.voidedPurchases {
            var parts = ["- order \(voided.orderId ?? "?")"]
            if let token = voided.purchaseToken { parts.append("token \(GooglePlayClient.abbreviatedIdentifier(token))") }
            if let time = voided.voidedTime { parts.append("voided \(time)") }
            if let source = voided.voidedSource { parts.append("by \(source)") }
            if let reason = voided.voidedReason { parts.append("reason \(reason)") }
            if let quantity = voided.voidedQuantity { parts.append("quantity \(quantity)") }
            if let time = voided.purchaseTime { parts.append("purchased \(time)") }
            lines.append(parts.joined(separator: " "))
        }
        if let next = output.nextPageToken { lines.append("More results: pass pageToken \(next).") }
        return lines.joined(separator: "\n")
    }

    static func render(externalTransaction output: ToolOutput.ExternalTransaction) -> String {
        var lines = [
            "External transaction \(output.externalTransactionId ?? "?") (\(output.packageName)): "
                + "\(output.transactionState ?? "state unknown")"
        ]
        var facts: [String] = []
        if let kind = output.kind { facts.append(kind) }
        if let time = output.transactionTime { facts.append("transaction \(time)") }
        if let created = output.createTime { facts.append("reported \(created)") }
        if let region = output.userRegionCode { facts.append("tax region \(region)") }
        if output.testPurchase { facts.append("TEST purchase") }
        if !facts.isEmpty { lines.append("  " + facts.joined(separator: "; ")) }
        let original = [output.originalPreTaxAmount.map { "pre-tax \($0.display)" }, output.originalTaxAmount.map { "tax \($0.display)" }]
            .compactMap { $0 }
        if !original.isEmpty { lines.append("  original: \(original.joined(separator: ", "))") }
        let current = [output.currentPreTaxAmount.map { "pre-tax \($0.display)" }, output.currentTaxAmount.map { "tax \($0.display)" }]
            .compactMap { $0 }
        if !current.isEmpty { lines.append("  current (after refunds): \(current.joined(separator: ", "))") }
        if let initial = output.initialExternalTransactionId { lines.append("  series started with \(initial)") }
        return lines.joined(separator: "\n")
    }
}
