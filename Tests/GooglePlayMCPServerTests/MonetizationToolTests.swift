import Foundation
import GoogleAuthKit
import GooglePlayKit
import GooglePlayMCPSDK
import Synchronization
import Testing

@testable import GooglePlayMCPServer

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let app = "/androidpublisher/v3/applications/com.example.app"

private func text(of result: CallTool.Result) throws -> String {
    let content = try #require(result.content.first)
    guard case .text(let value, _, _) = content else {
        throw GoogleAPIError.invalidConfiguration(reason: "expected a text content block")
    }
    return value
}

private func structured<Output: Decodable>(_ type: Output.Type, of result: CallTool.Result) throws -> Output {
    let value = try #require(result.structuredContent)
    return try JSONDecoder().decode(type, from: JSONEncoder().encode(value))
}

private func bodyText(_ request: URLRequest) -> String? {
    if let body = request.httpBody { return String(data: body, encoding: .utf8) }
    guard let stream = request.httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let read = stream.read(&buffer, maxLength: buffer.count)
        if read <= 0 { break }
        data.append(buffer, count: read)
    }
    return String(data: data, encoding: .utf8)
}

private struct CatalogRequest: Sendable {
    let method: String
    let path: String
    let query: String?
    let body: String?

    func json() throws -> [String: Any] {
        let data = Data(try #require(body).utf8)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private final class CatalogLog: Sendable {
    private let entries = Mutex<[CatalogRequest]>([])

    func record(_ request: URLRequest) -> CatalogRequest {
        let path = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath } ?? ""
        let entry = CatalogRequest(
            method: request.httpMethod ?? "GET", path: path, query: request.url?.query, body: bodyText(request))
        entries.withLock { $0.append(entry) }
        return entry
    }

    var all: [CatalogRequest] { entries.withLock { $0 } }
    var last: CatalogRequest? { all.last }
}

/// 170 regional prices, to check that a summary never lists them all.
private let manyRegions: String = {
    let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
    var codes = ["US", "GB", "DE"]
    outer: for first in letters {
        for second in letters {
            let code = "\(first)\(second)"
            if !codes.contains(code) { codes.append(code) }
            if codes.count == 170 { break outer }
        }
    }
    return codes.map { #"{"regionCode":"\#($0)","price":{"currencyCode":"USD","units":"4","nanos":990000000}}"# }
        .joined(separator: ",")
}()

private let subscription = """
    {"packageName":"com.example.app","productId":"premium_monthly","futureField":true,
     "listings":[{"languageCode":"en-US","title":"Premium","description":"Every feature"}],
     "basePlans":[{"basePlanId":"monthly","state":"ACTIVE","autoRenewingBasePlanType":{"billingPeriodDuration":"P1M"},
       "regionalConfigs":[\(manyRegions)],"otherRegionsConfig":{"usdPrice":{"currencyCode":"USD","units":"4"}}},
      {"basePlanId":"yearly","state":"DRAFT","prepaidBasePlanType":{"billingPeriodDuration":"P1Y"}}]}
    """

private let oneTimeProduct = """
    {"packageName":"com.example.app","productId":"coins_100","listings":[{"languageCode":"en-US","title":"100 coins"}],
     "purchaseOptions":[{"purchaseOptionId":"buy","state":"ACTIVE","buyOption":{"legacyCompatible":true},
       "regionalPricingAndAvailabilityConfigs":[{"regionCode":"US","price":{"currencyCode":"USD","nanos":990000000},"availability":"AVAILABLE"}]},
      {"purchaseOptionId":"rent","state":"DRAFT","rentOption":{"rentalPeriod":"P7D"}}]}
    """

/// Answers the catalog endpoints with fictional resources, logging every request. `override`
/// answers first when it returns a response.
private func catalogProvider(
    _ log: CatalogLog,
    override: @escaping @Sendable (CatalogRequest) -> (Int, String)? = { _ in nil }
) -> PlayTools.ClientProvider {
    stubClientProvider { request in
        let entry = log.record(request)
        if let answer = override(entry) { return answer }
        let path = entry.path
        switch entry.method {
        case "GET" where path.hasSuffix("/subscriptions"):
            return (200, #"{"subscriptions":[\#(subscription)],"nextPageToken":"page-2"}"#)
        case "GET" where path.hasSuffix("/subscriptions:batchGet"):
            return (200, #"{"subscriptions":[\#(subscription),{"productId":"basic"}]}"#)
        case "GET" where path.hasSuffix("/offers") && path.contains("/subscriptions/"):
            return (
                200,
                #"{"subscriptionOffers":[{"productId":"premium_monthly","basePlanId":"monthly","offerId":"intro","state":"ACTIVE","#
                    + #""phases":[{"duration":"P1W","recurrenceCount":1}],"regionalConfigs":[{"regionCode":"US"}],"offerTags":[{"tag":"trial"}]},"#
                    + #"{"productId":"premium_monthly","basePlanId":"monthly","offerId":"winback","state":"DRAFT","endTime":"2026-12-31T00:00:00Z"}]}"#
            )
        case "GET" where path.contains("/subscriptions/") && path.contains("/offers/"):
            return (200, #"{"productId":"premium_monthly","basePlanId":"monthly","offerId":"intro","state":"ACTIVE"}"#)
        case "GET" where path.contains("/subscriptions/"):
            return (200, subscription)
        case "GET" where path.hasSuffix("/oneTimeProducts"):
            return (200, #"{"oneTimeProducts":[\#(oneTimeProduct)]}"#)
        case "GET" where path.hasSuffix("/oneTimeProducts:batchGet"):
            return (200, #"{"oneTimeProducts":[\#(oneTimeProduct)]}"#)
        case "GET" where path.hasSuffix("/offers"):
            return (
                200,
                #"{"oneTimeProductOffers":[{"productId":"coins_100","purchaseOptionId":"buy","offerId":"spring","state":"ACTIVE","discountedOffer":{},"#
                    + #""regionalPricingAndAvailabilityConfigs":[{"regionCode":"US"}]}],"nextPageToken":"more"}"#
            )
        case "GET" where path.contains("/oneTimeProducts/"):
            return (200, oneTimeProduct)
        case "GET" where path.hasSuffix("/inappproducts"):
            return (
                200,
                #"{"inappproduct":[{"sku":"coins_legacy","status":"active","purchaseType":"managedUser","defaultLanguage":"en-US","#
                    + #""defaultPrice":{"priceMicros":"990000","currency":"USD"},"prices":{"US":{},"DE":{}},"listings":{"en-US":{"title":"Coins"}}}]}"#
            )
        case "GET" where path.contains("/inappproducts"):
            return (200, #"{"sku":"coins_legacy","status":"active"}"#)
        case "POST" where path.hasSuffix(":convertRegionPrices"):
            return (
                200,
                #"{"regionVersion":{"version":"2022/02"},"convertedOtherRegionsPrice":{"usdPrice":{"currencyCode":"USD","units":"4","nanos":990000000},"#
                    + #""eurPrice":{"currencyCode":"EUR","units":"4","nanos":590000000}},"convertedRegionPrices":{"# + manyConverted + "}}"
            )
        case "POST" where path.hasSuffix("/offers:batchGet") && path.contains("/subscriptions/"):
            return (200, #"{"subscriptionOffers":[{"offerId":"a"},{"offerId":"b"}]}"#)
        case "POST" where path.hasSuffix("/offers:batchGet"):
            return (200, #"{"oneTimeProductOffers":[{"offerId":"spring","state":"ACTIVE"}]}"#)
        case "POST" where path.hasSuffix(":batchUpdate"):
            return (200, #"{"oneTimeProductOffers":[{"offerId":"spring","state":"DRAFT"}]}"#)
        case "POST" where path.hasSuffix("purchaseOptions:batchUpdateStates"):
            return (200, #"{"oneTimeProducts":[\#(oneTimeProduct)]}"#)
        case "POST" where path.hasSuffix(":batchDelete") || path.hasSuffix(":migratePrices"):
            return (200, "{}")
        case "POST" where path.contains("/basePlans/") && !path.contains("/offers"):
            return (200, subscription)
        case "POST" where path.contains("/offers/") && path.hasSuffix(":cancel"):
            return (200, #"{"offerId":"spring","state":"CANCELLED"}"#)
        case "POST" where path.contains("/offers/"):
            return (200, #"{"offerId":"intro","state":"ACTIVE"}"#)
        case "POST", "PATCH", "PUT":
            return (200, entry.body ?? "{}")
        case "DELETE":
            return (204, "")
        default:
            return (404, #"{"error":{"message":"unexpected \#(entry.method) \#(path)"}}"#)
        }
    }
}

private let manyConverted: String = {
    let codes = ["US", "DE", "JP"] + (0..<57).map { "Q\(Character(UnicodeScalar(65 + $0 % 26) ?? "A"))\($0)" }
    return codes.map {
        #""\#($0)":{"regionCode":"\#($0)","price":{"currencyCode":"USD","units":"4","nanos":990000000},"taxAmount":{"currencyCode":"USD","units":"0"}}"#
    }
    .joined(separator: ",")
}()

private func call(
    _ name: String, _ arguments: [String: Value], writes: Bool = true, provider: @escaping PlayTools.ClientProvider
) async throws -> CallTool.Result {
    var all = arguments
    all["packageName"] = .string("com.example.app")
    return try await PlayTools.call(name: name, arguments: all, writesEnabled: writes, clientProvider: provider)
}

/// The message of the error a call throws, or `nil` if it succeeds.
private func failure(_ name: String, _ arguments: [String: Value], provider: @escaping PlayTools.ClientProvider) async -> String? {
    do {
        _ = try await call(name, arguments, provider: provider)
        return nil
    } catch {
        return error.localizedDescription
    }
}

@Suite("Product catalog read tools", .serialized)
struct MonetizationReadToolTests {

    @Test("play_list_subscriptions summarizes base plans and offers without listing every price")
    func listSubscriptions() async throws {
        let log = CatalogLog()
        let result = try await call("play_list_subscriptions", [:], writes: false, provider: catalogProvider(log))
        let rendered = try text(of: result)
        #expect(rendered.contains(#"- premium_monthly "Premium" — 2 base plans, 2 offers"#))
        #expect(
            rendered.contains(
                "monthly: ACTIVE, auto-renewing, billed every P1M, 170 regional prices (US USD 4.99, GB USD 4.99, DE USD 4.99, +167 more), 2 offers"
            ))
        #expect(rendered.contains("yearly: DRAFT, prepaid (no renewal), billed every P1Y, no regional prices, 0 offers"))
        #expect(rendered.contains(#"pageToken "page-2""#))
        #expect(!rendered.contains("AB USD"))
        #expect(rendered.count < 2_000)

        let payload = try structured(ToolOutput.Subscriptions.self, of: result)
        #expect(payload.subscriptions.first?.basePlans.first?.regionalPrices.count == 170)
        #expect(payload.subscriptions.first?.json["futureField"] == .bool(true))
        #expect(payload.offerCounts == ["premium_monthly/monthly": 2])
        #expect(payload.offerCountsComplete == true)
        #expect(payload.nextPageToken == "page-2")

        let list = try #require(log.all.first { $0.path == "\(app)/subscriptions" })
        #expect(list.query == "pageSize=20")
        #expect(log.all.contains { $0.path == "\(app)/subscriptions/-/basePlans/-/offers" && $0.query == "pageSize=1000" })
        #expect(!log.all.contains { $0.path.contains("/edits") })
    }

    @Test("productIds read subscriptions in full, by get for one and batchGet for several")
    func getSubscriptions() async throws {
        let log = CatalogLog()
        let one = try await call(
            "play_list_subscriptions", ["productIds": .array([.string("premium_monthly")]), "includeOfferCounts": .bool(false)],
            writes: false, provider: catalogProvider(log))
        #expect(try text(of: one).contains("[en-US] Premium: Every feature"))
        #expect(try text(of: one).contains("other regions: USD 4.00"))
        #expect(log.all.map(\.path) == ["\(app)/subscriptions/premium_monthly"])

        let several = try await call(
            "play_list_subscriptions", ["productIds": .array([.string("premium_monthly"), .string("basic")])], writes: false,
            provider: catalogProvider(log))
        #expect(try structured(ToolOutput.Subscriptions.self, of: several).subscriptions.count == 2)
        #expect(
            log.all.contains { $0.path == "\(app)/subscriptions:batchGet" && $0.query == "productIds=premium_monthly&productIds=basic" })
    }

    @Test("a refused offer count still returns the subscriptions, and says why counts are missing")
    func offerCountsUnavailable() async throws {
        let log = CatalogLog()
        let result = try await call(
            "play_list_subscriptions", [:], writes: false,
            provider: catalogProvider(log) { $0.path.hasSuffix("/offers") ? (403, #"{"error":{"message":"denied"}}"#) : nil })
        #expect(try text(of: result).contains("Offer counts unavailable"))
        #expect(try structured(ToolOutput.Subscriptions.self, of: result).offerCounts == nil)
    }

    @Test(
        "subscription read arguments are checked before any request",
        arguments: [
            ["productIds": Value.array([.string("a")]), "pageToken": .string("t")],
            ["productIds": .array([.string("a"), .string("a")])],
            ["productIds": .array([.string("a:archive")])],
            ["pageSize": .int(0)],
            ["pageSize": .int(101)],
            ["includeOfferCounts": .string("maybe")],
        ])
    func subscriptionValidation(arguments: [String: Value]) async throws {
        let log = CatalogLog()
        #expect(await failure("play_list_subscriptions", arguments, provider: catalogProvider(log)) != nil)
        #expect(log.all.isEmpty)
    }

    @Test("play_list_subscription_offers lists across parents, and reads named offers by get or batchGet")
    func subscriptionOffers() async throws {
        let log = CatalogLog()
        let all = try await call("play_list_subscription_offers", [:], writes: false, provider: catalogProvider(log))
        let rendered = try text(of: all)
        #expect(rendered.contains("premium_monthly/monthly/intro: ACTIVE, phases P1W×1, 1 region, tags trial"))
        #expect(rendered.contains("winback: DRAFT, phases none, 0 regions, available now to 2026-12-31T00:00:00Z"))
        #expect(log.last?.path == "\(app)/subscriptions/-/basePlans/-/offers")
        #expect(log.last?.query == "pageSize=50")

        _ = try await call(
            "play_list_subscription_offers",
            ["productId": .string("premium_monthly"), "basePlanId": .string("monthly"), "offerIds": .array([.string("intro")])],
            writes: false, provider: catalogProvider(log))
        #expect(log.last?.method == "GET")
        #expect(log.last?.path == "\(app)/subscriptions/premium_monthly/basePlans/monthly/offers/intro")

        let batch = try await call(
            "play_list_subscription_offers",
            [
                "productId": .string("premium_monthly"), "basePlanId": .string("monthly"),
                "offerIds": .array([.string("a"), .string("b")]),
            ],
            writes: false, provider: catalogProvider(log))
        #expect(try structured(ToolOutput.SubscriptionOffers.self, of: batch).offers.count == 2)
        #expect(log.last?.method == "POST")
        #expect(log.last?.path == "\(app)/subscriptions/premium_monthly/basePlans/monthly/offers:batchGet")

        let refused = CatalogLog()
        #expect(
            await failure("play_list_subscription_offers", ["basePlanId": .string("monthly")], provider: catalogProvider(refused))
                != nil)
        #expect(
            await failure(
                "play_list_subscription_offers", ["productId": .string("p"), "offerIds": .array([.string("o")])],
                provider: catalogProvider(refused)) != nil)
        #expect(
            await failure(
                "play_list_subscription_offers",
                ["productId": .string("p"), "basePlanId": .string("b"), "offerIds": .array([.string("o")]), "pageToken": .string("t")],
                provider: catalogProvider(refused)) != nil)
        #expect(refused.all.isEmpty)
    }

    @Test("play_list_one_time_products shows purchase options with state, kind, and a few prices")
    func oneTimeProducts() async throws {
        let log = CatalogLog()
        let result = try await call("play_list_one_time_products", ["pageSize": .int(5)], writes: false, provider: catalogProvider(log))
        let rendered = try text(of: result)
        #expect(rendered.contains(#"- coins_100 "100 coins" — 2 purchase options"#))
        #expect(rendered.contains("buy: ACTIVE, buy (legacy compatible), 1 regional price (US USD 0.99)"))
        #expect(rendered.contains("rent: DRAFT, rent, no regional prices"))
        #expect(log.last?.query == "pageSize=5")
        #expect(try structured(ToolOutput.OneTimeProducts.self, of: result).oneTimeProducts.count == 1)

        _ = try await call(
            "play_list_one_time_products", ["productIds": .array([.string("coins_100")])], writes: false,
            provider: catalogProvider(log))
        #expect(log.last?.path == "\(app)/oneTimeProducts/coins_100")
        _ = try await call(
            "play_list_one_time_products", ["productIds": .array([.string("a"), .string("b")])], writes: false,
            provider: catalogProvider(log))
        #expect(log.last?.path == "\(app)/oneTimeProducts:batchGet")
        #expect(
            await failure(
                "play_list_one_time_products", ["productIds": .array([.string("a")]), "pageSize": .int(3)],
                provider: catalogProvider(log)) != nil)
    }

    @Test("play_list_one_time_product_offers lists and batch-reads offers")
    func oneTimeProductOffers() async throws {
        let log = CatalogLog()
        let result = try await call(
            "play_list_one_time_product_offers", ["productId": .string("coins_100")], writes: false, provider: catalogProvider(log))
        #expect(try text(of: result).contains("coins_100/buy/spring: ACTIVE, discounted, 1 region"))
        #expect(try text(of: result).contains(#"pageToken "more""#))
        #expect(log.last?.path == "\(app)/oneTimeProducts/coins_100/purchaseOptions/-/offers")

        _ = try await call(
            "play_list_one_time_product_offers",
            ["productId": .string("coins_100"), "purchaseOptionId": .string("buy"), "offerIds": .array([.string("spring")])],
            writes: false, provider: catalogProvider(log))
        #expect(log.last?.method == "POST")
        #expect(log.last?.path == "\(app)/oneTimeProducts/coins_100/purchaseOptions/buy/offers:batchGet")

        let refused = CatalogLog()
        #expect(
            await failure("play_list_one_time_product_offers", ["purchaseOptionId": .string("buy")], provider: catalogProvider(refused))
                != nil)
        #expect(
            await failure(
                "play_list_one_time_product_offers", ["productId": .string("coins_100"), "offerIds": .array([.string("x")])],
                provider: catalogProvider(refused)) != nil)
        #expect(refused.all.isEmpty)
    }

    @Test("play_list_in_app_products is labelled as the older API")
    func inAppProducts() async throws {
        let log = CatalogLog()
        let result = try await call("play_list_in_app_products", [:], writes: false, provider: catalogProvider(log))
        let rendered = try text(of: result)
        #expect(rendered.contains("older inappproducts API"))
        #expect(rendered.contains(#"coins_legacy: active, managedUser, default USD 0.99, 2 regional prices, "Coins" (en-US)"#))
        #expect(try structured(ToolOutput.InAppProducts.self, of: result).api == "inappproducts")

        _ = try await call(
            "play_list_in_app_products", ["skus": .array([.string("coins_legacy")])], writes: false, provider: catalogProvider(log))
        #expect(log.last?.path == "\(app)/inappproducts/coins_legacy")
        #expect(
            await failure(
                "play_list_in_app_products", ["skus": .array([.string("a")]), "pageToken": .string("t")], provider: catalogProvider(log))
                != nil)
    }

    @Test("play_convert_region_prices shows the largest markets and keeps every region in structuredContent")
    func convertPrices() async throws {
        let log = CatalogLog()
        let result = try await call(
            "play_convert_region_prices", ["price": .string("4.99"), "currencyCode": .string("usd")], writes: false,
            provider: catalogProvider(log))
        let rendered = try text(of: result)
        #expect(rendered.contains("USD 4.99 converted for 60 regions of com.example.app (regions version 2022/02)"))
        #expect(rendered.contains("- US: USD 4.99 (tax USD 0.00)"))
        #expect(rendered.contains("… 48 more regions in structuredContent"))
        #expect(rendered.contains("Other regions: USD 4.99, EUR 4.59"))
        let payload = try structured(ToolOutput.ConvertedPrices.self, of: result)
        #expect(payload.convertedRegionPrices.count == 60)
        #expect(payload.regionsVersion == "2022/02")
        let request = try #require(log.last)
        #expect(request.method == "POST")
        #expect(request.path == "\(app)/pricing:convertRegionPrices")
        // ConvertRegionPricesRequest is {price: Money, productTaxCategoryCode?}; Money's units is an
        // int64 sent as a string, nanos an int32. Nothing else is sent when no tax category is given.
        #expect(try request.json().keys.sorted() == ["price"])
        let price = try #require(try request.json()["price"] as? [String: Any])
        #expect(price.keys.sorted() == ["currencyCode", "nanos", "units"])
        #expect(price["units"] as? String == "4")
        #expect(price["nanos"] as? Int == 990_000_000)
        #expect(price["currencyCode"] as? String == "USD")

        let picked = try await call(
            "play_convert_region_prices",
            ["price": .string("1"), "currencyCode": .string("EUR"), "regions": .array([.string("jp"), .string("ZZ")])],
            writes: false, provider: catalogProvider(log))
        #expect(try text(of: picked).contains("- JP: USD 4.99"))
        #expect(try text(of: picked).contains("- ZZ: not in Google's result"))
    }

    @Test("a malformed price fails before any request, and a failed conversion is not retried")
    func convertPricesValidation() async throws {
        let log = CatalogLog()
        #expect(
            await failure(
                "play_convert_region_prices", ["price": .string("4,99"), "currencyCode": .string("USD")], provider: catalogProvider(log))
                != nil)
        #expect(await failure("play_convert_region_prices", ["price": .string("4.99")], provider: catalogProvider(log)) != nil)
        #expect(log.all.isEmpty)

        let busy = CatalogLog()
        #expect(
            await failure(
                "play_convert_region_prices", ["price": .string("4.99"), "currencyCode": .string("USD")],
                provider: catalogProvider(busy) { _ in (503, #"{"error":{"message":"busy"}}"#) }) != nil)
        #expect(busy.all.count == 1)
    }
}

@Suite("Product catalog write tools", .serialized)
struct MonetizationWriteToolTests {

    static let writeTools = [
        "play_manage_subscription", "play_manage_base_plan", "play_manage_subscription_offer", "play_manage_one_time_product",
        "play_manage_purchase_options", "play_manage_one_time_product_offer", "play_manage_in_app_product",
    ]

    @Test("catalog write tools are hidden and refused while writes are disabled", arguments: writeTools)
    func gated(tool: String) async throws {
        #expect(!PlayTools.specs(writesEnabled: false).contains { $0.name == tool })
        #expect(PlayTools.specs(writesEnabled: true).contains { $0.name == tool && !$0.isReadOnly })
        let log = CatalogLog()
        do {
            _ = try await call(tool, ["action": .string("delete")], writes: false, provider: catalogProvider(log))
            Issue.record("Expected \(tool) to be refused")
        } catch let error as GoogleAPIError {
            #expect(error.localizedDescription.contains("GOOGLE_PLAY_ENABLE_WRITES"))
        }
        #expect(log.all.isEmpty)
    }

    @Test("catalog writes are not edit-scoped: no commit arguments, and their descriptions say so", arguments: writeTools)
    func notEditScoped(tool: String) throws {
        let spec = try #require(PlayTools.allSpecs.first { $0.name == tool })
        #expect(Set(spec.arguments.map(\.name)).isDisjoint(with: PlayTools.commitArguments.map(\.name)))
        #expect(spec.description.contains("not edit-scoped"))
    }

    @Test("every catalog read tool is read-only")
    func readsAreReadOnly() {
        for spec in PlayTools.monetizationReadSpecs {
            #expect(spec.isReadOnly)
            #expect(PlayTools.specs(writesEnabled: false).contains { $0.name == spec.name })
        }
    }

    @Test("play_manage_subscription create fills the ids into the body and sends productId and regionsVersion")
    func createSubscription() async throws {
        let log = CatalogLog()
        let result = try await call(
            "play_manage_subscription",
            [
                "action": .string("create"), "productId": .string("premium_monthly"), "regionsVersion": .string("2022/02"),
                "body": .string(#"{"listings":[{"languageCode":"en-US","title":"Premium"}]}"#),
            ],
            provider: catalogProvider(log))
        let rendered = try text(of: result)
        #expect(rendered.contains("Created subscription premium_monthly for com.example.app"))
        #expect(rendered.contains("Applied immediately"))
        let payload = try structured(ToolOutput.CatalogWrite.self, of: result)
        #expect(payload.subscription?.productId == "premium_monthly")
        #expect(payload.regionsVersion == "2022/02")
        let request = try #require(log.last)
        #expect(request.method == "POST")
        #expect(request.path == "\(app)/subscriptions")
        #expect(request.query == "productId=premium_monthly&regionsVersion.version=2022%2F02")
        let body = try request.json()
        #expect(body["productId"] as? String == "premium_monthly")
        #expect(body["packageName"] as? String == "com.example.app")
        #expect(log.all.count == 1)
    }

    @Test("play_manage_subscription update derives the mask from the body unless one is given")
    func updateSubscription() async throws {
        let log = CatalogLog()
        let body = #"{"productId":"premium_monthly","listings":[],"basePlans":[]}"#
        let derived = try await call(
            "play_manage_subscription",
            [
                "action": .string("update"), "productId": .string("premium_monthly"), "regionsVersion": .string("2022/02"),
                "body": .string(body), "latencyTolerance": .string("PRODUCT_UPDATE_LATENCY_TOLERANCE_LATENCY_TOLERANT"),
            ],
            provider: catalogProvider(log))
        #expect(try structured(ToolOutput.CatalogWrite.self, of: derived).updateMask == "basePlans,listings")
        #expect(log.last?.method == "PATCH")
        #expect(log.last?.path == "\(app)/subscriptions/premium_monthly")
        #expect(
            log.last?.query
                == "updateMask=basePlans%2Clistings&regionsVersion.version=2022%2F02&latencyTolerance=PRODUCT_UPDATE_LATENCY_TOLERANCE_LATENCY_TOLERANT"
        )

        _ = try await call(
            "play_manage_subscription",
            [
                "action": .string("update"), "productId": .string("premium_monthly"), "regionsVersion": .string("2022/02"),
                "body": .string(body), "updateMask": .string("listings"), "allowMissing": .bool(true),
            ],
            provider: catalogProvider(log))
        #expect(log.last?.query == "updateMask=listings&regionsVersion.version=2022%2F02&allowMissing=true")
    }

    @Test(
        "subscription write arguments are checked before any request",
        arguments: [
            ["action": Value.string("create"), "productId": .string("p"), "regionsVersion": .string("v"), "body": .string("[]")],
            ["action": .string("create"), "productId": .string("p"), "regionsVersion": .string("v"), "body": .string("{")],
            [
                "action": .string("create"), "productId": .string("p"), "regionsVersion": .string("v"),
                "body": .string(#"{"productId":"q"}"#),
            ],
            ["action": .string("create"), "productId": .string("p"), "regionsVersion": .string("v"), "body": .string(#"{"productId":5}"#)],
            ["action": .string("create"), "productId": .string("p"), "body": .string("{}")],
            [
                "action": .string("create"), "productId": .string("p"), "regionsVersion": .string("v"), "body": .string("{}"),
                "updateMask": .string("x"),
            ],
            [
                "action": .string("update"), "productId": .string("p"), "regionsVersion": .string("v"),
                "body": .string(#"{"productId":"p"}"#),
            ],
            [
                "action": .string("update"), "productId": .string("p"), "regionsVersion": .string("v"), "body": .string("{}"),
                "updateMask": .string("a b"),
            ],
            [
                "action": .string("update"), "productId": .string("p"), "regionsVersion": .string("v"), "body": .string("{}"),
                "latencyTolerance": .string("fast"),
            ],
            ["action": .string("archive"), "productId": .string("p")],
            ["productId": .string("p")],
            ["action": .string("delete"), "productId": .string(".."), "confirmDelete": .bool(true)],
            ["action": .string("delete"), "productId": .string("p"), "confirmDelete": .string("maybe")],
        ])
    func subscriptionWriteValidation(arguments: [String: Value]) async throws {
        let log = CatalogLog()
        #expect(await failure("play_manage_subscription", arguments, provider: catalogProvider(log)) != nil)
        #expect(log.all.isEmpty)
    }

    @Test("deleting a subscription needs confirmDelete and names it")
    func deleteSubscription() async throws {
        let log = CatalogLog()
        let refused = await failure(
            "play_manage_subscription", ["action": .string("delete"), "productId": .string("premium_monthly")],
            provider: catalogProvider(log))
        #expect(refused?.contains("deletes subscription 'premium_monthly' of com.example.app") == true)
        #expect(refused?.contains("confirmDelete: true") == true)
        #expect(log.all.isEmpty)

        let result = try await call(
            "play_manage_subscription",
            ["action": .string("delete"), "productId": .string("premium_monthly"), "confirmDelete": .bool(true)],
            provider: catalogProvider(log))
        #expect(try text(of: result).contains("Deleted subscription premium_monthly"))
        #expect(log.all.map(\.method) == ["DELETE"])
        #expect(log.last?.path == "\(app)/subscriptions/premium_monthly")
    }

    @Test("a refused catalog write surfaces Google's message and is not retried")
    func writeFailure() async throws {
        let log = CatalogLog()
        let message = await failure(
            "play_manage_subscription",
            [
                "action": .string("update"), "productId": .string("p"), "regionsVersion": .string("v"),
                "body": .string(#"{"listings":[]}"#),
            ],
            provider: catalogProvider(log) { _ in (503, #"{"error":{"message":"try later"}}"#) })
        #expect(message?.contains("try later") == true)
        #expect(log.all.count == 1)
    }

    @Test("play_manage_base_plan activates and deactivates, reporting the new state")
    func basePlanState() async throws {
        let log = CatalogLog()
        let result = try await call(
            "play_manage_base_plan",
            ["action": .string("activate"), "productId": .string("premium_monthly"), "basePlanId": .string("monthly")],
            provider: catalogProvider(log))
        #expect(try text(of: result).contains("Activated base plan 'monthly' of subscription 'premium_monthly'"))
        #expect(try text(of: result).contains("its state is now ACTIVE"))
        #expect(log.last?.path == "\(app)/subscriptions/premium_monthly/basePlans/monthly:activate")
        #expect(try log.last?.json()["basePlanId"] as? String == "monthly")

        _ = try await call(
            "play_manage_base_plan",
            ["action": .string("deactivate"), "productId": .string("premium_monthly"), "basePlanId": .string("monthly")],
            provider: catalogProvider(log))
        #expect(log.last?.path == "\(app)/subscriptions/premium_monthly/basePlans/monthly:deactivate")
        #expect(
            await failure(
                "play_manage_base_plan",
                ["action": .string("activate"), "productId": .string("p"), "basePlanId": .string("b"), "confirmDelete": .bool(true)],
                provider: catalogProvider(log)) != nil)
        #expect(log.all.count == 2)
    }

    @Test("deleting a base plan needs confirmDelete")
    func deleteBasePlan() async throws {
        let log = CatalogLog()
        let arguments: [String: Value] = [
            "action": .string("delete"), "productId": .string("premium_monthly"), "basePlanId": .string("yearly"),
        ]
        let refused = await failure("play_manage_base_plan", arguments, provider: catalogProvider(log))
        #expect(refused?.contains("base plan 'yearly' of subscription 'premium_monthly'") == true)
        #expect(log.all.isEmpty)
        _ = try await call(
            "play_manage_base_plan", arguments.merging(["confirmDelete": .bool(true)]) { $1 }, provider: catalogProvider(log))
        #expect(log.all.map(\.method) == ["DELETE"])
        #expect(log.last?.path == "\(app)/subscriptions/premium_monthly/basePlans/yearly")
    }

    @Test("migrating prices needs confirmPriceMigration and names the regions")
    func migratePrices() async throws {
        let log = CatalogLog()
        let body =
            #"{"regionalPriceMigrations":[{"regionCode":"US","oldestAllowedPriceVersionTime":"2026-01-01T00:00:00Z","priceIncreaseType":"PRICE_INCREASE_TYPE_OPT_OUT"}]}"#
        let arguments: [String: Value] = [
            "action": .string("migratePrices"), "productId": .string("premium_monthly"), "basePlanId": .string("monthly"),
            "body": .string(body), "regionsVersion": .string("2022/02"),
        ]
        let refused = await failure("play_manage_base_plan", arguments, provider: catalogProvider(log))
        #expect(refused?.contains("base plan 'monthly' of subscription 'premium_monthly'") == true)
        #expect(refused?.contains("US (before 2026-01-01T00:00:00Z)") == true)
        #expect(refused?.contains("confirmPriceMigration: true") == true)
        #expect(log.all.isEmpty)

        let result = try await call(
            "play_manage_base_plan", arguments.merging(["confirmPriceMigration": .bool(true)]) { $1 }, provider: catalogProvider(log))
        #expect(try structured(ToolOutput.CatalogWrite.self, of: result).regionalPriceMigrations?.first?.regionCode == "US")
        let request = try #require(log.last)
        #expect(request.path == "\(app)/subscriptions/premium_monthly/basePlans/monthly:migratePrices")
        let sent = try request.json()
        #expect(sent["productId"] as? String == "premium_monthly")
        #expect((sent["regionsVersion"] as? [String: Any])?["version"] as? String == "2022/02")
        #expect(log.all.count == 1)
    }

    @Test(
        "malformed price migrations fail before any request",
        arguments: [
            #"{"regionalPriceMigrations":[]}"#,
            #"{"regionalPriceMigrations":[{"regionCode":"usa","oldestAllowedPriceVersionTime":"2026-01-01T00:00:00Z"}]}"#,
            #"{"regionalPriceMigrations":[{"regionCode":"US","oldestAllowedPriceVersionTime":"yesterday"}]}"#,
            #"{"regionalPriceMigrations":[{"regionCode":"US","oldestAllowedPriceVersionTime":"2026-01-01T00:00:00Z","priceIncreaseType":"BIG"}]}"#,
            #"{"regionalPriceMigrations":[{"regionCode":"US","oldestAllowedPriceVersionTime":"2026-01-01T00:00:00Z","extra":1}]}"#,
            #"{"regionalPriceMigrations":[{"regionCode":"US","oldestAllowedPriceVersionTime":"2026-01-01T00:00:00Z"},{"regionCode":"US","oldestAllowedPriceVersionTime":"2026-01-01T00:00:00.5Z"}]}"#,
            #"{"regionalPriceMigrations":["US"]}"#,
            #"{"regionsVersion":{"version":"2022/02"},"regionalPriceMigrations":[]}"#,
            #"{"basePlanId":"other","regionalPriceMigrations":[]}"#,
        ])
    func migratePricesValidation(body: String) async throws {
        let log = CatalogLog()
        let message = await failure(
            "play_manage_base_plan",
            [
                "action": .string("migratePrices"), "productId": .string("p"), "basePlanId": .string("b"), "body": .string(body),
                "regionsVersion": .string("2022/02"), "confirmPriceMigration": .bool(true),
            ],
            provider: catalogProvider(log))
        #expect(message != nil)
        #expect(log.all.isEmpty)
    }

    @Test("play_manage_subscription_offer creates, updates, changes state, and deletes with confirmation")
    func subscriptionOffer() async throws {
        let log = CatalogLog()
        let ids: [String: Value] = [
            "productId": .string("premium_monthly"), "basePlanId": .string("monthly"), "offerId": .string("intro"),
        ]
        let create = try await call(
            "play_manage_subscription_offer",
            ids.merging([
                "action": .string("create"), "regionsVersion": .string("2022/02"), "body": .string(#"{"phases":[]}"#),
            ]) { $1 },
            provider: catalogProvider(log))
        #expect(try text(of: create).contains("Created offer 'intro' of base plan 'monthly'"))
        #expect(log.last?.path == "\(app)/subscriptions/premium_monthly/basePlans/monthly/offers")
        #expect(log.last?.query == "offerId=intro&regionsVersion.version=2022%2F02")
        #expect(try log.last?.json()["basePlanId"] as? String == "monthly")

        _ = try await call(
            "play_manage_subscription_offer",
            ids.merging([
                "action": .string("update"), "regionsVersion": .string("2022/02"),
                "body": .string(#"{"phases":[],"state":"ACTIVE","offerTags":[]}"#),
            ]) { $1 },
            provider: catalogProvider(log))
        #expect(log.last?.method == "PATCH")
        #expect(log.last?.query == "updateMask=offerTags%2Cphases&regionsVersion.version=2022%2F02")

        for action in ["activate", "deactivate"] {
            let result = try await call(
                "play_manage_subscription_offer", ids.merging(["action": .string(action)]) { $1 }, provider: catalogProvider(log))
            #expect(log.last?.path == "\(app)/subscriptions/premium_monthly/basePlans/monthly/offers/intro:\(action)")
            #expect(try structured(ToolOutput.CatalogWrite.self, of: result).subscriptionOffer?.state == "ACTIVE")
        }

        let count = log.all.count
        let refused = await failure(
            "play_manage_subscription_offer", ids.merging(["action": .string("delete")]) { $1 }, provider: catalogProvider(log))
        #expect(refused?.contains("offer 'intro' of base plan 'monthly' of subscription 'premium_monthly'") == true)
        #expect(
            await failure(
                "play_manage_subscription_offer",
                ids.merging(["action": .string("create"), "body": .string(#"{"offerId":"other"}"#), "regionsVersion": .string("v")]) {
                    $1
                },
                provider: catalogProvider(log)) != nil)
        #expect(log.all.count == count)
        _ = try await call(
            "play_manage_subscription_offer", ids.merging(["action": .string("delete"), "confirmDelete": .bool(true)]) { $1 },
            provider: catalogProvider(log))
        #expect(log.last?.method == "DELETE")
        #expect(log.last?.path == "\(app)/subscriptions/premium_monthly/basePlans/monthly/offers/intro")
    }

    @Test("play_manage_one_time_product saves on Google's lower-case patch path and deletes with confirmation")
    func oneTimeProduct() async throws {
        let log = CatalogLog()
        let result = try await call(
            "play_manage_one_time_product",
            [
                "action": .string("update"), "productId": .string("coins_100"), "regionsVersion": .string("2022/02"),
                "allowMissing": .bool(true), "body": .string(#"{"listings":[],"purchaseOptions":[],"regionsVersion":{"version":"x"}}"#),
            ],
            provider: catalogProvider(log))
        #expect(try text(of: result).contains("Saved one-time product coins_100 for com.example.app (fields: listings,purchaseOptions)"))
        #expect(log.last?.method == "PATCH")
        #expect(log.last?.path == "\(app)/onetimeproducts/coins_100")
        #expect(log.last?.query == "allowMissing=true&updateMask=listings%2CpurchaseOptions&regionsVersion.version=2022%2F02")

        let refused = await failure(
            "play_manage_one_time_product", ["action": .string("delete"), "productId": .string("coins_100")],
            provider: catalogProvider(log))
        #expect(refused?.contains("one-time product 'coins_100' of com.example.app") == true)
        #expect(log.all.count == 1)
        _ = try await call(
            "play_manage_one_time_product",
            ["action": .string("delete"), "productId": .string("coins_100"), "confirmDelete": .bool(true)],
            provider: catalogProvider(log))
        #expect(log.last?.method == "DELETE")
        #expect(log.last?.path == "\(app)/oneTimeProducts/coins_100")
        #expect(
            await failure(
                "play_manage_one_time_product",
                ["action": .string("update"), "productId": .string("coins_100"), "regionsVersion": .string("v"), "body": .string("{}")],
                provider: catalogProvider(log))?.contains("no field to change") == true)
    }

    @Test("play_manage_purchase_options changes states in one request and deletes one option per request")
    func purchaseOptions() async throws {
        let log = CatalogLog()
        let result = try await call(
            "play_manage_purchase_options",
            ["action": .string("activate"), "productId": .string("coins_100"), "purchaseOptionIds": .array([.string("buy")])],
            provider: catalogProvider(log))
        #expect(try text(of: result).contains("Activated purchase options buy of coins_100 (com.example.app); states now: buy ACTIVE"))
        #expect(log.all.count == 1)
        #expect(log.last?.path == "\(app)/oneTimeProducts/coins_100/purchaseOptions:batchUpdateStates")

        let deleteArguments: [String: Value] = [
            "action": .string("delete"), "productId": .string("coins_100"),
            "purchaseOptionIds": .array([.string("buy"), .string("rent")]), "force": .bool(true),
        ]
        let refused = await failure("play_manage_purchase_options", deleteArguments, provider: catalogProvider(log))
        #expect(refused?.contains("purchase options buy, rent of one-time product 'coins_100'") == true)
        #expect(refused?.contains("every offer under them") == true)
        #expect(log.all.count == 1)
        _ = try await call(
            "play_manage_purchase_options", deleteArguments.merging(["confirmDelete": .bool(true)]) { $1 },
            provider: catalogProvider(log))
        #expect(log.all.filter { $0.path.hasSuffix("purchaseOptions:batchDelete") }.count == 2)

        #expect(
            await failure(
                "play_manage_purchase_options", ["action": .string("activate"), "productId": .string("coins_100")],
                provider: catalogProvider(log)) != nil)
        #expect(
            await failure(
                "play_manage_purchase_options",
                [
                    "action": .string("activate"), "productId": .string("coins_100"), "purchaseOptionIds": .array([.string("buy")]),
                    "force": .bool(true),
                ],
                provider: catalogProvider(log)) != nil)
        #expect(log.all.count == 3)
    }

    @Test("play_manage_one_time_product_offer saves through batchUpdate, and cancel and delete need confirmation")
    func oneTimeProductOffer() async throws {
        let log = CatalogLog()
        let ids: [String: Value] = ["productId": .string("coins_100"), "purchaseOptionId": .string("buy")]
        let saved = try await call(
            "play_manage_one_time_product_offer",
            ids.merging([
                "action": .string("update"), "offerId": .string("spring"), "regionsVersion": .string("2022/02"),
                "allowMissing": .bool(true), "body": .string(#"{"discountedOffer":{}}"#),
            ]) { $1 },
            provider: catalogProvider(log))
        #expect(try text(of: saved).contains("Saved (fields: discountedOffer) offer 'spring' of purchase option 'buy'"))
        let request = try #require(log.last)
        #expect(request.path == "\(app)/oneTimeProducts/coins_100/purchaseOptions/buy/offers:batchUpdate")
        let update = try #require((try request.json()["requests"] as? [[String: Any]])?.first)
        #expect((update["oneTimeProductOffer"] as? [String: Any])?["offerId"] as? String == "spring")
        #expect((update["oneTimeProductOffer"] as? [String: Any])?["purchaseOptionId"] as? String == "buy")
        #expect(update["allowMissing"] as? Bool == true)

        _ = try await call(
            "play_manage_one_time_product_offer",
            ids.merging(["action": .string("activate"), "offerId": .string("spring")]) { $1 }, provider: catalogProvider(log))
        #expect(log.last?.path == "\(app)/oneTimeProducts/coins_100/purchaseOptions/buy/offers/spring:activate")

        let count = log.all.count
        let cancelRefused = await failure(
            "play_manage_one_time_product_offer", ids.merging(["action": .string("cancel"), "offerId": .string("spring")]) { $1 },
            provider: catalogProvider(log))
        #expect(cancelRefused?.contains("cancels offer 'spring'") == true)
        #expect(cancelRefused?.contains("pending order") == true)
        #expect(log.all.count == count)
        let cancelled = try await call(
            "play_manage_one_time_product_offer",
            ids.merging(["action": .string("cancel"), "offerId": .string("spring"), "confirmCancel": .bool(true)]) { $1 },
            provider: catalogProvider(log))
        #expect(try text(of: cancelled).contains("its state is now CANCELLED"))
        #expect(log.last?.path == "\(app)/oneTimeProducts/coins_100/purchaseOptions/buy/offers/spring:cancel")

        let deleteRefused = await failure(
            "play_manage_one_time_product_offer",
            ids.merging(["action": .string("delete"), "offerIds": .array([.string("a"), .string("b")])]) { $1 },
            provider: catalogProvider(log))
        #expect(deleteRefused?.contains("deletes offers a, b of purchase option 'buy'") == true)
        #expect(
            await failure(
                "play_manage_one_time_product_offer",
                ids.merging(["action": .string("delete"), "offerId": .string("a"), "offerIds": .array([.string("b")])]) { $1 },
                provider: catalogProvider(log)) != nil)
        #expect(
            await failure(
                "play_manage_one_time_product_offer", ids.merging(["action": .string("delete")]) { $1 }, provider: catalogProvider(log))
                != nil)
        #expect(log.all.count == count + 1)
        _ = try await call(
            "play_manage_one_time_product_offer",
            ids.merging(["action": .string("delete"), "offerId": .string("a"), "confirmDelete": .bool(true)]) { $1 },
            provider: catalogProvider(log))
        #expect(log.last?.path == "\(app)/oneTimeProducts/coins_100/purchaseOptions/buy/offers:batchDelete")
    }

    @Test("play_manage_in_app_product inserts, patches, replaces, and deletes through the older API")
    func inAppProduct() async throws {
        let log = CatalogLog()
        let body = Value.string(#"{"status":"active","defaultPrice":{"priceMicros":"990000","currency":"USD"}}"#)
        let inserted = try await call(
            "play_manage_in_app_product",
            ["action": .string("insert"), "sku": .string("coins_legacy"), "body": body, "autoConvertMissingPrices": .bool(true)],
            provider: catalogProvider(log))
        #expect(try text(of: inserted).contains("Created in-app product coins_legacy of com.example.app (older inappproducts API)"))
        #expect(try text(of: inserted).contains("default USD 0.99"))
        #expect(log.last?.method == "POST")
        #expect(log.last?.path == "\(app)/inappproducts")
        #expect(log.last?.query == "autoConvertMissingPrices=true")
        #expect(try log.last?.json()["sku"] as? String == "coins_legacy")

        _ = try await call(
            "play_manage_in_app_product", ["action": .string("patch"), "sku": .string("coins_legacy"), "body": body],
            provider: catalogProvider(log))
        #expect(log.last?.method == "PATCH")
        #expect(log.last?.path == "\(app)/inappproducts/coins_legacy")

        _ = try await call(
            "play_manage_in_app_product",
            ["action": .string("update"), "sku": .string("coins_legacy"), "body": body, "allowMissing": .bool(true)],
            provider: catalogProvider(log))
        #expect(log.last?.method == "PUT")
        #expect(log.last?.query == "allowMissing=true")

        #expect(
            await failure(
                "play_manage_in_app_product",
                ["action": .string("insert"), "sku": .string("coins_legacy"), "body": body, "allowMissing": .bool(true)],
                provider: catalogProvider(log)) != nil)
        let refused = await failure(
            "play_manage_in_app_product", ["action": .string("delete"), "sku": .string("coins_legacy")], provider: catalogProvider(log))
        #expect(refused?.contains("in-app product 'coins_legacy' of com.example.app") == true)
        #expect(log.all.count == 3)
        _ = try await call(
            "play_manage_in_app_product",
            ["action": .string("delete"), "sku": .string("coins_legacy"), "confirmDelete": .bool(true)],
            provider: catalogProvider(log))
        #expect(log.last?.method == "DELETE")
    }

    @Test("an RFC 3339 check accepts fractional seconds and offsets, and refuses anything else")
    func rfc3339() {
        #expect(PlayTools.isRFC3339("2026-01-01T00:00:00Z"))
        #expect(PlayTools.isRFC3339("2026-01-01T00:00:00.250Z"))
        #expect(PlayTools.isRFC3339("2026-01-01T00:00:00+02:00"))
        #expect(!PlayTools.isRFC3339("2026-01-01"))
    }
}

/// Google's refusal when it has switched the older in-app products API off for an app.
private let migrateRefusal =
    #"{"error":{"code":403,"message":"Please migrate to the new publishing API.","status":"PERMISSION_DENIED"}}"#

@Suite("Retired in-app products API", .serialized)
struct LegacyInAppProductsRefusalTests {

    /// Answers every `inappproducts` request with `status` and `body`, and everything else as usual.
    private func refusing(_ log: CatalogLog, status: Int = 403, body: String = migrateRefusal) -> PlayTools.ClientProvider {
        catalogProvider(log) { $0.path.contains("/inappproducts") ? (status, body) : nil }
    }

    private func expectGuidance(_ message: String?, original: String = "Please migrate to the new publishing API.") {
        #expect(message?.contains("Google API error (403)") == true)
        #expect(message?.contains("Google has retired the older in-app products API (inappproducts) for this app") == true)
        #expect(message?.contains("play_list_one_time_products") == true)
        #expect(message?.contains("play_manage_one_time_product ") == true)
        #expect(message?.contains(original) == true)
    }

    @Test("play_list_in_app_products says what to use instead, keeping Google's sentence")
    func listRefused() async throws {
        let log = CatalogLog()
        let listed = await failure("play_list_in_app_products", [:], provider: refusing(log))
        expectGuidance(listed, original: "Please migrate to the new publishing API. (PERMISSION_DENIED)")
        let one = await failure("play_list_in_app_products", ["skus": .array([.string("coins_legacy")])], provider: refusing(log))
        expectGuidance(one)
        let several = await failure(
            "play_list_in_app_products", ["skus": .array([.string("a"), .string("b")])], provider: refusing(log))
        expectGuidance(several)
        #expect(log.all.count == 3)
    }

    @Test("play_manage_in_app_product says what to use instead for every action", arguments: ["insert", "patch", "update", "delete"])
    func manageRefused(action: String) async throws {
        let log = CatalogLog()
        var arguments: [String: Value] = ["action": .string(action), "sku": .string("coins_legacy")]
        if action == "delete" {
            arguments["confirmDelete"] = .bool(true)
        } else {
            arguments["body"] = .string(#"{"status":"active","purchaseType":"managedUser"}"#)
        }
        expectGuidance(await failure("play_manage_in_app_product", arguments, provider: refusing(log)))
        #expect(log.all.count == 1)
    }

    @Test("the match ignores case and also reads a body that is not Google's JSON envelope")
    func matchIgnoresCase() async throws {
        let shouted = await failure(
            "play_list_in_app_products", [:],
            provider: refusing(
                CatalogLog(), body: #"{"error":{"message":"PLEASE MIGRATE TO THE NEW PUBLISHING API."}}"#))
        expectGuidance(shouted, original: "PLEASE MIGRATE TO THE NEW PUBLISHING API.")
        let plain = await failure(
            "play_list_in_app_products", [:], provider: refusing(CatalogLog(), body: "Please migrate to the new publishing API."))
        expectGuidance(plain)
    }

    @Test("other refusals, other statuses, and other tools are left as Google sent them")
    func otherErrorsUnchanged() async throws {
        let denied = await failure(
            "play_list_in_app_products", [:],
            provider: refusing(
                CatalogLog(), body: #"{"error":{"message":"The caller does not have permission","status":"PERMISSION_DENIED"}}"#))
        #expect(denied == "Google API error (403): The caller does not have permission (PERMISSION_DENIED)")

        let unauthorized = await failure("play_list_in_app_products", [:], provider: refusing(CatalogLog(), status: 401))
        #expect(unauthorized == "Google API error (401): Please migrate to the new publishing API. (PERMISSION_DENIED)")

        let otherTool = await failure(
            "play_list_one_time_products", [:],
            provider: catalogProvider(CatalogLog()) { $0.path.contains("/oneTimeProducts") ? (403, migrateRefusal) : nil })
        #expect(otherTool == "Google API error (403): Please migrate to the new publishing API. (PERMISSION_DENIED)")
    }

    @Test("legacyInAppProductsGuidance leaves errors that are not Google's refusal alone")
    func guidanceHelper() {
        let config = GoogleAPIError.invalidConfiguration(reason: "migrate to the new publishing API")
        guard case .invalidConfiguration = PlayTools.legacyInAppProductsGuidance(config) else {
            Issue.record("expected the configuration error back")
            return
        }
        guard case .apiError(403, let body) = PlayTools.legacyInAppProductsGuidance(.apiError(statusCode: 403, body: migrateRefusal))
        else {
            Issue.record("expected a 403")
            return
        }
        #expect(body.hasPrefix("Google has retired the older in-app products API"))
    }
}
