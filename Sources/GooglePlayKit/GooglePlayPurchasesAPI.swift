import Foundation
import GoogleAuthKit
import Logging

private let purchasesLogger = Logger(label: "GooglePlayKit.Purchases")

/// Orders, purchases, voided purchases, and external transactions.
///
/// None of these are edit-scoped: a write takes effect the moment Google accepts it, and most
/// cannot be undone (a refund, a revocation, a consumed purchase). Every write here is a `POST`,
/// so none is ever retried, and each addresses exactly one order, purchase, or transaction.
///
/// Purchase tokens, order ids, and external transaction ids identify a customer's purchase. They
/// are never logged, and an error names one only by a short prefix
/// (``abbreviatedIdentifier(_:)``); a Google error body that repeats one has it shortened too.
extension GooglePlayClient {

    /// The most order ids one `orders.batchget` request takes, per Google's discovery document.
    public static let orderBatchLimit = 1_000

    /// The most voided purchases one page holds, per Google's documentation.
    public static let voidedPurchasesMaxResults = 1_000

    // MARK: - Identifiers

    /// A short prefix of a purchase token, order id, or external transaction id, followed by
    /// `…`: enough to tell two apart in a message, not enough to use.
    public static func abbreviatedIdentifier(_ value: String) -> String {
        "\(value.prefix(min(6, value.count / 2)))…"
    }

    /// `value`, a purchase token, order id, or external transaction id, as one path segment.
    ///
    /// The same rules as ``monetizationSegment(_:name:)`` (no `:`, so the id cannot start a
    /// custom method), but a refusal names the value only by ``abbreviatedIdentifier(_:)``.
    public static func purchaseSegment(_ value: String, name: String) throws -> String {
        do {
            return try monetizationSegment(value, name: name)
        } catch {
            throw GoogleAPIError.invalidConfiguration(
                reason: """
                    Google Play: \(name) '\(abbreviatedIdentifier(value))' cannot be used in a request path; it must \
                    not be empty, '.', or '..', or contain ':'.
                    """
            )
        }
    }

    /// `error` with every occurrence of each secret, plain or percent-encoded, replaced by
    /// `abbreviation` of it (by default ``abbreviatedIdentifier(_:)``).
    static func redacting(
        _ error: GoogleAPIError, _ secrets: [String], abbreviation: (String) -> String = abbreviatedIdentifier
    ) -> GoogleAPIError {
        func scrub(_ text: String) -> String {
            var text = text
            for secret in secrets where !secret.isEmpty {
                let short = abbreviation(secret)
                text = text.replacingOccurrences(of: secret, with: short)
                if let encoded = secret.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed), encoded != secret {
                    text = text.replacingOccurrences(of: encoded, with: short)
                }
            }
            return text
        }
        switch error {
        case .apiError(let status, let body): return .apiError(statusCode: status, body: scrub(body))
        case .invalidConfiguration(let reason): return .invalidConfiguration(reason: scrub(reason))
        case .decodingFailed(let path, let type, let underlying):
            return .decodingFailed(path: scrub(path), type: type, underlying: underlying)
        case .uploadFailed(let asset, let reason): return .uploadFailed(asset: scrub(asset), reason: scrub(reason))
        case .jwtGenerationFailed: return error
        }
    }

    /// Runs one request, logging before, after, and on failure without any identifier, and
    /// shortening `secrets` in a thrown error.
    private func purchaseCall<T>(
        _ description: String, secrets: [String], _ body: () async throws -> T
    ) async throws -> T {
        purchasesLogger.info("\(description)")
        do {
            let result = try await body()
            purchasesLogger.info("Done: \(description)")
            return result
        } catch let error as GoogleAPIError {
            let status: Int
            if case .apiError(let code, _) = error { status = code } else { status = 0 }
            purchasesLogger.error("Failed: \(description) (status \(status))")
            throw Self.redacting(error, secrets)
        }
    }

    private func applicationPath(_ packageName: String, _ rest: String) -> String {
        "/applications/\(packageName)\(rest)"
    }

    private func orderPath(_ packageName: String, _ orderId: String) throws -> String {
        applicationPath(packageName, "/orders/" + (try Self.purchaseSegment(orderId, name: "orderId")))
    }

    private func productTokenPath(_ packageName: String, _ productId: String, _ token: String) throws -> String {
        applicationPath(
            packageName,
            "/purchases/products/" + (try Self.monetizationSegment(productId, name: "productId")) + "/tokens/"
                + (try Self.purchaseSegment(token, name: "token")))
    }

    private func legacySubscriptionTokenPath(_ packageName: String, _ subscriptionId: String, _ token: String) throws -> String {
        applicationPath(
            packageName,
            "/purchases/subscriptions/" + (try Self.monetizationSegment(subscriptionId, name: "subscriptionId")) + "/tokens/"
                + (try Self.purchaseSegment(token, name: "token")))
    }

    private func subscriptionTokenPath(_ packageName: String, _ token: String) throws -> String {
        applicationPath(packageName, "/purchases/subscriptionsv2/tokens/" + (try Self.purchaseSegment(token, name: "token")))
    }

    private func externalTransactionPath(_ packageName: String, _ externalTransactionId: String) throws -> String {
        applicationPath(
            packageName,
            "/externalTransactions/" + (try Self.purchaseSegment(externalTransactionId, name: "externalTransactionId")))
    }

    // MARK: - Orders

    /// One order (`orders.get`).
    public func getOrder(packageName: String, orderId: String) async throws -> GooglePlayOrder {
        let path = try orderPath(packageName, orderId)
        return try await purchaseCall("Reading an order for \(packageName)", secrets: [orderId]) { try await get(path) }
    }

    /// Several orders in one request (`orders.batchget`). Google fails the whole request when any
    /// id is unknown or belongs to another app.
    ///
    /// - Throws: Before any request, unless there are 1 to ``orderBatchLimit`` distinct ids, each
    ///   usable as a path segment.
    public func getOrders(packageName: String, orderIds: [String]) async throws -> [GooglePlayOrder] {
        guard !orderIds.isEmpty, orderIds.count <= Self.orderBatchLimit else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: orders.batchget takes 1 to \(Self.orderBatchLimit) order ids, got \(orderIds.count).")
        }
        guard Set(orderIds).count == orderIds.count else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: an order id appears more than once.")
        }
        for id in orderIds { _ = try Self.purchaseSegment(id, name: "orderId") }
        let query = Self.catalogQuery(orderIds.map { ("orderIds", $0) })
        let response: OrdersResponse = try await purchaseCall(
            "Reading \(orderIds.count) orders for \(packageName)", secrets: orderIds
        ) { try await get(applicationPath(packageName, "/orders:batchGet\(query)")) }
        return response.orders ?? []
    }

    /// Refunds an order (`orders.refund`); with `revoke`, also ends the customer's access at once
    /// (and, for a subscription, every future payment). Irreversible. Never retried.
    public func refundOrder(packageName: String, orderId: String, revoke: Bool? = nil) async throws {
        let query = Self.catalogQuery([("revoke", revoke.map { String($0) })])
        let path = try orderPath(packageName, orderId) + ":refund\(query)"
        try await purchaseCall("Refunding an order for \(packageName)", secrets: [orderId]) {
            try await postExpectingNoContent(path)
        }
    }

    /// Answers a chargeback's pending refund review (`orders.reviewrefund`) with the developer's
    /// refund preference and evidence of use. Never retried.
    public func reviewOrderRefund(
        packageName: String, orderId: String, review: GooglePlayOrderRefundReview
    ) async throws {
        let path = try orderPath(packageName, orderId) + ":reviewrefund"
        let secrets = [orderId] + [review.json["pendingRefundToken"]?.stringValue].compactMap { $0 }
        try await purchaseCall("Answering a refund review for \(packageName)", secrets: secrets) {
            try await postExpectingNoContent(path, body: review)
        }
    }

    // MARK: - One-time product purchases

    /// A one-time product purchase by token (`purchases.productsv2.getproductpurchasev2`).
    public func getProductPurchaseV2(packageName: String, token: String) async throws -> GooglePlayProductPurchaseV2 {
        let path = applicationPath(packageName, "/purchases/productsv2/tokens/" + (try Self.purchaseSegment(token, name: "token")))
        return try await purchaseCall("Reading a one-time purchase for \(packageName)", secrets: [token]) {
            try await get(path)
        }
    }

    /// A one-time product purchase by product and token, from the older `purchases.products.get`.
    /// Prefer ``getProductPurchaseV2(packageName:token:)``; this one tells promo-code and rewarded
    /// purchases apart (`purchaseType`).
    public func getProductPurchase(packageName: String, productId: String, token: String) async throws -> GooglePlayProductPurchase {
        let path = try productTokenPath(packageName, productId, token)
        return try await purchaseCall("Reading a one-time purchase of \(productId) for \(packageName)", secrets: [token]) {
            try await get(path)
        }
    }

    /// Acknowledges a one-time product purchase (`purchases.products.acknowledge`). Google refunds
    /// a purchase left unacknowledged for three days. Never retried.
    public func acknowledgeProductPurchase(
        packageName: String, productId: String, token: String, developerPayload: String? = nil
    ) async throws {
        let path = try productTokenPath(packageName, productId, token) + ":acknowledge"
        try await purchaseCall("Acknowledging a one-time purchase of \(productId) for \(packageName)", secrets: [token]) {
            try await postExpectingNoContent(path, body: DeveloperPayloadBody(developerPayload: developerPayload))
        }
    }

    /// Consumes a one-time product purchase (`purchases.products.consume`), so the customer can buy
    /// it again. Irreversible. Never retried.
    public func consumeProductPurchase(packageName: String, productId: String, token: String) async throws {
        let path = try productTokenPath(packageName, productId, token) + ":consume"
        try await purchaseCall("Consuming a one-time purchase of \(productId) for \(packageName)", secrets: [token]) {
            try await postExpectingNoContent(path)
        }
    }

    // MARK: - Subscription purchases

    /// A subscription purchase by token (`purchases.subscriptionsv2.get`).
    public func getSubscriptionPurchase(packageName: String, token: String) async throws -> GooglePlaySubscriptionPurchase {
        let path = try subscriptionTokenPath(packageName, token)
        return try await purchaseCall("Reading a subscription purchase for \(packageName)", secrets: [token]) {
            try await get(path)
        }
    }

    /// Cancels a subscription (`purchases.subscriptionsv2.cancel`). Never retried.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - token: The subscription's purchase token. It is never logged.
    ///   - cancellationType: Whether only renewals stop or every future payment does; see
    ///     ``GooglePlaySubscriptionCancellationType``.
    ///   - etag: When given, Google cancels only if the subscription is still in that state.
    public func cancelSubscriptionPurchase(
        packageName: String, token: String, cancellationType: GooglePlaySubscriptionCancellationType, etag: String? = nil
    ) async throws {
        let path = try subscriptionTokenPath(packageName, token) + ":cancel"
        let body = CancelBody(cancellationContext: .init(cancellationType: cancellationType.rawValue, etag: etag))
        try await purchaseCall("Canceling a subscription purchase for \(packageName)", secrets: [token]) {
            try await postExpectingNoContent(path, body: body)
        }
    }

    /// Revokes a subscription and refunds it (`purchases.subscriptionsv2.revoke`): access ends at
    /// once. Irreversible. Never retried.
    public func revokeSubscriptionPurchase(
        packageName: String, token: String, refund: GooglePlayRevocationRefund, etag: String? = nil
    ) async throws {
        var context: [String: GooglePlayJSON] = [:]
        switch refund {
        case .full: context["fullRefund"] = .object([:])
        case .prorated: context["proratedRefund"] = .object([:])
        case .item(let productId):
            _ = try Self.monetizationSegment(productId, name: "productId")
            context["itemBasedRefund"] = .object(["productId": .string(productId)])
        }
        if let etag { context["etag"] = .string(etag) }
        let path = try subscriptionTokenPath(packageName, token) + ":revoke"
        try await purchaseCall("Revoking a subscription purchase for \(packageName)", secrets: [token]) {
            try await postExpectingNoContent(path, body: ["revocationContext": GooglePlayJSON.object(context)])
        }
    }

    /// Defers every item's renewal by `duration` (`purchases.subscriptionsv2.defer`). Google
    /// requires the subscription's current `etag`. With `validateOnly`, Google only checks the
    /// request and changes nothing. Never retried.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - token: The subscription's purchase token. It is never logged.
    ///   - duration: How far to push renewal back; a positive whole number of seconds,
    ///     sent as Google's duration string (`604800s` for a week).
    ///   - etag: The subscription's current `etag`, from
    ///     ``getSubscriptionPurchase(packageName:token:)``. Must not be empty.
    ///   - validateOnly: When `true`, Google only checks the request and changes nothing.
    public func deferSubscriptionPurchase(
        packageName: String, token: String, duration: Duration, etag: String, validateOnly: Bool? = nil
    ) async throws -> GooglePlaySubscriptionDeferral {
        let (seconds, attoseconds) = duration.components
        guard seconds > 0, attoseconds == 0 else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: a deferral must be a positive whole number of seconds.")
        }
        guard !etag.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: deferring a subscription needs its current etag.")
        }
        let path = try subscriptionTokenPath(packageName, token) + ":defer"
        let body = DeferBody(deferralContext: .init(deferDuration: "\(seconds)s", etag: etag, validateOnly: validateOnly))
        return try await purchaseCall("Deferring a subscription purchase for \(packageName)", secrets: [token]) {
            try await post(path, body: body)
        }
    }

    /// Makes a developer-created offer available to this subscriber
    /// (`purchases.subscriptionsv2.activateoffertargeting`). Never retried.
    public func activateOfferTargeting(packageName: String, token: String, offerId: String) async throws {
        try await changeOfferTargeting("activateOfferTargeting", packageName, token, offerId)
    }

    /// Withdraws a targeted offer from this subscriber
    /// (`purchases.subscriptionsv2.deactivateoffertargeting`). Never retried.
    public func deactivateOfferTargeting(packageName: String, token: String, offerId: String) async throws {
        try await changeOfferTargeting("deactivateOfferTargeting", packageName, token, offerId)
    }

    private func changeOfferTargeting(_ method: String, _ packageName: String, _ token: String, _ offerId: String) async throws {
        _ = try Self.monetizationSegment(offerId, name: "offerId")
        let path = try subscriptionTokenPath(packageName, token) + ":\(method)"
        try await purchaseCall("Offer targeting \(method) on a subscription purchase for \(packageName)", secrets: [token]) {
            try await postExpectingNoContent(path, body: ["offerId": offerId])
        }
    }

    /// Schedules a plan transition for one item of a subscription
    /// (`purchases.subscriptionsv2.scheduleplantransition`). It takes effect at the first renewal on
    /// or after `earliestTransitionEffectiveTime`. Never retried.
    public func schedulePlanTransition(
        packageName: String,
        token: String,
        productId: String,
        earliestTransitionEffectiveTime: String,
        mode: GooglePlayPlanTransitionMode? = nil,
        etag: String? = nil
    ) async throws -> GooglePlayPlanTransition? {
        _ = try Self.monetizationSegment(productId, name: "productId")
        var body: [String: GooglePlayJSON] = [
            "productId": .string(productId), "earliestTransitionEffectiveTime": .string(earliestTransitionEffectiveTime),
        ]
        switch mode {
        case .definite: body["definiteTransition"] = .object([:])
        case .tentative: body["tentativeTransition"] = .object([:])
        case nil: break
        }
        if let etag { body["etag"] = .string(etag) }
        let path = try subscriptionTokenPath(packageName, token) + ":schedulePlanTransition"
        let response: [String: GooglePlayJSON] = try await purchaseCall(
            "Scheduling a plan transition of \(productId) for \(packageName)", secrets: [token]
        ) { try await post(path, body: body) }
        return response["planTransitionDetails"]?.objectValue.map(GooglePlayPlanTransition.init(json:))
    }

    /// Cancels the plan transition in progress for one item of a subscription
    /// (`purchases.subscriptionsv2.cancelplantransition`). Never retried.
    public func cancelPlanTransition(packageName: String, token: String, productId: String, etag: String? = nil) async throws {
        _ = try Self.monetizationSegment(productId, name: "productId")
        var body: [String: GooglePlayJSON] = ["productId": .string(productId)]
        if let etag { body["etag"] = .string(etag) }
        let path = try subscriptionTokenPath(packageName, token) + ":cancelPlanTransition"
        try await purchaseCall("Canceling a plan transition of \(productId) for \(packageName)", secrets: [token]) {
            try await postExpectingNoContent(path, body: body)
        }
    }

    /// Acknowledges a subscription purchase with the older `purchases.subscriptions.acknowledge`,
    /// the only acknowledgement method for subscriptions. Google refunds a purchase left
    /// unacknowledged for three days. Never retried.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - subscriptionId: The subscription's product id, such as `premium_monthly`.
    ///   - token: The subscription's purchase token. It is never logged.
    ///   - developerPayload: Optional text Google stores with the acknowledgement.
    ///   - obfuscatedAccountId: Optional obfuscated id of the purchaser's account in the app.
    ///   - obfuscatedProfileId: Optional obfuscated id of the purchaser's profile in the app.
    public func acknowledgeSubscriptionPurchase(
        packageName: String,
        subscriptionId: String,
        token: String,
        developerPayload: String? = nil,
        obfuscatedAccountId: String? = nil,
        obfuscatedProfileId: String? = nil
    ) async throws {
        let path = try legacySubscriptionTokenPath(packageName, subscriptionId, token) + ":acknowledge"
        var body: [String: GooglePlayJSON] = [:]
        if let developerPayload { body["developerPayload"] = .string(developerPayload) }
        var accountIds: [String: GooglePlayJSON] = [:]
        if let obfuscatedAccountId { accountIds["obfuscatedAccountId"] = .string(obfuscatedAccountId) }
        if let obfuscatedProfileId { accountIds["obfuscatedProfileId"] = .string(obfuscatedProfileId) }
        if !accountIds.isEmpty { body["externalAccountIds"] = .object(accountIds) }
        try await purchaseCall("Acknowledging a subscription purchase of \(subscriptionId) for \(packageName)", secrets: [token]) {
            try await postExpectingNoContent(path, body: body)
        }
    }

    /// Cancels a subscription with the older, deprecated `purchases.subscriptions.cancel`; access
    /// lasts until it expires. Prefer
    /// ``cancelSubscriptionPurchase(packageName:token:cancellationType:etag:)``. Never retried.
    public func cancelLegacySubscriptionPurchase(packageName: String, subscriptionId: String, token: String) async throws {
        let path = try legacySubscriptionTokenPath(packageName, subscriptionId, token) + ":cancel"
        try await purchaseCall("Canceling a subscription purchase of \(subscriptionId) for \(packageName)", secrets: [token]) {
            try await postExpectingNoContent(path)
        }
    }

    /// Moves a subscription's expiry to `desiredExpiryTimeMillis` with the older, deprecated
    /// `purchases.subscriptions.defer`; Google defers only if the current expiry is still
    /// `expectedExpiryTimeMillis`. Prefer
    /// ``deferSubscriptionPurchase(packageName:token:duration:etag:validateOnly:)``. Never retried.
    public func deferLegacySubscriptionPurchase(
        packageName: String, subscriptionId: String, token: String, expectedExpiryTimeMillis: Int64,
        desiredExpiryTimeMillis: Int64
    ) async throws -> GooglePlayLegacySubscriptionDeferral {
        let path = try legacySubscriptionTokenPath(packageName, subscriptionId, token) + ":defer"
        let body: [String: GooglePlayJSON] = [
            "deferralInfo": .object([
                "expectedExpiryTimeMillis": .string(String(expectedExpiryTimeMillis)),
                "desiredExpiryTimeMillis": .string(String(desiredExpiryTimeMillis)),
            ])
        ]
        return try await purchaseCall("Deferring a subscription purchase of \(subscriptionId) for \(packageName)", secrets: [token]) {
            try await post(path, body: body)
        }
    }

    // MARK: - Voided purchases

    /// One page of voided purchases (`purchases.voidedpurchases.list`): purchases canceled,
    /// refunded, or charged back in the window `query` gives (Google's default, the last 30 days).
    public func listVoidedPurchases(
        packageName: String, query: GooglePlayVoidedPurchasesQuery = GooglePlayVoidedPurchasesQuery()
    ) async throws -> GooglePlayVoidedPurchasesPage {
        if let maxResults = query.maxResults, !(1...Self.voidedPurchasesMaxResults).contains(maxResults) {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: maxResults must be between 1 and \(Self.voidedPurchasesMaxResults), got \(maxResults).")
        }
        if let start = query.startTimeMillis, let end = query.endTimeMillis, start > end {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: startTime is after endTime.")
        }
        if let startIndex = query.startIndex, startIndex < 0 {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: startIndex must not be negative.")
        }
        if query.pageToken != nil, query.startIndex != nil {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: pass a page token or a start index, not both.")
        }
        let items: [(String, String?)] = [
            ("startTime", query.startTimeMillis.map { String($0) }),
            ("endTime", query.endTimeMillis.map { String($0) }),
            ("type", query.includeSubscriptions ? "1" : nil),
            ("includeQuantityBasedPartialRefund", query.includeQuantityBasedPartialRefund.map { String($0) }),
            ("maxResults", query.maxResults.map { String($0) }),
            ("token", query.pageToken),
            ("startIndex", query.startIndex.map { String($0) }),
        ]
        let path = applicationPath(packageName, "/purchases/voidedpurchases\(Self.catalogQuery(items))")
        let response: VoidedPurchasesResponse = try await purchaseCall(
            "Listing voided purchases for \(packageName)", secrets: []
        ) { try await get(path) }
        let nextPageToken = response.tokenPagination?.nextPageToken
        return GooglePlayVoidedPurchasesPage(
            voidedPurchases: response.voidedPurchases ?? [], nextPageToken: nextPageToken?.isEmpty == false ? nextPageToken : nil)
    }

    // MARK: - External transactions

    /// One external transaction (`externaltransactions.getexternaltransaction`).
    public func getExternalTransaction(packageName: String, externalTransactionId: String) async throws -> GooglePlayExternalTransaction {
        let path = try externalTransactionPath(packageName, externalTransactionId)
        return try await purchaseCall("Reading an external transaction for \(packageName)", secrets: [externalTransactionId]) {
            try await get(path)
        }
    }

    /// Reports a transaction made through an alternative billing system
    /// (`externaltransactions.createexternaltransaction`). Google bills its service fee on it.
    /// Never retried.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - externalTransactionId: 1-63 characters from `a-zA-Z0-9_-`, unique within the app.
    ///     It is never logged.
    ///   - transaction: The `ExternalTransaction` request body, as Google documents it.
    public func createExternalTransaction(
        packageName: String, externalTransactionId: String, transaction: GooglePlayExternalTransaction
    ) async throws -> GooglePlayExternalTransaction {
        try Self.validateExternalTransactionId(externalTransactionId)
        let query = Self.catalogQuery([("externalTransactionId", externalTransactionId)])
        let path = applicationPath(packageName, "/externalTransactions\(query)")
        return try await purchaseCall("Reporting an external transaction for \(packageName)", secrets: [externalTransactionId]) {
            try await post(path, body: transaction)
        }
    }

    /// Refunds all or part of an external transaction
    /// (`externaltransactions.refundexternaltransaction`). Never retried.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - externalTransactionId: The transaction to refund. It is never logged.
    ///   - refundTime: When the refund happened, as an RFC 3339 time.
    ///   - refund: The whole remaining amount, or part of it under a refund id of its own.
    public func refundExternalTransaction(
        packageName: String, externalTransactionId: String, refundTime: String, refund: GooglePlayExternalTransactionRefund
    ) async throws -> GooglePlayExternalTransaction {
        var body: [String: GooglePlayJSON] = ["refundTime": .string(refundTime)]
        switch refund {
        case .full:
            body["fullRefund"] = .object([:])
        case .partial(let refundId, let amount):
            guard !refundId.isEmpty else {
                throw GoogleAPIError.invalidConfiguration(reason: "Google Play: a partial refund needs a refund id.")
            }
            var price: [String: GooglePlayJSON] = [:]
            if let micros = amount.priceMicros { price["priceMicros"] = .string(micros) }
            if let currency = amount.currency { price["currency"] = .string(currency) }
            body["partialRefund"] = .object(["refundId": .string(refundId), "refundPreTaxAmount": .object(price)])
        }
        let path = try externalTransactionPath(packageName, externalTransactionId) + ":refund"
        return try await purchaseCall("Refunding an external transaction for \(packageName)", secrets: [externalTransactionId]) {
            try await post(path, body: body)
        }
    }

    /// Fails unless `id` is 1-63 characters from `a-zA-Z0-9_-`, as Google requires.
    static func validateExternalTransactionId(_ id: String) throws {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        guard (1...63).contains(id.count), id.unicodeScalars.allSatisfy(allowed.contains) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: """
                    Google Play: externalTransactionId '\(abbreviatedIdentifier(id))' must be 1-63 characters from \
                    a-z, A-Z, 0-9, _ and -.
                    """
            )
        }
    }
}

// MARK: - Wire shapes

private struct OrdersResponse: Decodable {
    let orders: [GooglePlayOrder]?
}

private struct VoidedPurchasesResponse: Decodable {
    struct TokenPagination: Decodable {
        let nextPageToken: String?
    }

    let voidedPurchases: [GooglePlayVoidedPurchase]?
    let tokenPagination: TokenPagination?
}

private struct DeveloperPayloadBody: Encodable {
    let developerPayload: String?
}

private struct CancelBody: Encodable {
    struct Context: Encodable {
        let cancellationType: String
        let etag: String?
    }

    let cancellationContext: Context
}

private struct DeferBody: Encodable {
    struct Context: Encodable {
        let deferDuration: String
        let etag: String
        let validateOnly: Bool?
    }

    let deferralContext: Context
}
