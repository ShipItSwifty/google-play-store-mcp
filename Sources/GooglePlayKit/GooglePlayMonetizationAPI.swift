import Foundation
import GoogleAuthKit
import Logging

private let monetizationLogger = Logger(label: "GooglePlayKit.Monetization")

/// The product catalog: subscriptions with their base plans and offers, one-time products with
/// their purchase options and offers, the older in-app products, and regional price conversion.
///
/// None of these are edit-scoped. Every write takes effect as soon as Google accepts it, with no
/// edit to commit and nothing to roll back. Changes reach buyers within minutes by default;
/// ``GooglePlayLatencyTolerance/latencyTolerant`` trades that for throughput.
///
/// Identifiers placed in a path go through ``monetizationSegment(_:name:)``. Writes that are
/// `POST` or `PATCH` are never retried; `GET`, `PUT`, and `DELETE` are, under the client's
/// retry policy. Several reads here are `POST`s (`convertRegionPrices`, the offer `batchGet`s)
/// and are therefore never retried either.
extension GooglePlayClient {

    /// The most items one batch request may carry, per Google's discovery document.
    public static let monetizationBatchLimit = 100

    /// The largest page a catalog list asks Google for. Google coerces anything above to 1000.
    public static let monetizationMaxPageSize = 1_000

    /// The wildcard Google accepts for a parent id when listing offers across parents.
    public static let allParents = "-"

    // MARK: - Paths and queries

    /// `value` as one path segment for a product, base plan, purchase option, offer id, or SKU.
    ///
    /// On top of ``pathSegment(_:name:)``, a `:` is refused: none of these ids may contain one,
    /// and in a resource path it would start a custom method such as `:archive`.
    public static func monetizationSegment(_ value: String, name: String) throws -> String {
        guard !value.contains(":") else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: \(name) '\(value)' cannot contain ':'.")
        }
        return try pathSegment(value, name: name)
    }

    /// The characters a query value keeps as-is.
    private static let queryValueAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// `?name=value&…` for the present items, values strictly percent-encoded, or empty.
    static func catalogQuery(_ items: [(String, String?)]) -> String {
        let pairs = items.compactMap { name, value in
            value.map { "\(name)=\($0.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? "")" }
        }
        return pairs.isEmpty ? "" : "?" + pairs.joined(separator: "&")
    }

    private func appPath(_ packageName: String, _ rest: String) -> String {
        "/applications/\(packageName)\(rest)"
    }

    func subscriptionPath(_ packageName: String, _ productId: String) throws -> String {
        appPath(packageName, "/subscriptions/" + (try Self.monetizationSegment(productId, name: "productId")))
    }

    func basePlanPath(_ packageName: String, _ productId: String, _ basePlanId: String) throws -> String {
        try subscriptionPath(packageName, productId) + "/basePlans/"
            + Self.monetizationSegment(basePlanId, name: "basePlanId")
    }

    func subscriptionOffersPath(_ packageName: String, _ productId: String, _ basePlanId: String) throws -> String {
        try basePlanPath(packageName, productId, basePlanId) + "/offers"
    }

    func subscriptionOfferPath(
        _ packageName: String, _ productId: String, _ basePlanId: String, _ offerId: String
    ) throws -> String {
        try subscriptionOffersPath(packageName, productId, basePlanId) + "/"
            + Self.monetizationSegment(offerId, name: "offerId")
    }

    func oneTimeProductPath(_ packageName: String, _ productId: String) throws -> String {
        appPath(packageName, "/oneTimeProducts/" + (try Self.monetizationSegment(productId, name: "productId")))
    }

    func purchaseOptionOffersPath(_ packageName: String, _ productId: String, _ purchaseOptionId: String) throws -> String {
        try oneTimeProductPath(packageName, productId) + "/purchaseOptions/"
            + Self.monetizationSegment(purchaseOptionId, name: "purchaseOptionId") + "/offers"
    }

    func inAppProductPath(_ packageName: String, _ sku: String) throws -> String {
        appPath(packageName, "/inappproducts/" + (try Self.monetizationSegment(sku, name: "sku")))
    }

    /// Fails unless `ids` is non-empty, at most ``monetizationBatchLimit`` long, free of repeats,
    /// and each id can be a path segment.
    static func validateBatchIds(_ ids: [String], name: String) throws {
        guard !ids.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: no \(name) values given")
        }
        guard ids.count <= monetizationBatchLimit else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: \(ids.count) \(name) values given; at most \(monetizationBatchLimit) per request")
        }
        guard Set(ids).count == ids.count else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: a \(name) appears more than once")
        }
        for id in ids { _ = try monetizationSegment(id, name: name) }
    }

    /// Fails unless `pageSize`, when given, is between 1 and ``monetizationMaxPageSize``.
    private static func validatePageSize(_ pageSize: Int?) throws {
        if let pageSize, !(1...monetizationMaxPageSize).contains(pageSize) {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: pageSize must be between 1 and \(monetizationMaxPageSize), got \(pageSize)")
        }
    }

    /// Fails when a required string is empty.
    private static func requireValue(_ value: String, name: String) throws {
        guard !value.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: \(name) is required")
        }
    }

    /// Runs one catalog request, logging before, after, and on failure.
    private func logged<T>(_ description: String, _ body: () async throws -> T) async throws -> T {
        monetizationLogger.info("\(description)")
        do {
            let result = try await body()
            monetizationLogger.info("Done: \(description)")
            return result
        } catch {
            monetizationLogger.error("Failed: \(description): \(error.localizedDescription)")
            throw error
        }
    }

    // MARK: - Region prices

    /// Converts one price into every region's local price (`monetization.convertRegionPrices`),
    /// using today's exchange rates and each country's pricing patterns.
    ///
    /// A `POST` that only reads: it changes nothing, and like every `POST` it is never retried.
    /// Google may answer `400 FAILED_PRECONDITION` when the app cannot convert prices, for example
    /// when the developer account has no payments profile.
    public func convertRegionPrices(
        packageName: String,
        price: GooglePlayMoney,
        productTaxCategoryCode: String? = nil
    ) async throws -> GooglePlayConvertedRegionPrices {
        try await logged("Converting a \(price.currencyCode ?? "?") price to region prices for \(packageName)") {
            try await post(
                appPath(packageName, "/pricing:convertRegionPrices"),
                body: ConvertRegionPricesBody(price: price, productTaxCategoryCode: productTaxCategoryCode))
        }
    }

    // MARK: - Subscriptions

    /// One page of the app's subscriptions (`monetization.subscriptions.list`).
    public func listSubscriptions(
        packageName: String, pageSize: Int? = nil, pageToken: String? = nil
    ) async throws -> GooglePlayCatalogPage<GooglePlaySubscription> {
        try Self.validatePageSize(pageSize)
        let query = Self.catalogQuery([("pageSize", pageSize.map(String.init)), ("pageToken", pageToken)])
        let response: SubscriptionsResponse = try await logged("Listing subscriptions for \(packageName)") {
            try await get(appPath(packageName, "/subscriptions\(query)"))
        }
        return GooglePlayCatalogPage(items: response.subscriptions ?? [], nextPageToken: response.nextPageToken.nonEmpty)
    }

    /// One subscription (`monetization.subscriptions.get`).
    public func getSubscription(packageName: String, productId: String) async throws -> GooglePlaySubscription {
        try await logged("Reading subscription \(productId) for \(packageName)") {
            try await get(try subscriptionPath(packageName, productId))
        }
    }

    /// Up to 100 subscriptions, in the order asked (`monetization.subscriptions.batchGet`).
    public func getSubscriptions(packageName: String, productIds: [String]) async throws -> [GooglePlaySubscription] {
        try Self.validateBatchIds(productIds, name: "productId")
        let query = Self.catalogQuery(productIds.map { ("productIds", $0) })
        let response: SubscriptionsResponse = try await logged("Reading \(productIds.count) subscriptions for \(packageName)") {
            try await get(appPath(packageName, "/subscriptions:batchGet\(query)"))
        }
        return response.subscriptions ?? []
    }

    /// Creates a subscription (`monetization.subscriptions.create`). New base plans start as drafts.
    public func createSubscription(
        packageName: String,
        productId: String,
        subscription: GooglePlaySubscription,
        regionsVersion: String
    ) async throws -> GooglePlaySubscription {
        _ = try Self.monetizationSegment(productId, name: "productId")
        try Self.requireValue(regionsVersion, name: "regionsVersion")
        let query = Self.catalogQuery([("productId", productId), ("regionsVersion.version", regionsVersion)])
        return try await logged("Creating subscription \(productId) for \(packageName)") {
            try await post(appPath(packageName, "/subscriptions\(query)"), body: subscription)
        }
    }

    /// Changes the fields named in `updateMask` (`monetization.subscriptions.patch`). Base plans
    /// are added, changed, and removed through the `basePlans` field. Never retried.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - productId: The subscription's product id, such as `premium_monthly`.
    ///   - subscription: The subscription, with every field `updateMask` names set to its new value.
    ///   - updateMask: The fields to change, comma-separated, such as `listings,basePlans`.
    ///     Required.
    ///   - regionsVersion: The regions version the prices are given for, such as `2022/02`.
    ///     Required.
    ///   - allowMissing: Create the subscription if it does not exist; Google then ignores
    ///     `updateMask`.
    ///   - latencyTolerance: How quickly the change must reach buyers. `nil` leaves Google's
    ///     default, ``GooglePlayLatencyTolerance/latencySensitive``.
    public func patchSubscription(
        packageName: String,
        productId: String,
        subscription: GooglePlaySubscription,
        updateMask: String,
        regionsVersion: String,
        allowMissing: Bool? = nil,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws -> GooglePlaySubscription {
        try Self.requireValue(updateMask, name: "updateMask")
        try Self.requireValue(regionsVersion, name: "regionsVersion")
        let query = Self.catalogQuery([
            ("updateMask", updateMask), ("regionsVersion.version", regionsVersion),
            ("allowMissing", allowMissing.map { String($0) }), ("latencyTolerance", latencyTolerance?.rawValue),
        ])
        let path = try subscriptionPath(packageName, productId) + query
        return try await logged("Updating subscription \(productId) (\(updateMask)) for \(packageName)") {
            try await patch(path, body: subscription)
        }
    }

    /// Deletes a subscription (`monetization.subscriptions.delete`). Google allows it only for a
    /// subscription that has never had a published base plan.
    public func deleteSubscription(packageName: String, productId: String) async throws {
        let path = try subscriptionPath(packageName, productId)
        try await logged("Deleting subscription \(productId) for \(packageName)") { try await delete(path) }
    }

    // MARK: - Base plans

    /// Activates a base plan, making it available to new subscribers
    /// (`monetization.subscriptions.basePlans.activate`). Returns the whole subscription.
    public func activateBasePlan(
        packageName: String, productId: String, basePlanId: String,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws -> GooglePlaySubscription {
        try await changeBasePlan("activate", packageName, productId, basePlanId, latencyTolerance)
    }

    /// Deactivates a base plan: new subscribers can no longer choose it, existing ones keep it
    /// (`monetization.subscriptions.basePlans.deactivate`). Returns the whole subscription.
    public func deactivateBasePlan(
        packageName: String, productId: String, basePlanId: String,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws -> GooglePlaySubscription {
        try await changeBasePlan("deactivate", packageName, productId, basePlanId, latencyTolerance)
    }

    private func changeBasePlan(
        _ verb: String, _ packageName: String, _ productId: String, _ basePlanId: String,
        _ latencyTolerance: GooglePlayLatencyTolerance?
    ) async throws -> GooglePlaySubscription {
        let path = try basePlanPath(packageName, productId, basePlanId) + ":\(verb)"
        let body = CatalogIDsBody(
            packageName: packageName, productId: productId, basePlanId: basePlanId, latencyTolerance: latencyTolerance)
        return try await logged("Base plan \(verb): \(productId)/\(basePlanId) for \(packageName)") {
            try await post(path, body: body)
        }
    }

    /// Deletes a draft base plan (`monetization.subscriptions.basePlans.delete`). Irreversible.
    public func deleteBasePlan(packageName: String, productId: String, basePlanId: String) async throws {
        let path = try basePlanPath(packageName, productId, basePlanId)
        try await logged("Deleting base plan \(productId)/\(basePlanId) for \(packageName)") { try await delete(path) }
    }

    /// Moves subscribers in legacy price cohorts to the base plan's current price, per region
    /// (`monetization.subscriptions.basePlans.migratePrices`). Google notifies the affected
    /// subscribers. Never retried.
    public func migrateBasePlanPrices(
        packageName: String,
        productId: String,
        basePlanId: String,
        regionalPriceMigrations: [GooglePlayRegionalPriceMigration],
        regionsVersion: String,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws {
        guard !regionalPriceMigrations.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: no regional price migrations given")
        }
        try Self.requireValue(regionsVersion, name: "regionsVersion")
        let path = try basePlanPath(packageName, productId, basePlanId) + ":migratePrices"
        let body = MigratePricesBody(
            packageName: packageName, productId: productId, basePlanId: basePlanId,
            regionalPriceMigrations: regionalPriceMigrations,
            regionsVersion: GooglePlayRegionsVersion(version: regionsVersion), latencyTolerance: latencyTolerance)
        let description =
            "Migrating prices of \(productId)/\(basePlanId) in \(regionalPriceMigrations.count) regions for \(packageName)"
        try await logged(description) { try await postExpectingNoContent(path, body: body) }
    }

    // MARK: - Subscription offers

    /// One page of offers (`monetization.subscriptions.basePlans.offers.list`). Pass
    /// ``allParents`` as `basePlanId` for every base plan of a subscription, and as both ids for
    /// every offer of the app.
    public func listSubscriptionOffers(
        packageName: String,
        productId: String,
        basePlanId: String,
        pageSize: Int? = nil,
        pageToken: String? = nil
    ) async throws -> GooglePlayCatalogPage<GooglePlaySubscriptionOffer> {
        try Self.validatePageSize(pageSize)
        if productId == Self.allParents, basePlanId != Self.allParents {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: basePlanId must be '-' when productId is '-'")
        }
        let query = Self.catalogQuery([("pageSize", pageSize.map(String.init)), ("pageToken", pageToken)])
        let path = try subscriptionOffersPath(packageName, productId, basePlanId) + query
        let response: SubscriptionOffersResponse = try await logged(
            "Listing offers of \(productId)/\(basePlanId) for \(packageName)"
        ) { try await get(path) }
        return GooglePlayCatalogPage(
            items: response.subscriptionOffers ?? [], nextPageToken: response.nextPageToken.nonEmpty)
    }

    /// One offer (`monetization.subscriptions.basePlans.offers.get`).
    public func getSubscriptionOffer(
        packageName: String, productId: String, basePlanId: String, offerId: String
    ) async throws -> GooglePlaySubscriptionOffer {
        let path = try subscriptionOfferPath(packageName, productId, basePlanId, offerId)
        return try await logged("Reading offer \(productId)/\(basePlanId)/\(offerId) for \(packageName)") {
            try await get(path)
        }
    }

    /// Up to 100 offers of one base plan, in the order asked
    /// (`monetization.subscriptions.basePlans.offers.batchGet`). A `POST` that only reads; never
    /// retried.
    public func getSubscriptionOffers(
        packageName: String, productId: String, basePlanId: String, offerIds: [String]
    ) async throws -> [GooglePlaySubscriptionOffer] {
        try Self.validateBatchIds(offerIds, name: "offerId")
        let path = try subscriptionOffersPath(packageName, productId, basePlanId) + ":batchGet"
        let body = BatchBody(
            requests: offerIds.map {
                CatalogIDsBody(packageName: packageName, productId: productId, basePlanId: basePlanId, offerId: $0)
            })
        let response: SubscriptionOffersResponse = try await logged(
            "Reading \(offerIds.count) offers of \(productId)/\(basePlanId) for \(packageName)"
        ) { try await post(path, body: body) }
        return response.subscriptionOffers ?? []
    }

    /// Creates a draft offer on an auto-renewing base plan
    /// (`monetization.subscriptions.basePlans.offers.create`).
    public func createSubscriptionOffer(
        packageName: String,
        productId: String,
        basePlanId: String,
        offerId: String,
        offer: GooglePlaySubscriptionOffer,
        regionsVersion: String
    ) async throws -> GooglePlaySubscriptionOffer {
        _ = try Self.monetizationSegment(offerId, name: "offerId")
        try Self.requireValue(regionsVersion, name: "regionsVersion")
        let query = Self.catalogQuery([("offerId", offerId), ("regionsVersion.version", regionsVersion)])
        let path = try subscriptionOffersPath(packageName, productId, basePlanId) + query
        return try await logged("Creating offer \(productId)/\(basePlanId)/\(offerId) for \(packageName)") {
            try await post(path, body: offer)
        }
    }

    /// Changes the fields named in `updateMask`
    /// (`monetization.subscriptions.basePlans.offers.patch`). Never retried.
    public func patchSubscriptionOffer(
        packageName: String,
        productId: String,
        basePlanId: String,
        offerId: String,
        offer: GooglePlaySubscriptionOffer,
        updateMask: String,
        regionsVersion: String,
        allowMissing: Bool? = nil,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws -> GooglePlaySubscriptionOffer {
        try Self.requireValue(updateMask, name: "updateMask")
        try Self.requireValue(regionsVersion, name: "regionsVersion")
        let query = Self.catalogQuery([
            ("updateMask", updateMask), ("regionsVersion.version", regionsVersion),
            ("allowMissing", allowMissing.map { String($0) }), ("latencyTolerance", latencyTolerance?.rawValue),
        ])
        let path = try subscriptionOfferPath(packageName, productId, basePlanId, offerId) + query
        return try await logged("Updating offer \(productId)/\(basePlanId)/\(offerId) (\(updateMask)) for \(packageName)") {
            try await patch(path, body: offer)
        }
    }

    /// Deletes a draft offer (`monetization.subscriptions.basePlans.offers.delete`). Irreversible.
    public func deleteSubscriptionOffer(
        packageName: String, productId: String, basePlanId: String, offerId: String
    ) async throws {
        let path = try subscriptionOfferPath(packageName, productId, basePlanId, offerId)
        try await logged("Deleting offer \(productId)/\(basePlanId)/\(offerId) for \(packageName)") {
            try await delete(path)
        }
    }

    /// Activates an offer for eligible new subscribers
    /// (`monetization.subscriptions.basePlans.offers.activate`).
    public func activateSubscriptionOffer(
        packageName: String, productId: String, basePlanId: String, offerId: String,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws -> GooglePlaySubscriptionOffer {
        try await changeSubscriptionOffer("activate", packageName, productId, basePlanId, offerId, latencyTolerance)
    }

    /// Deactivates an offer: new subscribers can no longer get it, existing ones keep it
    /// (`monetization.subscriptions.basePlans.offers.deactivate`).
    public func deactivateSubscriptionOffer(
        packageName: String, productId: String, basePlanId: String, offerId: String,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws -> GooglePlaySubscriptionOffer {
        try await changeSubscriptionOffer("deactivate", packageName, productId, basePlanId, offerId, latencyTolerance)
    }

    private func changeSubscriptionOffer(
        _ verb: String, _ packageName: String, _ productId: String, _ basePlanId: String, _ offerId: String,
        _ latencyTolerance: GooglePlayLatencyTolerance?
    ) async throws -> GooglePlaySubscriptionOffer {
        let path = try subscriptionOfferPath(packageName, productId, basePlanId, offerId) + ":\(verb)"
        let body = CatalogIDsBody(
            packageName: packageName, productId: productId, basePlanId: basePlanId, offerId: offerId,
            latencyTolerance: latencyTolerance)
        return try await logged("Offer \(verb): \(productId)/\(basePlanId)/\(offerId) for \(packageName)") {
            try await post(path, body: body)
        }
    }

    /// Counts the offers on each base plan, reading at most `maxPages` pages of 1000.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - productId: One subscription, or ``allParents`` for every subscription.
    ///   - maxPages: The most pages to read; a value below 1 reads one. When offers remain after
    ///     the last page read, the result is marked incomplete.
    public func countSubscriptionOffers(
        packageName: String, productId: String = GooglePlayClient.allParents, maxPages: Int = 5
    ) async throws -> GooglePlayOfferCounts {
        var counts: [String: Int] = [:]
        var token: String?
        for _ in 0..<max(1, maxPages) {
            let page = try await listSubscriptionOffers(
                packageName: packageName, productId: productId, basePlanId: Self.allParents,
                pageSize: Self.monetizationMaxPageSize, pageToken: token)
            for offer in page.items {
                counts["\(offer.productId ?? "?")/\(offer.basePlanId ?? "?")", default: 0] += 1
            }
            token = page.nextPageToken
            if token == nil { return GooglePlayOfferCounts(counts: counts, complete: true) }
        }
        return GooglePlayOfferCounts(counts: counts, complete: false)
    }

    // MARK: - One-time products

    /// One page of the app's one-time products (`monetization.onetimeproducts.list`).
    public func listOneTimeProducts(
        packageName: String, pageSize: Int? = nil, pageToken: String? = nil
    ) async throws -> GooglePlayCatalogPage<GooglePlayOneTimeProduct> {
        try Self.validatePageSize(pageSize)
        let query = Self.catalogQuery([("pageSize", pageSize.map(String.init)), ("pageToken", pageToken)])
        let response: OneTimeProductsResponse = try await logged("Listing one-time products for \(packageName)") {
            try await get(appPath(packageName, "/oneTimeProducts\(query)"))
        }
        return GooglePlayCatalogPage(items: response.oneTimeProducts ?? [], nextPageToken: response.nextPageToken.nonEmpty)
    }

    /// One one-time product (`monetization.onetimeproducts.get`).
    public func getOneTimeProduct(packageName: String, productId: String) async throws -> GooglePlayOneTimeProduct {
        let path = try oneTimeProductPath(packageName, productId)
        return try await logged("Reading one-time product \(productId) for \(packageName)") { try await get(path) }
    }

    /// Up to 100 one-time products, in the order asked (`monetization.onetimeproducts.batchGet`).
    public func getOneTimeProducts(packageName: String, productIds: [String]) async throws -> [GooglePlayOneTimeProduct] {
        try Self.validateBatchIds(productIds, name: "productId")
        let query = Self.catalogQuery(productIds.map { ("productIds", $0) })
        let response: OneTimeProductsResponse = try await logged(
            "Reading \(productIds.count) one-time products for \(packageName)"
        ) { try await get(appPath(packageName, "/oneTimeProducts:batchGet\(query)")) }
        return response.oneTimeProducts ?? []
    }

    /// Creates or changes a one-time product (`monetization.onetimeproducts.patch`). Never retried.
    ///
    /// Google spells this method's path `onetimeproducts`, unlike every other one-time product
    /// method's `oneTimeProducts`; the path here follows its discovery document exactly.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - productId: The product's id, such as `gem_pack_small`.
    ///   - product: The product, with every field `updateMask` names set to its new value.
    ///   - updateMask: The fields to change, comma-separated, such as `listings,purchaseOptions`.
    ///     Required.
    ///   - regionsVersion: The regions version the prices are given for, such as `2022/02`.
    ///     Required.
    ///   - allowMissing: Create the product if it does not exist; Google then ignores
    ///     `updateMask`.
    ///   - latencyTolerance: How quickly the change must reach buyers. `nil` leaves Google's
    ///     default, ``GooglePlayLatencyTolerance/latencySensitive``.
    public func patchOneTimeProduct(
        packageName: String,
        productId: String,
        product: GooglePlayOneTimeProduct,
        updateMask: String,
        regionsVersion: String,
        allowMissing: Bool? = nil,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws -> GooglePlayOneTimeProduct {
        try Self.requireValue(updateMask, name: "updateMask")
        try Self.requireValue(regionsVersion, name: "regionsVersion")
        let query = Self.catalogQuery([
            ("allowMissing", allowMissing.map { String($0) }), ("updateMask", updateMask),
            ("regionsVersion.version", regionsVersion), ("latencyTolerance", latencyTolerance?.rawValue),
        ])
        let path = appPath(packageName, "/onetimeproducts/" + (try Self.monetizationSegment(productId, name: "productId")))
        return try await logged("Saving one-time product \(productId) (\(updateMask)) for \(packageName)") {
            try await patch(path + query, body: product)
        }
    }

    /// Deletes a one-time product (`monetization.onetimeproducts.delete`).
    public func deleteOneTimeProduct(
        packageName: String, productId: String, latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws {
        let path =
            try oneTimeProductPath(packageName, productId)
            + Self.catalogQuery([("latencyTolerance", latencyTolerance?.rawValue)])
        try await logged("Deleting one-time product \(productId) for \(packageName)") { try await delete(path) }
    }

    /// Activates or deactivates purchase options of one product in one request
    /// (`monetization.onetimeproducts.purchaseOptions.batchUpdateStates`). Returns the product as
    /// Google returned it after the last change. Never retried.
    public func updatePurchaseOptionStates(
        packageName: String,
        productId: String,
        purchaseOptionIds: [String],
        activate: Bool,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws -> [GooglePlayOneTimeProduct] {
        try Self.validateBatchIds(purchaseOptionIds, name: "purchaseOptionId")
        let path = try oneTimeProductPath(packageName, productId) + "/purchaseOptions:batchUpdateStates"
        let requests = purchaseOptionIds.map { id in
            let ids = CatalogIDsBody(
                packageName: packageName, productId: productId, purchaseOptionId: id, latencyTolerance: latencyTolerance)
            return activate
                ? PurchaseOptionStateBody(activatePurchaseOptionRequest: ids)
                : PurchaseOptionStateBody(deactivatePurchaseOptionRequest: ids)
        }
        let verb = activate ? "Activating" : "Deactivating"
        let response: OneTimeProductsResponse = try await logged(
            "\(verb) \(purchaseOptionIds.count) purchase options of \(productId) for \(packageName)"
        ) { try await post(path, body: BatchBody(requests: requests)) }
        return response.oneTimeProducts ?? []
    }

    /// Deletes purchase options of one product
    /// (`monetization.onetimeproducts.purchaseOptions.batchDelete`).
    ///
    /// Google requires every request in one batch to name a different product, so this sends
    /// one request per purchase option, in order. A failure stops there: the error names the
    /// options already deleted.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - productId: The one-time product the purchase options belong to.
    ///   - purchaseOptionIds: The purchase options to delete, in order: 1 to
    ///     ``monetizationBatchLimit`` ids, none repeated.
    ///   - force: Also delete the offers under each purchase option. Without it, Google
    ///     refuses to delete a purchase option that has offers.
    ///   - latencyTolerance: How quickly the change must reach buyers. `nil` leaves Google's
    ///     default, ``GooglePlayLatencyTolerance/latencySensitive``.
    public func deletePurchaseOptions(
        packageName: String,
        productId: String,
        purchaseOptionIds: [String],
        force: Bool? = nil,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws {
        try Self.validateBatchIds(purchaseOptionIds, name: "purchaseOptionId")
        let path = try oneTimeProductPath(packageName, productId) + "/purchaseOptions:batchDelete"
        var deleted: [String] = []
        for id in purchaseOptionIds {
            let request = CatalogIDsBody(
                packageName: packageName, productId: productId, purchaseOptionId: id, force: force,
                latencyTolerance: latencyTolerance)
            do {
                try await logged("Deleting purchase option \(productId)/\(id) for \(packageName)") {
                    try await postExpectingNoContent(path, body: BatchBody(requests: [request]))
                }
            } catch let error as GoogleAPIError where !deleted.isEmpty {
                throw Self.partial(error, done: "already deleted purchase options \(deleted.joined(separator: ", "))")
            }
            deleted.append(id)
        }
    }

    /// `error` with a note on what had already happened before it.
    private static func partial(_ error: GoogleAPIError, done: String) -> GoogleAPIError {
        switch error {
        case .apiError(let status, let body):
            return .apiError(statusCode: status, body: "\(googleMessage(from: body)) (\(done))")
        case .invalidConfiguration(let reason):
            return .invalidConfiguration(reason: "\(reason) (\(done))")
        default:
            return error
        }
    }

    // MARK: - One-time product offers

    /// One page of offers (`monetization.onetimeproducts.purchaseOptions.offers.list`). Pass
    /// ``allParents`` as `purchaseOptionId` for every purchase option of a product, and as both
    /// ids for every offer of the app.
    public func listOneTimeProductOffers(
        packageName: String,
        productId: String,
        purchaseOptionId: String,
        pageSize: Int? = nil,
        pageToken: String? = nil
    ) async throws -> GooglePlayCatalogPage<GooglePlayOneTimeProductOffer> {
        try Self.validatePageSize(pageSize)
        if productId == Self.allParents, purchaseOptionId != Self.allParents {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play: purchaseOptionId must be '-' when productId is '-'")
        }
        let query = Self.catalogQuery([("pageSize", pageSize.map(String.init)), ("pageToken", pageToken)])
        let path = try purchaseOptionOffersPath(packageName, productId, purchaseOptionId) + query
        let response: OneTimeProductOffersResponse = try await logged(
            "Listing offers of \(productId)/\(purchaseOptionId) for \(packageName)"
        ) { try await get(path) }
        return GooglePlayCatalogPage(
            items: response.oneTimeProductOffers ?? [], nextPageToken: response.nextPageToken.nonEmpty)
    }

    /// Up to 100 offers of one purchase option, in the order asked
    /// (`monetization.onetimeproducts.purchaseOptions.offers.batchGet`). A `POST` that only
    /// reads; never retried. Google has no single-offer `get` here.
    public func getOneTimeProductOffers(
        packageName: String, productId: String, purchaseOptionId: String, offerIds: [String]
    ) async throws -> [GooglePlayOneTimeProductOffer] {
        try Self.validateBatchIds(offerIds, name: "offerId")
        let path = try purchaseOptionOffersPath(packageName, productId, purchaseOptionId) + ":batchGet"
        let body = BatchBody(
            requests: offerIds.map {
                CatalogIDsBody(packageName: packageName, productId: productId, purchaseOptionId: purchaseOptionId, offerId: $0)
            })
        let response: OneTimeProductOffersResponse = try await logged(
            "Reading \(offerIds.count) offers of \(productId)/\(purchaseOptionId) for \(packageName)"
        ) { try await post(path, body: body) }
        return response.oneTimeProductOffers ?? []
    }

    /// Creates or changes one offer through
    /// `monetization.onetimeproducts.purchaseOptions.offers.batchUpdate`, the only write Google
    /// offers for an offer's content. Never retried.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - productId: The one-time product the offer belongs to.
    ///   - purchaseOptionId: The purchase option the offer belongs to.
    ///   - offer: The offer, with its `offerId` and every field `updateMask` names set.
    ///   - updateMask: The fields to change, comma-separated, such as
    ///     `regionalPricingAndAvailabilityConfigs`. Required.
    ///   - regionsVersion: The regions version the prices are given for, such as `2022/02`.
    ///     Required.
    ///   - allowMissing: Create the offer if it does not exist; Google then ignores `updateMask`.
    ///   - latencyTolerance: How quickly the change must reach buyers. `nil` leaves Google's
    ///     default, ``GooglePlayLatencyTolerance/latencySensitive``.
    public func saveOneTimeProductOffer(
        packageName: String,
        productId: String,
        purchaseOptionId: String,
        offer: GooglePlayOneTimeProductOffer,
        updateMask: String,
        regionsVersion: String,
        allowMissing: Bool? = nil,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws -> GooglePlayOneTimeProductOffer {
        try Self.requireValue(updateMask, name: "updateMask")
        try Self.requireValue(regionsVersion, name: "regionsVersion")
        guard let offerId = offer.offerId else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: the offer has no offerId")
        }
        let path = try purchaseOptionOffersPath(packageName, productId, purchaseOptionId) + ":batchUpdate"
        let request = OneTimeProductOfferUpdateBody(
            oneTimeProductOffer: offer, updateMask: updateMask,
            regionsVersion: GooglePlayRegionsVersion(version: regionsVersion), allowMissing: allowMissing,
            latencyTolerance: latencyTolerance)
        let response: OneTimeProductOffersResponse = try await logged(
            "Saving offer \(productId)/\(purchaseOptionId)/\(offerId) (\(updateMask)) for \(packageName)"
        ) { try await post(path, body: BatchBody(requests: [request])) }
        guard let saved = response.oneTimeProductOffers?.first else {
            throw GoogleAPIError.decodingFailed(
                path: path, type: "BatchUpdateOneTimeProductOffersResponse",
                underlying: GoogleAPIError.invalidConfiguration(reason: "the response holds no offer"))
        }
        return saved
    }

    /// Activates an offer (`monetization.onetimeproducts.purchaseOptions.offers.activate`).
    public func activateOneTimeProductOffer(
        packageName: String, productId: String, purchaseOptionId: String, offerId: String,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws -> GooglePlayOneTimeProductOffer {
        try await changeOneTimeProductOffer("activate", packageName, productId, purchaseOptionId, offerId, latencyTolerance)
    }

    /// Deactivates an offer (`monetization.onetimeproducts.purchaseOptions.offers.deactivate`).
    public func deactivateOneTimeProductOffer(
        packageName: String, productId: String, purchaseOptionId: String, offerId: String,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws -> GooglePlayOneTimeProductOffer {
        try await changeOneTimeProductOffer("deactivate", packageName, productId, purchaseOptionId, offerId, latencyTolerance)
    }

    /// Cancels a pre-order offer (`monetization.onetimeproducts.purchaseOptions.offers.cancel`).
    /// Google also cancels every pending order for it.
    public func cancelOneTimeProductOffer(
        packageName: String, productId: String, purchaseOptionId: String, offerId: String,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws -> GooglePlayOneTimeProductOffer {
        try await changeOneTimeProductOffer("cancel", packageName, productId, purchaseOptionId, offerId, latencyTolerance)
    }

    private func changeOneTimeProductOffer(
        _ verb: String, _ packageName: String, _ productId: String, _ purchaseOptionId: String, _ offerId: String,
        _ latencyTolerance: GooglePlayLatencyTolerance?
    ) async throws -> GooglePlayOneTimeProductOffer {
        let path =
            try purchaseOptionOffersPath(packageName, productId, purchaseOptionId) + "/"
            + Self.monetizationSegment(offerId, name: "offerId") + ":\(verb)"
        let body = CatalogIDsBody(
            packageName: packageName, productId: productId, purchaseOptionId: purchaseOptionId, offerId: offerId,
            latencyTolerance: latencyTolerance)
        return try await logged("Offer \(verb): \(productId)/\(purchaseOptionId)/\(offerId) for \(packageName)") {
            try await post(path, body: body)
        }
    }

    /// Deletes up to 100 offers of one purchase option in one request
    /// (`monetization.onetimeproducts.purchaseOptions.offers.batchDelete`). Never retried.
    public func deleteOneTimeProductOffers(
        packageName: String,
        productId: String,
        purchaseOptionId: String,
        offerIds: [String],
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws {
        try Self.validateBatchIds(offerIds, name: "offerId")
        let path = try purchaseOptionOffersPath(packageName, productId, purchaseOptionId) + ":batchDelete"
        let body = BatchBody(
            requests: offerIds.map {
                CatalogIDsBody(
                    packageName: packageName, productId: productId, purchaseOptionId: purchaseOptionId, offerId: $0,
                    latencyTolerance: latencyTolerance)
            })
        try await logged("Deleting \(offerIds.count) offers of \(productId)/\(purchaseOptionId) for \(packageName)") {
            try await postExpectingNoContent(path, body: body)
        }
    }

    // MARK: - In-app products (older API)

    /// One page of the older in-app products (`inappproducts.list`). Google sets the page size.
    ///
    /// Google can switch the older API off for an app; every `inappproducts` call then answers
    /// `403` asking to migrate to the new publishing API. Use ``listOneTimeProducts(packageName:pageSize:pageToken:)``
    /// and the other one-time product methods instead.
    public func listInAppProducts(
        packageName: String, pageToken: String? = nil
    ) async throws -> GooglePlayCatalogPage<GooglePlayInAppProduct> {
        let query = Self.catalogQuery([("token", pageToken)])
        let response: InAppProductsResponse = try await logged("Listing in-app products for \(packageName)") {
            try await get(appPath(packageName, "/inappproducts\(query)"))
        }
        return GooglePlayCatalogPage(
            items: response.inappproduct ?? [], nextPageToken: response.tokenPagination?.nextPageToken.nonEmpty)
    }

    /// One in-app product (`inappproducts.get`).
    public func getInAppProduct(packageName: String, sku: String) async throws -> GooglePlayInAppProduct {
        let path = try inAppProductPath(packageName, sku)
        return try await logged("Reading in-app product \(sku) for \(packageName)") { try await get(path) }
    }

    /// Up to 100 in-app products, in the order asked (`inappproducts.batchGet`).
    public func getInAppProducts(packageName: String, skus: [String]) async throws -> [GooglePlayInAppProduct] {
        try Self.validateBatchIds(skus, name: "sku")
        let query = Self.catalogQuery(skus.map { ("sku", $0) })
        let response: InAppProductsResponse = try await logged("Reading \(skus.count) in-app products for \(packageName)") {
            try await get(appPath(packageName, "/inappproducts:batchGet\(query)"))
        }
        return response.inappproduct ?? []
    }

    /// Creates an in-app product (`inappproducts.insert`). Never retried.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - product: The product to create, its `sku` included.
    ///   - autoConvertMissingPrices: Fill every region without a price from the default
    ///     price. `nil` leaves Google's default, which does not.
    public func insertInAppProduct(
        packageName: String, product: GooglePlayInAppProduct, autoConvertMissingPrices: Bool? = nil
    ) async throws -> GooglePlayInAppProduct {
        let query = Self.catalogQuery([("autoConvertMissingPrices", autoConvertMissingPrices.map { String($0) })])
        return try await logged("Creating in-app product \(product.sku ?? "?") for \(packageName)") {
            try await post(appPath(packageName, "/inappproducts\(query)"), body: product)
        }
    }

    /// Changes the fields set on `product` (`inappproducts.patch`). Never retried.
    public func patchInAppProduct(
        packageName: String,
        sku: String,
        product: GooglePlayInAppProduct,
        autoConvertMissingPrices: Bool? = nil,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws -> GooglePlayInAppProduct {
        let query = Self.catalogQuery([
            ("autoConvertMissingPrices", autoConvertMissingPrices.map { String($0) }),
            ("latencyTolerance", latencyTolerance?.rawValue),
        ])
        let path = try inAppProductPath(packageName, sku) + query
        return try await logged("Patching in-app product \(sku) for \(packageName)") { try await patch(path, body: product) }
    }

    /// Replaces an in-app product (`inappproducts.update`). A `PUT`, so it is retried on a
    /// transient failure.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name, such as `com.example.app`.
    ///   - sku: The product's SKU, such as `gem_pack_small`.
    ///   - product: The complete product, which replaces the current one.
    ///   - allowMissing: Create the product if it does not exist.
    ///   - autoConvertMissingPrices: Fill every region without a price from the default
    ///     price. `nil` leaves Google's default, which does not.
    ///   - latencyTolerance: How quickly the change must reach buyers. `nil` leaves Google's
    ///     default, ``GooglePlayLatencyTolerance/latencySensitive``.
    public func updateInAppProduct(
        packageName: String,
        sku: String,
        product: GooglePlayInAppProduct,
        allowMissing: Bool? = nil,
        autoConvertMissingPrices: Bool? = nil,
        latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws -> GooglePlayInAppProduct {
        let query = Self.catalogQuery([
            ("allowMissing", allowMissing.map { String($0) }),
            ("autoConvertMissingPrices", autoConvertMissingPrices.map { String($0) }),
            ("latencyTolerance", latencyTolerance?.rawValue),
        ])
        let path = try inAppProductPath(packageName, sku) + query
        return try await logged("Replacing in-app product \(sku) for \(packageName)") { try await put(path, body: product) }
    }

    /// Deletes an in-app product (`inappproducts.delete`).
    public func deleteInAppProduct(
        packageName: String, sku: String, latencyTolerance: GooglePlayLatencyTolerance? = nil
    ) async throws {
        let path = try inAppProductPath(packageName, sku) + Self.catalogQuery([("latencyTolerance", latencyTolerance?.rawValue)])
        try await logged("Deleting in-app product \(sku) for \(packageName)") { try await delete(path) }
    }
}

// MARK: - Wire shapes

private struct ConvertRegionPricesBody: Encodable {
    let price: GooglePlayMoney
    let productTaxCategoryCode: String?
}

/// The identifier fields Google's per-item requests carry; `nil` fields are left out.
private struct CatalogIDsBody: Encodable {
    var packageName: String
    var productId: String
    var basePlanId: String? = nil
    var purchaseOptionId: String? = nil
    var offerId: String? = nil
    var force: Bool? = nil
    var latencyTolerance: GooglePlayLatencyTolerance? = nil
}

private struct BatchBody<Request: Encodable>: Encodable {
    let requests: [Request]
}

private struct PurchaseOptionStateBody: Encodable {
    var activatePurchaseOptionRequest: CatalogIDsBody? = nil
    var deactivatePurchaseOptionRequest: CatalogIDsBody? = nil
}

private struct MigratePricesBody: Encodable {
    let packageName: String
    let productId: String
    let basePlanId: String
    let regionalPriceMigrations: [GooglePlayRegionalPriceMigration]
    let regionsVersion: GooglePlayRegionsVersion
    let latencyTolerance: GooglePlayLatencyTolerance?
}

private struct OneTimeProductOfferUpdateBody: Encodable {
    let oneTimeProductOffer: GooglePlayOneTimeProductOffer
    let updateMask: String
    let regionsVersion: GooglePlayRegionsVersion
    let allowMissing: Bool?
    let latencyTolerance: GooglePlayLatencyTolerance?
}

private struct SubscriptionsResponse: Decodable {
    let subscriptions: [GooglePlaySubscription]?
    let nextPageToken: String?
}

private struct SubscriptionOffersResponse: Decodable {
    let subscriptionOffers: [GooglePlaySubscriptionOffer]?
    let nextPageToken: String?
}

private struct OneTimeProductsResponse: Decodable {
    let oneTimeProducts: [GooglePlayOneTimeProduct]?
    let nextPageToken: String?
}

private struct OneTimeProductOffersResponse: Decodable {
    let oneTimeProductOffers: [GooglePlayOneTimeProductOffer]?
    let nextPageToken: String?
}

private struct InAppProductsResponse: Decodable {
    struct TokenPagination: Decodable {
        let nextPageToken: String?
    }
    let inappproduct: [GooglePlayInAppProduct]?
    let tokenPagination: TokenPagination?
}

extension Optional where Wrapped == String {
    /// `nil` for an absent or empty string, so an empty page token reads as the last page.
    fileprivate var nonEmpty: String? {
        guard let value = self, !value.isEmpty else { return nil }
        return value
    }
}
