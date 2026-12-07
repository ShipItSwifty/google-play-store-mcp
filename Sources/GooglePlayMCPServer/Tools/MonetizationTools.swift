import Foundation
import GoogleAuthKit
import GooglePlayKit
import GooglePlayMCPSDK

/// Product catalog read tools: subscriptions and their offers, one-time products and their
/// offers, the older in-app products, and regional price conversion. None of these reads need
/// an edit.
extension PlayTools {

    /// The most items one catalog list call returns, so a result stays a reasonable size.
    static let maxCatalogPageSize = 100

    /// How many regional prices a summary line shows before counting the rest.
    static let pricesShownPerItem = 3

    /// How many converted region prices `play_convert_region_prices` shows in its text when no
    /// regions are asked for.
    static let convertedPricesShown = 12

    /// Regions shown first in price summaries, when present: the largest Play markets.
    static let keyMarkets = ["US", "GB", "DE", "JP", "FR", "IN", "BR", "KR", "CA", "AU", "IT", "ES", "MX"]

    static let latencyToleranceNames = GooglePlayLatencyTolerance.allCases.map(\.rawValue)

    static func catalogPageSizeArgument(_ noun: String, default value: Int) -> ToolArgument {
        .integer(
            "pageSize", "How many \(noun) to return (1-\(maxCatalogPageSize), default \(value)).", minimum: 1,
            maximum: maxCatalogPageSize)
    }

    static let catalogPageTokenArgument = ToolArgument.string(
        "pageToken", "nextPageToken from a previous call with otherwise identical arguments.")

    // MARK: - Read tools

    static let monetizationReadSpecs: [ToolSpec] = [
        ToolSpec(
            name: "play_list_subscriptions",
            description: """
                List the app's subscriptions, paged: each one's title, base plans (id, state, billing \
                period, renewal type, how many regional prices, a few of them), and how many offers each \
                base plan has. Pass productIds to read specific subscriptions in full instead (listings and \
                descriptions too). The text shows \(pricesShownPerItem) prices per base plan; \
                structuredContent carries every resource exactly as Google returned it.
                """,
            arguments: [
                packageArgument,
                .stringArray("productIds", "Read only these subscriptions, in full (1-\(GooglePlayClient.monetizationBatchLimit))."),
                catalogPageSizeArgument("subscriptions", default: 20),
                catalogPageTokenArgument,
                .boolean("includeOfferCounts", "Count each base plan's offers (default true; one extra read per 1000 offers)."),
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let productIds = try arguments.stringList("productIds")
            let pageSize = try arguments.boundedInt("pageSize", default: 20, in: 1...maxCatalogPageSize)
            let pageToken = try arguments.string("pageToken")
            let countOffers = try arguments.bool("includeOfferCounts") ?? true
            if let productIds {
                guard pageToken == nil, !arguments.suppliedKeys.contains("pageSize") else {
                    throw GoogleAPIError.invalidConfiguration(reason: "Pass productIds or pageSize/pageToken, not both.")
                }
                try validateCatalogIds(productIds, name: "productId")
            }
            let play = try client()
            let countScope = productIds?.count == 1 ? productIds?.first ?? GooglePlayClient.allParents : GooglePlayClient.allParents
            async let counts = countOffers ? offerCounts(play, packageName: packageName, productId: countScope) : nil
            let page: GooglePlayCatalogPage<GooglePlaySubscription>
            if let productIds {
                page = GooglePlayCatalogPage(
                    items: productIds.count == 1
                        ? [try await play.getSubscription(packageName: packageName, productId: productIds[0])]
                        : try await play.getSubscriptions(packageName: packageName, productIds: productIds),
                    nextPageToken: nil)
            } else {
                page = try await play.listSubscriptions(packageName: packageName, pageSize: pageSize, pageToken: pageToken)
            }
            let offerCounts = await counts
            let output = ToolOutput.Subscriptions(
                packageName: packageName, subscriptions: page.items, nextPageToken: page.nextPageToken,
                offerCounts: offerCounts?.counts, offerCountsComplete: offerCounts?.complete)
            return try .rendered(
                render(subscriptions: output, detailed: productIds != nil, countsRequested: countOffers), structured: output)
        },

        ToolSpec(
            name: "play_list_subscription_offers",
            description: """
                List subscription offers (free trials, introductory prices, upgrades, win-backs), paged: \
                each offer's id, state, phases (duration and recurrences), regions, and availability window. \
                Narrow with productId and basePlanId; omitting basePlanId covers every base plan of the \
                subscription, and omitting both covers the whole app. Pass offerIds (with productId and \
                basePlanId) to read specific offers in full.
                """,
            arguments: [
                packageArgument,
                .string("productId", "Subscription product id, e.g. premium_monthly. Omit for every subscription."),
                .string("basePlanId", "Base plan id, e.g. monthly. Omit for every base plan."),
                .stringArray("offerIds", "Read only these offers (needs productId and basePlanId)."),
                catalogPageSizeArgument("offers", default: 50),
                catalogPageTokenArgument,
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let productId = try arguments.string("productId") ?? GooglePlayClient.allParents
            let basePlanId = try arguments.string("basePlanId") ?? GooglePlayClient.allParents
            let offerIds = try arguments.stringList("offerIds")
            let pageSize = try arguments.boundedInt("pageSize", default: 50, in: 1...maxCatalogPageSize)
            let pageToken = try arguments.string("pageToken")
            if productId == GooglePlayClient.allParents, basePlanId != GooglePlayClient.allParents {
                throw GoogleAPIError.invalidConfiguration(reason: "basePlanId needs productId: name the subscription too.")
            }
            let page: GooglePlayCatalogPage<GooglePlaySubscriptionOffer>
            if let offerIds {
                guard productId != GooglePlayClient.allParents, basePlanId != GooglePlayClient.allParents else {
                    throw GoogleAPIError.invalidConfiguration(reason: "offerIds needs productId and basePlanId.")
                }
                guard pageToken == nil, !arguments.suppliedKeys.contains("pageSize") else {
                    throw GoogleAPIError.invalidConfiguration(reason: "Pass offerIds or pageSize/pageToken, not both.")
                }
                let play = try client()
                let offers =
                    offerIds.count == 1
                    ? [
                        try await play.getSubscriptionOffer(
                            packageName: packageName, productId: productId, basePlanId: basePlanId, offerId: offerIds[0])
                    ]
                    : try await play.getSubscriptionOffers(
                        packageName: packageName, productId: productId, basePlanId: basePlanId, offerIds: offerIds)
                page = GooglePlayCatalogPage(items: offers, nextPageToken: nil)
            } else {
                page = try await client().listSubscriptionOffers(
                    packageName: packageName, productId: productId, basePlanId: basePlanId, pageSize: pageSize,
                    pageToken: pageToken)
            }
            let output = ToolOutput.SubscriptionOffers(
                packageName: packageName, productId: productId, basePlanId: basePlanId, offers: page.items,
                nextPageToken: page.nextPageToken)
            return try .rendered(render(subscriptionOffers: output), structured: output)
        },

        ToolSpec(
            name: "play_list_one_time_products",
            description: """
                List the app's one-time products (the current one-time product API), paged: each one's \
                title and purchase options with their id, state, buy or rent, how many regional prices, \
                and a few of them. Pass productIds to read specific products in full. Start here for \
                one-time products; products still managed through the older API appear in \
                play_list_in_app_products, which Google may have switched off for the app.
                """,
            arguments: [
                packageArgument,
                .stringArray("productIds", "Read only these products, in full (1-\(GooglePlayClient.monetizationBatchLimit))."),
                catalogPageSizeArgument("products", default: 20),
                catalogPageTokenArgument,
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let productIds = try arguments.stringList("productIds")
            let pageSize = try arguments.boundedInt("pageSize", default: 20, in: 1...maxCatalogPageSize)
            let pageToken = try arguments.string("pageToken")
            let page: GooglePlayCatalogPage<GooglePlayOneTimeProduct>
            if let productIds {
                guard pageToken == nil, !arguments.suppliedKeys.contains("pageSize") else {
                    throw GoogleAPIError.invalidConfiguration(reason: "Pass productIds or pageSize/pageToken, not both.")
                }
                let play = try client()
                page = GooglePlayCatalogPage(
                    items: productIds.count == 1
                        ? [try await play.getOneTimeProduct(packageName: packageName, productId: productIds[0])]
                        : try await play.getOneTimeProducts(packageName: packageName, productIds: productIds),
                    nextPageToken: nil)
            } else {
                page = try await client().listOneTimeProducts(packageName: packageName, pageSize: pageSize, pageToken: pageToken)
            }
            let output = ToolOutput.OneTimeProducts(
                packageName: packageName, oneTimeProducts: page.items, nextPageToken: page.nextPageToken)
            return try .rendered(render(oneTimeProducts: output, detailed: productIds != nil), structured: output)
        },

        ToolSpec(
            name: "play_list_one_time_product_offers",
            description: """
                List one-time product offers (discounts, pre-orders, game rewards), paged: each offer's id, \
                kind, state, and how many regions it covers. Narrow with productId and purchaseOptionId; \
                omitting purchaseOptionId covers every purchase option of the product, and omitting both \
                covers the whole app. Pass offerIds (with productId and purchaseOptionId) to read specific \
                offers in full.
                """,
            arguments: [
                packageArgument,
                .string("productId", "One-time product id, e.g. coins_100. Omit for every product."),
                .string("purchaseOptionId", "Purchase option id, e.g. buy. Omit for every purchase option."),
                .stringArray("offerIds", "Read only these offers (needs productId and purchaseOptionId)."),
                catalogPageSizeArgument("offers", default: 50),
                catalogPageTokenArgument,
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let productId = try arguments.string("productId") ?? GooglePlayClient.allParents
            let purchaseOptionId = try arguments.string("purchaseOptionId") ?? GooglePlayClient.allParents
            let offerIds = try arguments.stringList("offerIds")
            let pageSize = try arguments.boundedInt("pageSize", default: 50, in: 1...maxCatalogPageSize)
            let pageToken = try arguments.string("pageToken")
            if productId == GooglePlayClient.allParents, purchaseOptionId != GooglePlayClient.allParents {
                throw GoogleAPIError.invalidConfiguration(reason: "purchaseOptionId needs productId: name the product too.")
            }
            let page: GooglePlayCatalogPage<GooglePlayOneTimeProductOffer>
            if let offerIds {
                guard productId != GooglePlayClient.allParents, purchaseOptionId != GooglePlayClient.allParents else {
                    throw GoogleAPIError.invalidConfiguration(reason: "offerIds needs productId and purchaseOptionId.")
                }
                guard pageToken == nil, !arguments.suppliedKeys.contains("pageSize") else {
                    throw GoogleAPIError.invalidConfiguration(reason: "Pass offerIds or pageSize/pageToken, not both.")
                }
                let offers = try await client().getOneTimeProductOffers(
                    packageName: packageName, productId: productId, purchaseOptionId: purchaseOptionId, offerIds: offerIds)
                page = GooglePlayCatalogPage(items: offers, nextPageToken: nil)
            } else {
                page = try await client().listOneTimeProductOffers(
                    packageName: packageName, productId: productId, purchaseOptionId: purchaseOptionId,
                    pageSize: pageSize, pageToken: pageToken)
            }
            let output = ToolOutput.OneTimeProductOffers(
                packageName: packageName, productId: productId, purchaseOptionId: purchaseOptionId, offers: page.items,
                nextPageToken: page.nextPageToken)
            return try .rendered(render(oneTimeProductOffers: output), structured: output)
        },

        ToolSpec(
            name: "play_list_in_app_products",
            description: """
                List managed products through Google's OLDER in-app products API (inappproducts), one page \
                at a time (Google sets the page size): each product's SKU, status, default price, how many \
                regional prices, and title. Pass skus to read specific products in full. Prefer \
                play_list_one_time_products: products converted to the newer one-time product model are \
                managed only there, subscriptions are no longer supported by this older API, and Google \
                may have switched this API off for the app (a 403 asking to migrate to the new publishing \
                API), in which case use play_list_one_time_products instead.
                """,
            arguments: [
                packageArgument,
                .stringArray("skus", "Read only these products (1-\(GooglePlayClient.monetizationBatchLimit))."),
                catalogPageTokenArgument,
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let skus = try arguments.stringList("skus")
            let pageToken = try arguments.string("pageToken")
            let page: GooglePlayCatalogPage<GooglePlayInAppProduct>
            if let skus {
                guard pageToken == nil else {
                    throw GoogleAPIError.invalidConfiguration(reason: "Pass skus or pageToken, not both.")
                }
                let play = try client()
                page = try await withLegacyInAppProductsGuidance {
                    GooglePlayCatalogPage(
                        items: skus.count == 1
                            ? [try await play.getInAppProduct(packageName: packageName, sku: skus[0])]
                            : try await play.getInAppProducts(packageName: packageName, skus: skus),
                        nextPageToken: nil)
                }
            } else {
                let play = try client()
                page = try await withLegacyInAppProductsGuidance {
                    try await play.listInAppProducts(packageName: packageName, pageToken: pageToken)
                }
            }
            let output = ToolOutput.InAppProducts(
                packageName: packageName, api: "inappproducts", inAppProducts: page.items, nextPageToken: page.nextPageToken)
            return try .rendered(render(inAppProducts: output), structured: output)
        },

        ToolSpec(
            name: "play_convert_region_prices",
            description: """
                Convert one price into every region's local price, using today's exchange rates and each \
                country's pricing patterns, as the Play Console does. Reads only: nothing changes. Returns \
                the regions version the prices belong to (pass it as regionsVersion when writing them) and \
                the USD and EUR prices for other regions. The text shows the largest markets, or the \
                regions asked for; structuredContent has every region. Google may answer \
                FAILED_PRECONDITION when the app cannot convert prices, for example when the developer \
                account has no payments profile.
                """,
            arguments: [
                packageArgument,
                .string("price", "The price to convert, tax exclusive, as a decimal, e.g. 4.99.", required: true),
                .string("currencyCode", "ISO 4217 currency of price, e.g. USD.", required: true),
                .string("productTaxCategoryCode", "Product tax category the price applies to. Omit for the default category."),
                .stringArray("regions", "Region codes to show in the text, e.g. [\"US\",\"DE\"]. Omit for the largest markets."),
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let price = try GooglePlayMoney.parse(
                amount: try arguments.require("price"), currencyCode: try arguments.require("currencyCode"))
            let regions = try arguments.stringList("regions")?.map { $0.uppercased() }
            let taxCategory = try arguments.string("productTaxCategoryCode")
            let converted = try await client().convertRegionPrices(
                packageName: packageName, price: price, productTaxCategoryCode: taxCategory)
            let output = ToolOutput.ConvertedPrices(
                packageName: packageName, price: price, productTaxCategoryCode: taxCategory,
                regionsVersion: converted.regionVersion?.version,
                convertedRegionPrices: converted.convertedRegionPrices ?? [:],
                convertedOtherRegionsPrice: converted.convertedOtherRegionsPrice)
            return try .rendered(render(convertedPrices: output, regions: regions), structured: output)
        },
    ]

    /// Fails unless `ids` holds 1 to ``GooglePlayClient/monetizationBatchLimit`` distinct ids
    /// that can each be a path segment, so a bad list fails before any request.
    static func validateCatalogIds(_ ids: [String], name: String) throws {
        guard ids.count <= GooglePlayClient.monetizationBatchLimit else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "\(ids.count) \(name) values given; pass at most \(GooglePlayClient.monetizationBatchLimit).")
        }
        guard Set(ids).count == ids.count else {
            throw GoogleAPIError.invalidConfiguration(reason: "A \(name) appears more than once.")
        }
        for id in ids { _ = try GooglePlayClient.monetizationSegment(id, name: name) }
    }

    /// The stable part of Google's refusal when it has switched the older `inappproducts` API off
    /// for an app (`403 … Please migrate to the new publishing API.`), lowercased.
    static let legacyInAppProductsRetiredMarker = "migrate to the new publishing api"

    /// Runs `body`, which calls only the older `inappproducts` API, and replaces Google's refusal
    /// of that API with one that says what happened and which tools to use instead.
    static func withLegacyInAppProductsGuidance<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as GoogleAPIError {
            throw legacyInAppProductsGuidance(error)
        }
    }

    /// `error` explained, when it is Google's `403` saying the older in-app products API is retired
    /// for this app; any other error unchanged. Google's own sentence is kept in the message.
    static func legacyInAppProductsGuidance(_ error: GoogleAPIError) -> GoogleAPIError {
        guard case .apiError(let status, let body) = error, status == 403 else { return error }
        let envelope = try? JSONDecoder().decode(GooglePlayJSON.self, from: Data(body.utf8))
        let googleError = envelope?["error"]
        let message =
            googleError?["message"]?.stringValue.map { message in
                googleError?["status"]?.stringValue.map { "\(message) (\($0))" } ?? message
            } ?? body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard message.lowercased().contains(legacyInAppProductsRetiredMarker) else { return error }
        return .apiError(
            statusCode: status,
            body: """
                Google has retired the older in-app products API (inappproducts) for this app, so it \
                refuses this call. Use play_list_one_time_products to read one-time products and \
                play_manage_one_time_product to change them instead. Google's message: \(message)
                """)
    }

    /// The offer counts for a subscription list, or `nil` when Google refuses the offer read; the
    /// text then says the counts are unavailable.
    private static func offerCounts(
        _ play: GooglePlayClient, packageName: String, productId: String
    ) async -> GooglePlayOfferCounts? {
        try? await play.countSubscriptionOffers(packageName: packageName, productId: productId)
    }

    // MARK: - Rendering

    /// `count` and the noun, pluralized with an `s`.
    static func counted(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    /// A count of regional prices and a few of them, largest markets first:
    /// `172 regional prices (US USD 4.99, GB GBP 4.49, DE EUR 4.99, +169 more)`.
    static func priceSummary(_ prices: [GooglePlayRegionalPrice], limit: Int = pricesShownPerItem) -> String {
        guard !prices.isEmpty else { return "no regional prices" }
        let ordered =
            keyMarkets.compactMap { code in prices.first { $0.regionCode == code } }
            + prices.filter { !keyMarkets.contains($0.regionCode) }.sorted { $0.regionCode < $1.regionCode }
        let shown = ordered.prefix(limit).map { "\($0.regionCode) \($0.price?.display ?? "no price")" }
        let more = prices.count > shown.count ? ", +\(prices.count - shown.count) more" : ""
        return "\(counted(prices.count, "regional price")) (\(shown.joined(separator: ", "))\(more))"
    }

    private static func title(_ listings: [GooglePlayProductListing]) -> String {
        listings.first?.title.map { " \"\($0)\"" } ?? ""
    }

    private static func nextPageLine(_ token: String?, _ noun: String) -> String? {
        guard let token else { return nil }
        return "More \(noun): call again with pageToken \"\(token)\" and the same other arguments."
    }

    static func render(subscriptions output: ToolOutput.Subscriptions, detailed: Bool, countsRequested: Bool) -> String {
        var lines = ["Subscriptions of \(output.packageName) (\(output.subscriptions.count)):"]
        if output.subscriptions.isEmpty { lines.append("No subscriptions.") }
        let counts = output.offerCounts.map { GooglePlayOfferCounts(counts: $0, complete: output.offerCountsComplete ?? true) }
        for subscription in output.subscriptions {
            let productId = subscription.productId ?? "?"
            let plans = subscription.basePlans
            var header = "- \(productId)\(title(subscription.listings)) — \(counted(plans.count, "base plan"))"
            if let counts { header += ", \(counted(counts.count(productId: productId), "offer"))" }
            lines.append(header)
            if detailed {
                for listing in subscription.listings {
                    let description = listing.description.map { ": \($0)" } ?? ""
                    lines.append("    [\(listing.languageCode ?? "?")] \(listing.title ?? "—")\(description)")
                }
            }
            for plan in plans {
                var parts = [
                    "\(plan.basePlanId ?? "?"): \(plan.state ?? "UNKNOWN")",
                    plan.renewalDescription ?? "unknown type",
                    "billed every \(plan.billingPeriodDuration ?? "?")",
                    priceSummary(plan.regionalPrices),
                ]
                if let counts {
                    parts.append(counted(counts.count(productId: productId, basePlanId: plan.basePlanId ?? "?"), "offer"))
                }
                lines.append("    " + parts.joined(separator: ", "))
                if detailed {
                    let other = plan.otherRegionsPrices.map(\.display)
                    if !other.isEmpty { lines.append("      other regions: \(other.joined(separator: ", "))") }
                    if !plan.offerTags.isEmpty { lines.append("      tags: \(plan.offerTags.joined(separator: ", "))") }
                }
            }
        }
        if counts?.complete == false {
            lines.append("The app has more offers than were counted; offer counts are lower bounds.")
        } else if countsRequested, counts == nil {
            lines.append("Offer counts unavailable: Google refused the offer list. Use play_list_subscription_offers.")
        }
        if let next = nextPageLine(output.nextPageToken, "subscriptions") { lines.append(next) }
        return lines.joined(separator: "\n")
    }

    static func render(subscriptionOffers output: ToolOutput.SubscriptionOffers) -> String {
        var lines = [
            "Subscription offers of \(output.packageName) (product \(output.productId), base plan \(output.basePlanId); "
                + "\(output.offers.count)):"
        ]
        if output.offers.isEmpty { lines.append("No offers.") }
        for offer in output.offers {
            let phases = offer.phases.map { "\($0.duration ?? "?")×\($0.recurrenceCount.map(String.init) ?? "?")" }
            var parts = [
                "\(offer.productId ?? "?")/\(offer.basePlanId ?? "?")/\(offer.offerId ?? "?"): \(offer.state ?? "UNKNOWN")",
                "phases \(phases.isEmpty ? "none" : phases.joined(separator: " then "))",
                counted(offer.regionCount, "region"),
            ]
            if offer.startTime != nil || offer.endTime != nil {
                parts.append("available \(offer.startTime ?? "now") to \(offer.endTime ?? "no end")")
            }
            if !offer.offerTags.isEmpty { parts.append("tags \(offer.offerTags.joined(separator: ", "))") }
            lines.append("- " + parts.joined(separator: ", "))
        }
        if let next = nextPageLine(output.nextPageToken, "offers") { lines.append(next) }
        return lines.joined(separator: "\n")
    }

    static func render(oneTimeProducts output: ToolOutput.OneTimeProducts, detailed: Bool) -> String {
        var lines = ["One-time products of \(output.packageName) (\(output.oneTimeProducts.count)):"]
        if output.oneTimeProducts.isEmpty { lines.append("No one-time products.") }
        for product in output.oneTimeProducts {
            let options = product.purchaseOptions
            lines.append("- \(product.productId ?? "?")\(title(product.listings)) — \(counted(options.count, "purchase option"))")
            if detailed {
                for listing in product.listings {
                    let description = listing.description.map { ": \($0)" } ?? ""
                    lines.append("    [\(listing.languageCode ?? "?")] \(listing.title ?? "—")\(description)")
                }
                if let version = product.regionsVersion { lines.append("    regions version \(version)") }
            }
            for option in options {
                var kind = option.type ?? "unknown type"
                if option.legacyCompatible == true { kind += " (legacy compatible)" }
                lines.append(
                    "    \(option.purchaseOptionId ?? "?"): \(option.state ?? "UNKNOWN"), \(kind), "
                        + priceSummary(option.regionalPrices))
            }
        }
        if let next = nextPageLine(output.nextPageToken, "products") { lines.append(next) }
        return lines.joined(separator: "\n")
    }

    static func render(oneTimeProductOffers output: ToolOutput.OneTimeProductOffers) -> String {
        var lines = [
            "One-time product offers of \(output.packageName) (product \(output.productId), purchase option "
                + "\(output.purchaseOptionId); \(output.offers.count)):"
        ]
        if output.offers.isEmpty { lines.append("No offers.") }
        for offer in output.offers {
            var parts = [
                "\(offer.productId ?? "?")/\(offer.purchaseOptionId ?? "?")/\(offer.offerId ?? "?"): \(offer.state ?? "UNKNOWN")",
                offer.type ?? "unknown kind",
                counted(offer.regionCount, "region"),
            ]
            if !offer.offerTags.isEmpty { parts.append("tags \(offer.offerTags.joined(separator: ", "))") }
            lines.append("- " + parts.joined(separator: ", "))
        }
        if let next = nextPageLine(output.nextPageToken, "offers") { lines.append(next) }
        return lines.joined(separator: "\n")
    }

    static func render(inAppProducts output: ToolOutput.InAppProducts) -> String {
        var lines = [
            "In-app products of \(output.packageName) from the older inappproducts API (\(output.inAppProducts.count)):"
        ]
        if output.inAppProducts.isEmpty { lines.append("No in-app products.") }
        for product in output.inAppProducts {
            var parts = [
                "\(product.sku ?? "?"): \(product.status ?? "unknown status")",
                product.purchaseType ?? "unknown type",
                "default \(product.defaultPrice?.display ?? "no price")",
                counted(product.regionalPriceCount, "regional price"),
            ]
            let titles = product.titles
            if let language = product.defaultLanguage ?? titles.keys.sorted().first, let title = titles[language] {
                parts.append("\"\(title)\" (\(language))")
            }
            lines.append("- " + parts.joined(separator: ", "))
        }
        if let next = nextPageLine(output.nextPageToken, "in-app products") { lines.append(next) }
        return lines.joined(separator: "\n")
    }

    static func render(convertedPrices output: ToolOutput.ConvertedPrices, regions: [String]?) -> String {
        let prices = output.convertedRegionPrices
        var lines = [
            "\(output.price.display) converted for \(counted(prices.count, "region")) of \(output.packageName)"
                + " (regions version \(output.regionsVersion ?? "unknown")):"
        ]
        let codes: [String]
        if let regions {
            codes = regions
        } else {
            let others = prices.keys.filter { !keyMarkets.contains($0) }.sorted()
            codes = Array((keyMarkets.filter { prices[$0] != nil } + others).prefix(convertedPricesShown))
        }
        for code in codes {
            guard let converted = prices[code] else {
                lines.append("- \(code): not in Google's result")
                continue
            }
            let tax = converted.taxAmount.map { " (tax \($0.display))" } ?? ""
            lines.append("- \(code): \(converted.price?.display ?? "no price")\(tax)")
        }
        let omitted = prices.keys.filter { !codes.contains($0) }.count
        if omitted > 0 { lines.append("… \(omitted) more regions in structuredContent; pass regions to show others.") }
        if let other = output.convertedOtherRegionsPrice {
            let values = [other.usdPrice, other.eurPrice].compactMap { $0?.display }
            if !values.isEmpty { lines.append("Other regions: \(values.joined(separator: ", "))") }
        }
        return lines.joined(separator: "\n")
    }
}
