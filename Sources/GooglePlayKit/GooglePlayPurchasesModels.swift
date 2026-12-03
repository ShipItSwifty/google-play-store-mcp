import Foundation
import GoogleAuthKit

// Purchases, orders, voided purchases, and external transactions.
//
// Each resource is held as the JSON object Google sent (``GooglePlayJSONResource``), so fields
// Google adds later survive, with typed accessors for the fields this package reads. Several of
// these resources carry personal data (buyer address, email address, names, obfuscated account
// ids); the accessors deliberately cover only what a support question needs, and the full object
// stays available in `json` for a caller that has a reason to read more.

// MARK: - Orders

/// An order (`orders.get`): what was bought, what it cost, and what happened to it since.
public struct GooglePlayOrder: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    public var orderId: String? { string("orderId") }
    /// The purchase token of the purchase this order belongs to.
    public var purchaseToken: String? { string("purchaseToken") }
    /// `PENDING`, `PROCESSED`, `CANCELED`, `PENDING_REFUND`, `PARTIALLY_REFUNDED`, or `REFUNDED`.
    public var state: String? { string("state") }
    public var createTime: String? { string("createTime") }
    public var lastEventTime: String? { string("lastEventTime") }
    /// Where the order came from, such as `IN_APP` or `PLAY_STORE`.
    public var salesChannel: String? { string("salesChannel") }
    /// What the customer paid, after discounts and including tax.
    public var total: GooglePlayMoney? { GooglePlayMoney(json: json["total"]) }
    public var tax: GooglePlayMoney? { GooglePlayMoney(json: json["tax"]) }
    /// The developer's revenue in the buyer's currency, after refunds, taxes, and fees.
    public var developerRevenueInBuyerCurrency: GooglePlayMoney? {
        GooglePlayMoney(json: json["developerRevenueInBuyerCurrency"])
    }
    /// The buyer's country (ISO 3166-1 alpha-2). The rest of the buyer address is not read here.
    public var buyerCountry: String? { json["buyerAddress"]?["buyerCountry"]?.stringValue }
    /// Whether the listed price included tax.
    public var taxInclusive: Bool? { json["orderDetails"]?["taxInclusive"]?.boolValue }
    public var lineItems: [GooglePlayOrderLineItem] { objects("lineItems").map(GooglePlayOrderLineItem.init(json:)) }
    public var history: GooglePlayOrderHistory { GooglePlayOrderHistory(json: json["orderHistory"]?.objectValue ?? [:]) }
}

/// One line item of an order.
public struct GooglePlayOrderLineItem: Codable, Sendable, Equatable {
    public var productId: String?
    public var productTitle: String?
    /// `subscription`, `oneTime`, or `paidApp`, from which details object the item carries.
    public var kind: String?
    public var total: GooglePlayMoney?
    public var tax: GooglePlayMoney?
    public var listingPrice: GooglePlayMoney?
    public var basePlanId: String?
    public var offerId: String?
    public var purchaseOptionId: String?
    public var quantity: Int?
    /// The pricing phase this order paid for: `base`, `introductory`, `freeTrial`, or `proration`.
    public var offerPhase: String?
    public var servicePeriodStartTime: String?
    public var servicePeriodEndTime: String?

    public init(json: [String: GooglePlayJSON]) {
        productId = json["productId"]?.stringValue
        productTitle = json["productTitle"]?.stringValue
        total = GooglePlayMoney(json: json["total"])
        tax = GooglePlayMoney(json: json["tax"])
        listingPrice = GooglePlayMoney(json: json["listingPrice"])
        if let subscription = json["subscriptionDetails"]?.objectValue {
            kind = "subscription"
            basePlanId = subscription["basePlanId"]?.stringValue
            offerId = subscription["offerId"]?.stringValue
            servicePeriodStartTime = subscription["servicePeriodStartTime"]?.stringValue
            servicePeriodEndTime = subscription["servicePeriodEndTime"]?.stringValue
            let phases = [
                ("baseDetails", "base"), ("introductoryPriceDetails", "introductory"),
                ("freeTrialDetails", "freeTrial"), ("prorationPeriodDetails", "proration"),
            ]
            let details = subscription["offerPhaseDetails"]?.objectValue ?? [:]
            offerPhase = phases.first { details[$0.0] != nil }?.1 ?? subscription["offerPhase"]?.stringValue
        } else if let oneTime = json["oneTimePurchaseDetails"]?.objectValue {
            kind = "oneTime"
            offerId = oneTime["offerId"]?.stringValue
            purchaseOptionId = oneTime["purchaseOptionId"]?.stringValue
            quantity = oneTime["quantity"]?.numberValue.map { Int($0) }
        } else if json["paidAppDetails"] != nil {
            kind = "paidApp"
        }
    }
}

/// The events that changed an order after it was placed.
public struct GooglePlayOrderHistory: Codable, Sendable, Equatable {
    public var processedTime: String?
    public var cancellationTime: String?
    public var refundTime: String?
    /// `OTHER` or `CHARGEBACK`.
    public var refundReason: String?
    public var refundTotal: GooglePlayMoney?
    public var partialRefunds: [GooglePlayOrderPartialRefund]

    public init(json: [String: GooglePlayJSON]) {
        processedTime = json["processedEvent"]?["eventTime"]?.stringValue
        cancellationTime = json["cancellationEvent"]?["eventTime"]?.stringValue
        let refund = json["refundEvent"]
        refundTime = refund?["eventTime"]?.stringValue
        refundReason = refund?["refundReason"]?.stringValue
        refundTotal = GooglePlayMoney(json: refund?["refundDetails"]?["total"])
        partialRefunds = (json["partialRefundEvents"]?.arrayValue ?? []).compactMap(\.objectValue).map {
            GooglePlayOrderPartialRefund(
                state: $0["state"]?.stringValue, createTime: $0["createTime"]?.stringValue,
                processTime: $0["processTime"]?.stringValue, total: GooglePlayMoney(json: $0["refundDetails"]?["total"]))
        }
    }
}

/// One partial refund of an order.
public struct GooglePlayOrderPartialRefund: Codable, Sendable, Equatable {
    /// `PENDING` or `PROCESSED_SUCCESSFULLY`.
    public var state: String?
    public var createTime: String?
    public var processTime: String?
    public var total: GooglePlayMoney?
}

/// The answer to a chargeback's pending refund review (`orders.reviewrefund`), in Google's
/// `OrdersReviewRefundRequest` shape: `refundPreference`, `pendingRefundToken`,
/// `sampleContentProvided`, and optionally `consumptionPercentageMilliunits` and
/// `consumptionUsageEvents`.
public struct GooglePlayOrderRefundReview: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    /// The values Google accepts for `refundPreference`.
    public static let refundPreferences = ["DECLINE", "APPROVE", "NEUTRAL"]
}

// MARK: - One-time product purchases

/// A one-time product purchase as `purchases.productsv2.getproductpurchasev2` reports it.
public struct GooglePlayProductPurchaseV2: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    public var orderId: String? { string("orderId") }
    /// `PURCHASED`, `CANCELLED`, or `PENDING`.
    public var purchaseState: String? { json["purchaseStateContext"]?["purchaseState"]?.stringValue }
    /// `ACKNOWLEDGEMENT_STATE_PENDING` or `ACKNOWLEDGEMENT_STATE_ACKNOWLEDGED`.
    public var acknowledgementState: String? { string("acknowledgementState") }
    /// When the payment completed; absent while it is pending.
    public var purchaseCompletionTime: String? { string("purchaseCompletionTime") }
    /// The billing region (ISO 3166-1 alpha-2) when the product was granted.
    public var regionCode: String? { string("regionCode") }
    /// Whether Google marks this as a test purchase.
    public var isTestPurchase: Bool { json["testPurchaseContext"] != nil }
    public var lineItems: [GooglePlayProductPurchaseLineItem] {
        objects("productLineItem").map(GooglePlayProductPurchaseLineItem.init(json:))
    }
}

/// One product of a one-time purchase.
public struct GooglePlayProductPurchaseLineItem: Codable, Sendable, Equatable {
    public var productId: String?
    public var purchaseOptionId: String?
    public var offerId: String?
    public var offerTags: [String]
    public var quantity: Int?
    public var refundableQuantity: Int?
    /// `CONSUMPTION_STATE_YET_TO_BE_CONSUMED` or `CONSUMPTION_STATE_CONSUMED`.
    public var consumptionState: String?
    /// Whether this is a rental.
    public var isRental: Bool
    /// When a pre-ordered item is released; set for pre-orders only.
    public var preorderReleaseTime: String?

    public init(json: [String: GooglePlayJSON]) {
        let offer = json["productOfferDetails"]?.objectValue ?? [:]
        productId = json["productId"]?.stringValue
        purchaseOptionId = offer["purchaseOptionId"]?.stringValue
        offerId = offer["offerId"]?.stringValue
        offerTags = (offer["offerTags"]?.arrayValue ?? []).compactMap(\.stringValue)
        quantity = offer["quantity"]?.numberValue.map { Int($0) }
        refundableQuantity = offer["refundableQuantity"]?.numberValue.map { Int($0) }
        consumptionState = offer["consumptionState"]?.stringValue
        isRental = offer["rentOfferDetails"] != nil
        preorderReleaseTime = offer["preorderOfferDetails"]?["preorderReleaseTime"]?.stringValue
    }
}

/// A one-time product purchase as the older `purchases.products.get` reports it.
///
/// Its states are integers. It is the one place `purchaseType` distinguishes a promo-code or
/// rewarded purchase from a test purchase.
public struct GooglePlayProductPurchase: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    public var productId: String? { string("productId") }
    public var orderId: String? { string("orderId") }
    public var purchaseTimeMillis: String? { string("purchaseTimeMillis") }
    public var regionCode: String? { string("regionCode") }
    public var quantity: Int? { json["quantity"]?.numberValue.map { Int($0) } }
    public var refundableQuantity: Int? { json["refundableQuantity"]?.numberValue.map { Int($0) } }
    /// 0 purchased, 1 canceled, 2 pending.
    public var purchaseState: Int? { json["purchaseState"]?.numberValue.map { Int($0) } }
    /// 0 yet to be consumed, 1 consumed.
    public var consumptionState: Int? { json["consumptionState"]?.numberValue.map { Int($0) } }
    /// 0 yet to be acknowledged, 1 acknowledged.
    public var acknowledgementState: Int? { json["acknowledgementState"]?.numberValue.map { Int($0) } }
    /// Set only outside the standard billing flow: 0 test, 1 promo, 2 rewarded.
    public var purchaseType: Int? { json["purchaseType"]?.numberValue.map { Int($0) } }

    /// ``purchaseState`` as a word.
    public var purchaseStateName: String? { purchaseState.map { Self.name($0, ["purchased", "canceled", "pending"]) } }
    /// ``consumptionState`` as a word.
    public var consumptionStateName: String? { consumptionState.map { Self.name($0, ["not consumed", "consumed"]) } }
    /// ``acknowledgementState`` as a word.
    public var acknowledgementStateName: String? {
        acknowledgementState.map { Self.name($0, ["not acknowledged", "acknowledged"]) }
    }
    /// ``purchaseType`` as a word; `nil` for a standard purchase.
    public var purchaseTypeName: String? { purchaseType.map { Self.name($0, ["test", "promo", "rewarded"]) } }

    private static func name(_ value: Int, _ names: [String]) -> String {
        names.indices.contains(value) ? names[value] : "unknown (\(value))"
    }
}

// MARK: - Subscription purchases

/// A subscription purchase (`purchases.subscriptionsv2.get`).
public struct GooglePlaySubscriptionPurchase: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    /// Such as `SUBSCRIPTION_STATE_ACTIVE`, `SUBSCRIPTION_STATE_CANCELED`, or `SUBSCRIPTION_STATE_EXPIRED`.
    public var subscriptionState: String? { string("subscriptionState") }
    public var acknowledgementState: String? { string("acknowledgementState") }
    /// When the subscription was granted; absent while it is pending.
    public var startTime: String? { string("startTime") }
    public var regionCode: String? { string("regionCode") }
    /// The state tag that defer, cancel, revoke, and plan transitions can be conditioned on.
    public var etag: String? { string("etag") }
    public var isTestPurchase: Bool { json["testPurchase"] != nil }
    /// The token of the purchase this one replaced (upgrade, downgrade, re-signup, top-up).
    public var linkedPurchaseToken: String? { string("linkedPurchaseToken") }
    /// When a paused subscription resumes.
    public var autoResumeTime: String? { json["pausedStateContext"]?["autoResumeTime"]?.stringValue }
    /// The order whose payment was declined, for a subscription in grace period or on hold.
    public var pendingOrderId: String? {
        (json["inGracePeriodStateContext"] ?? json["onHoldStateContext"])?["renewalDeclined"]?["pendingOrderId"]?.stringValue
    }
    public var cancellation: GooglePlaySubscriptionCancellation? {
        json["canceledStateContext"]?.objectValue.map(GooglePlaySubscriptionCancellation.init(json:))
    }
    public var lineItems: [GooglePlaySubscriptionPurchaseLineItem] {
        objects("lineItems").map(GooglePlaySubscriptionPurchaseLineItem.init(json:))
    }
    /// Whether the purchase carries account identifiers from the app (`externalAccountIdentifiers`).
    public var hasExternalAccountIdentifiers: Bool { json["externalAccountIdentifiers"] != nil }
    /// Whether the purchase carries a Subscribe with Google profile (name and email address).
    public var hasSubscribeWithGoogleInfo: Bool { json["subscribeWithGoogleInfo"] != nil }
}

/// Who canceled a subscription, and when.
public struct GooglePlaySubscriptionCancellation: Codable, Sendable, Equatable {
    /// `user`, `developer`, `system`, or `replacement`.
    public var initiator: String?
    /// When the user canceled; Google reports it only for a user cancellation.
    public var cancelTime: String?
    /// The reason the user picked in the cancellation survey, such as `CANCEL_SURVEY_REASON_COST_RELATED`.
    /// The free-text answer is not read here.
    public var surveyReason: String?

    public init(json: [String: GooglePlayJSON]) {
        let initiators = [
            ("userInitiatedCancellation", "user"), ("developerInitiatedCancellation", "developer"),
            ("systemInitiatedCancellation", "system"), ("replacementCancellation", "replacement"),
        ]
        initiator = initiators.first { json[$0.0] != nil }?.1
        let user = json["userInitiatedCancellation"]
        cancelTime = user?["cancelTime"]?.stringValue
        surveyReason = user?["cancelSurveyResult"]?["reason"]?.stringValue
    }
}

/// One item of a subscription purchase.
public struct GooglePlaySubscriptionPurchaseLineItem: Codable, Sendable, Equatable {
    public var productId: String?
    public var basePlanId: String?
    public var offerId: String?
    public var offerTags: [String]
    /// When access ends unless it renews.
    public var expiryTime: String?
    /// `autoRenewing` or `prepaid`.
    public var plan: String?
    public var autoRenewEnabled: Bool?
    /// The current recurring price, before discounts and tax.
    public var recurringPrice: GooglePlayMoney?
    public var latestSuccessfulOrderId: String?
    /// `basePrice`, `introductoryPrice`, `freeTrial`, or `prorationPeriod`.
    public var offerPhase: String?
    public var priceChangeState: String?
    public var priceChangeMode: String?
    public var priceChangeNewPrice: GooglePlayMoney?
    public var priceChangeTime: String?
    public var planTransition: GooglePlayPlanTransition?
    /// Offer ids a developer has targeted at this item.
    public var targetedOfferIds: [String]
    /// The product a deferred replacement will switch this item to.
    public var deferredReplacementProductId: String?
    /// Whether this item is scheduled to be removed at the next renewal.
    public var deferredRemoval: Bool
    /// After this time a prepaid plan can be topped up.
    public var allowExtendAfterTime: String?

    public init(json: [String: GooglePlayJSON]) {
        productId = json["productId"]?.stringValue
        let offer = json["offerDetails"]?.objectValue ?? [:]
        basePlanId = offer["basePlanId"]?.stringValue
        offerId = offer["offerId"]?.stringValue
        offerTags = (offer["offerTags"]?.arrayValue ?? []).compactMap(\.stringValue)
        expiryTime = json["expiryTime"]?.stringValue
        latestSuccessfulOrderId = json["latestSuccessfulOrderId"]?.stringValue
        let phase = json["offerPhase"]?.objectValue ?? [:]
        offerPhase = ["basePrice", "introductoryPrice", "freeTrial", "prorationPeriod"].first { phase[$0] != nil }
        if let renewing = json["autoRenewingPlan"]?.objectValue {
            plan = "autoRenewing"
            autoRenewEnabled = renewing["autoRenewEnabled"]?.boolValue
            recurringPrice = GooglePlayMoney(json: renewing["recurringPrice"])
            let change = renewing["priceChangeDetails"]
            priceChangeState = change?["priceChangeState"]?.stringValue
            priceChangeMode = change?["priceChangeMode"]?.stringValue
            priceChangeNewPrice = GooglePlayMoney(json: change?["newPrice"])
            priceChangeTime = change?["expectedNewPriceChargeTime"]?.stringValue
            planTransition = renewing["planTransitionDetails"]?.objectValue.map(GooglePlayPlanTransition.init(json:))
        } else if let prepaid = json["prepaidPlan"]?.objectValue {
            plan = "prepaid"
            allowExtendAfterTime = prepaid["allowExtendAfterTime"]?.stringValue
        }
        targetedOfferIds = (json["developerTargetedOffers"]?.arrayValue ?? []).compactMap { $0["offerId"]?.stringValue }
        deferredReplacementProductId = json["deferredItemReplacement"]?["productId"]?.stringValue
        deferredRemoval = json["deferredItemRemoval"] != nil
    }
}

/// A plan transition scheduled on a subscription item.
public struct GooglePlayPlanTransition: Codable, Sendable, Equatable {
    /// The product, base plan, and offer the item moves to.
    public var productId: String?
    public var basePlanId: String?
    public var offerId: String?
    /// `SCHEDULED`, `IN_PROGRESS`, `COMPLETED`, or `CANCELED`.
    public var transitionState: String?
    public var expectedTransitionTime: String?
    public var price: GooglePlayMoney?

    public init(json: [String: GooglePlayJSON]) {
        productId = json["productId"]?.stringValue
        basePlanId = json["basePlanId"]?.stringValue
        offerId = json["offerId"]?.stringValue
        let info = json["transitionInfo"]
        transitionState = info?["transitionState"]?.stringValue
        expectedTransitionTime = info?["expectedTransitionTime"]?.stringValue
        price = GooglePlayMoney(json: info?["price"])
    }
}

/// How `purchases.subscriptionsv2.cancel` cancels.
public enum GooglePlaySubscriptionCancellationType: String, Codable, Sendable, CaseIterable {
    /// As if the user canceled: renewals stop, access lasts until the paid period ends.
    case userRequestedStopRenewals = "USER_REQUESTED_STOP_RENEWALS"
    /// Stops future payments, including the remaining payments of an installment plan.
    case developerRequestedStopPayments = "DEVELOPER_REQUESTED_STOP_PAYMENTS"
}

/// What `purchases.subscriptionsv2.revoke` refunds.
public enum GooglePlayRevocationRefund: Sendable, Equatable {
    /// The full amount of the latest charge on each item.
    case full
    /// The share of the latest charge for the time remaining.
    case prorated
    /// Only the given item of a subscription with add-ons.
    case item(productId: String)
}

/// The new expiry time of each item after `purchases.subscriptionsv2.defer`.
public struct GooglePlaySubscriptionDeferral: Codable, Sendable, Equatable {
    public struct Item: Codable, Sendable, Equatable {
        public let productId: String?
        public let expiryTime: String?
    }

    public let itemExpiryTimeDetails: [Item]?
}

/// The new expiry time after the older `purchases.subscriptions.defer`.
public struct GooglePlayLegacySubscriptionDeferral: Codable, Sendable, Equatable {
    /// Milliseconds since the epoch, as a decimal string.
    public let newExpiryTimeMillis: String?
}

/// How a scheduled plan transition behaves.
public enum GooglePlayPlanTransitionMode: String, Sendable, CaseIterable {
    /// The transition cannot be canceled once scheduled.
    case definite
    /// The transition can be canceled with `cancelPlanTransition`.
    case tentative
}

// MARK: - Voided purchases

/// A purchase that was canceled, refunded, or charged back (`purchases.voidedpurchases.list`).
public struct GooglePlayVoidedPurchase: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    public var orderId: String? { string("orderId") }
    public var purchaseToken: String? { string("purchaseToken") }
    public var purchaseTimeMillis: String? { string("purchaseTimeMillis") }
    public var voidedTimeMillis: String? { string("voidedTimeMillis") }
    /// 0 user, 1 developer, 2 Google.
    public var voidedSource: Int? { json["voidedSource"]?.numberValue.map { Int($0) } }
    /// 0 other, 1 remorse, 2 not received, 3 defective, 4 accidental purchase, 5 fraud,
    /// 6 friendly fraud, 7 chargeback, 8 unacknowledged purchase.
    public var voidedReason: Int? { json["voidedReason"]?.numberValue.map { Int($0) } }
    /// For a quantity-based partial refund, how many items were refunded.
    public var voidedQuantity: Int? { json["voidedQuantity"]?.numberValue.map { Int($0) } }

    /// ``voidedSource`` as a word.
    public var voidedSourceName: String? { voidedSource.map { Self.name($0, Self.sources) } }
    /// ``voidedReason`` as a word.
    public var voidedReasonName: String? { voidedReason.map { Self.name($0, Self.reasons) } }

    private static let sources = ["user", "developer", "google"]
    private static let reasons = [
        "other", "remorse", "not_received", "defective", "accidental_purchase", "fraud", "friendly_fraud", "chargeback",
        "unacknowledged_purchase",
    ]

    private static func name(_ value: Int, _ names: [String]) -> String {
        names.indices.contains(value) ? names[value] : "unknown (\(value))"
    }
}

/// One page of voided purchases.
public struct GooglePlayVoidedPurchasesPage: Codable, Sendable {
    public let voidedPurchases: [GooglePlayVoidedPurchase]
    /// Pass back as `pageToken` for the next page; `nil` on the last page.
    public let nextPageToken: String?

    public init(voidedPurchases: [GooglePlayVoidedPurchase], nextPageToken: String?) {
        self.voidedPurchases = voidedPurchases
        self.nextPageToken = nextPageToken
    }
}

/// The filters and paging of `purchases.voidedpurchases.list`.
public struct GooglePlayVoidedPurchasesQuery: Sendable, Equatable {
    /// Oldest time, in milliseconds since the epoch, at which a record was seen as voided. Google
    /// defaults to 30 days ago and accepts nothing older.
    public var startTimeMillis: Int64?
    /// Newest such time; defaults to now.
    public var endTimeMillis: Int64?
    /// Include voided subscription purchases as well as one-time ones (Google's `type=1`).
    public var includeSubscriptions: Bool
    /// Include quantity-based partial refunds of multi-quantity purchases.
    public var includeQuantityBasedPartialRefund: Bool?
    /// How many to return per page (1-1000).
    public var maxResults: Int?
    /// A `nextPageToken` from a previous page.
    public var pageToken: String?
    /// The index of the first result, for indexed paging; not with `pageToken`.
    public var startIndex: Int?

    public init(
        startTimeMillis: Int64? = nil,
        endTimeMillis: Int64? = nil,
        includeSubscriptions: Bool = false,
        includeQuantityBasedPartialRefund: Bool? = nil,
        maxResults: Int? = nil,
        pageToken: String? = nil,
        startIndex: Int? = nil
    ) {
        self.startTimeMillis = startTimeMillis
        self.endTimeMillis = endTimeMillis
        self.includeSubscriptions = includeSubscriptions
        self.includeQuantityBasedPartialRefund = includeQuantityBasedPartialRefund
        self.maxResults = maxResults
        self.pageToken = pageToken
        self.startIndex = startIndex
    }
}

// MARK: - External transactions

/// A transaction made through an alternative billing system and reported to Google
/// (`externaltransactions`). Also the request body of `createexternaltransaction`.
public struct GooglePlayExternalTransaction: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    public var externalTransactionId: String? { string("externalTransactionId") }
    /// `TRANSACTION_REPORTED` or `TRANSACTION_CANCELED`.
    public var transactionState: String? { string("transactionState") }
    public var transactionTime: String? { string("transactionTime") }
    /// When Google was told about the transaction.
    public var createTime: String? { string("createTime") }
    public var originalPreTaxAmount: GooglePlayLegacyPrice? { Self.price(json["originalPreTaxAmount"]) }
    public var originalTaxAmount: GooglePlayLegacyPrice? { Self.price(json["originalTaxAmount"]) }
    /// The pre-tax amount after any refunds.
    public var currentPreTaxAmount: GooglePlayLegacyPrice? { Self.price(json["currentPreTaxAmount"]) }
    public var currentTaxAmount: GooglePlayLegacyPrice? { Self.price(json["currentTaxAmount"]) }
    public var isTestPurchase: Bool { json["testPurchase"] != nil }
    /// `oneTime` or `recurring`.
    public var kind: String? {
        json["oneTimeTransaction"] != nil ? "oneTime" : json["recurringTransaction"] != nil ? "recurring" : nil
    }
    /// For a recurring transaction, the id of the first transaction in the series.
    public var initialExternalTransactionId: String? {
        json["recurringTransaction"]?["initialExternalTransactionId"]?.stringValue
    }
    /// The user's tax region (ISO 3166-1 alpha-2). The administrative area is not read here.
    public var userRegionCode: String? { json["userTaxAddress"]?["regionCode"]?.stringValue }

    private static func price(_ value: GooglePlayJSON?) -> GooglePlayLegacyPrice? {
        guard let object = value?.objectValue else { return nil }
        return GooglePlayLegacyPrice(priceMicros: object["priceMicros"]?.stringValue, currency: object["currency"]?.stringValue)
    }
}

/// What `externaltransactions.refundexternaltransaction` refunds.
public enum GooglePlayExternalTransactionRefund: Sendable, Equatable {
    /// The whole remaining amount.
    case full
    /// Part of it. `refundId` must be unique among this transaction's refunds; a second refund
    /// with the same id fails.
    case partial(refundId: String, preTaxAmount: GooglePlayLegacyPrice)
}
