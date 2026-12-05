import Foundation
import GooglePlayKit

/// The `structuredContent` payloads of the purchase and order tools.
///
/// Unlike the catalog payloads these do not carry Google's resources whole: orders and purchases
/// hold personal data. Each payload keeps what a support question needs (states, products, times,
/// prices, the buyer's country) and leaves out the buyer's postal code and state, email address,
/// names, profile ids, obfuscated account ids, the cancellation survey's free text, and developer
/// payloads. A token of a purchase other than the one asked about is shortened.
extension ToolOutput {

    struct Orders: Codable {
        let packageName: String
        let orders: [Order]
    }

    struct Order: Codable {
        let orderId: String?
        /// The token of the order's purchase, for a follow-up purchase lookup.
        let purchaseToken: String?
        let state: String?
        let createTime: String?
        let lastEventTime: String?
        let salesChannel: String?
        let buyerCountry: String?
        let total: GooglePlayMoney?
        let tax: GooglePlayMoney?
        let developerRevenueInBuyerCurrency: GooglePlayMoney?
        let taxInclusive: Bool?
        let lineItems: [GooglePlayOrderLineItem]
        let history: GooglePlayOrderHistory

        init(_ order: GooglePlayOrder) {
            orderId = order.orderId
            purchaseToken = order.purchaseToken
            state = order.state
            createTime = order.createTime
            lastEventTime = order.lastEventTime
            salesChannel = order.salesChannel
            buyerCountry = order.buyerCountry
            total = order.total
            tax = order.tax
            developerRevenueInBuyerCurrency = order.developerRevenueInBuyerCurrency
            taxInclusive = order.taxInclusive
            lineItems = order.lineItems
            history = order.history
        }
    }

    struct ProductPurchase: Codable {
        let packageName: String
        /// `productsv2` (Google's current method) or `products` (the older one).
        let api: String
        let orderId: String?
        let purchaseState: String?
        let acknowledgementState: String?
        /// When the purchase completed (v2), or was made (v1), as an RFC 3339 time.
        let purchaseTime: String?
        let regionCode: String?
        let testPurchase: Bool
        /// v1 only: `test`, `promo`, or `rewarded`; absent for a standard purchase.
        var purchaseType: String? = nil
        /// v1 only, where the purchase has one product.
        var productId: String? = nil
        var quantity: Int? = nil
        var refundableQuantity: Int? = nil
        var consumptionState: String? = nil
        /// v2 only: one entry per product.
        var lineItems: [GooglePlayProductPurchaseLineItem]? = nil
    }

    struct SubscriptionPurchase: Codable {
        let packageName: String
        let subscriptionState: String?
        let acknowledgementState: String?
        let startTime: String?
        let regionCode: String?
        let testPurchase: Bool
        /// Pass to defer (required there), cancel, revoke, or a plan transition to act only on
        /// this state of the subscription.
        let etag: String?
        /// A prefix of the token of the purchase this one replaced.
        let linkedPurchaseToken: String?
        let autoResumeTime: String?
        let pendingOrderId: String?
        let cancellation: GooglePlaySubscriptionCancellation?
        let lineItems: [GooglePlaySubscriptionPurchaseLineItem]
        /// Personal fields Google returned that this payload leaves out.
        let omittedFields: [String]
    }

    struct VoidedPurchases: Codable {
        let packageName: String
        let voidedPurchases: [VoidedPurchase]
        let nextPageToken: String?
    }

    struct VoidedPurchase: Codable {
        let orderId: String?
        /// The purchase's token, for a follow-up purchase lookup.
        let purchaseToken: String?
        let purchaseTime: String?
        let voidedTime: String?
        let voidedSource: String?
        let voidedReason: String?
        let voidedQuantity: Int?
    }

    struct ExternalTransaction: Codable {
        let packageName: String
        let externalTransactionId: String?
        let transactionState: String?
        /// `oneTime` or `recurring`.
        let kind: String?
        let transactionTime: String?
        let createTime: String?
        let originalPreTaxAmount: GooglePlayLegacyPrice?
        let originalTaxAmount: GooglePlayLegacyPrice?
        let currentPreTaxAmount: GooglePlayLegacyPrice?
        let currentTaxAmount: GooglePlayLegacyPrice?
        let testPurchase: Bool
        let initialExternalTransactionId: String?
        let userRegionCode: String?

        init(packageName: String, _ transaction: GooglePlayExternalTransaction) {
            self.packageName = packageName
            externalTransactionId = transaction.externalTransactionId
            transactionState = transaction.transactionState
            kind = transaction.kind
            transactionTime = transaction.transactionTime
            createTime = transaction.createTime
            originalPreTaxAmount = transaction.originalPreTaxAmount
            originalTaxAmount = transaction.originalTaxAmount
            currentPreTaxAmount = transaction.currentPreTaxAmount
            currentTaxAmount = transaction.currentTaxAmount
            testPurchase = transaction.isTestPurchase
            initialExternalTransactionId = transaction.initialExternalTransactionId
            userRegionCode = transaction.userRegionCode
        }
    }

    /// What a purchase, order, or external transaction write did. None is edit-scoped: the change
    /// applied when Google accepted it.
    struct PurchaseWrite: Codable {
        let packageName: String
        /// `order`, `productPurchase`, `subscriptionPurchase`, or `externalTransaction`.
        let resource: String
        let action: String
        /// The identifiers the write addressed. Purchase tokens appear only as a prefix.
        var ids: [String: String]
        /// False only for a deferral checked with `validateOnly`, which changes nothing.
        var applied = true
        var deferral: GooglePlaySubscriptionDeferral? = nil
        var planTransition: GooglePlayPlanTransition? = nil
        var externalTransaction: ExternalTransaction? = nil
    }
}
