import GooglePlayKit

/// The `structuredContent` payloads of the product catalog tools. Each carries the full
/// resources as Google returned them; the text summarizes.
extension ToolOutput {
    struct Subscriptions: Codable {
        let packageName: String
        let subscriptions: [GooglePlaySubscription]
        let nextPageToken: String?
        /// `productId/basePlanId` to offer count; absent when counts were not read.
        let offerCounts: [String: Int]?
        /// False when the app had more offers than were read, so counts are lower bounds.
        let offerCountsComplete: Bool?
    }

    struct SubscriptionOffers: Codable {
        let packageName: String
        let productId: String
        let basePlanId: String
        let offers: [GooglePlaySubscriptionOffer]
        let nextPageToken: String?
    }

    struct OneTimeProducts: Codable {
        let packageName: String
        let oneTimeProducts: [GooglePlayOneTimeProduct]
        let nextPageToken: String?
    }

    struct OneTimeProductOffers: Codable {
        let packageName: String
        let productId: String
        let purchaseOptionId: String
        let offers: [GooglePlayOneTimeProductOffer]
        let nextPageToken: String?
    }

    struct InAppProducts: Codable {
        let packageName: String
        /// Always `inappproducts`: the older managed-product API.
        let api: String
        let inAppProducts: [GooglePlayInAppProduct]
        let nextPageToken: String?
    }

    struct ConvertedPrices: Codable {
        let packageName: String
        /// The price that was converted.
        let price: GooglePlayMoney
        let productTaxCategoryCode: String?
        /// The regions version the prices were generated for.
        let regionsVersion: String?
        /// Region code to converted price, every region Google returned.
        let convertedRegionPrices: [String: GooglePlayConvertedRegionPrice]
        let convertedOtherRegionsPrice: GooglePlayConvertedOtherRegionsPrice?
    }

    /// What a product catalog write did. Catalog writes are not edit-scoped: there is no
    /// `editId`, and the change applied when Google accepted it.
    struct CatalogWrite: Codable {
        let packageName: String
        /// `subscription`, `basePlan`, `subscriptionOffer`, `oneTimeProduct`, `purchaseOptions`,
        /// `oneTimeProductOffer`, or `inAppProduct`.
        let resource: String
        let action: String
        /// The identifiers the write addressed, such as `productId` and `basePlanId`.
        let ids: [String: String]
        /// The field mask sent, for an update.
        var updateMask: String? = nil
        var regionsVersion: String? = nil
        /// Identifiers deleted, or whose state changed, by a write on several items.
        var affectedIds: [String]? = nil
        var subscription: GooglePlaySubscription? = nil
        var subscriptionOffer: GooglePlaySubscriptionOffer? = nil
        var oneTimeProduct: GooglePlayOneTimeProduct? = nil
        var oneTimeProductOffer: GooglePlayOneTimeProductOffer? = nil
        var inAppProduct: GooglePlayInAppProduct? = nil
        var regionalPriceMigrations: [GooglePlayRegionalPriceMigration]? = nil
        /// For a delete: `deleted` when Google confirmed it, or `notFoundOnRetry` when a retry after a
        /// transient error answered 404, so the resource was either deleted by the first attempt or
        /// never existed.
        var deleteOutcome: GooglePlayDeleteOutcome? = nil
    }
}
