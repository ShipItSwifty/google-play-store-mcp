import Foundation
import GoogleAuthKit
import Synchronization
import Testing

@testable import GooglePlayKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let app = "/androidpublisher/v3/applications/com.example.app"
private let package = "com.example.app"

private func makeClient(
    handler: @escaping MockURLProtocol.Handler
) -> (client: GooglePlayClient, sessionID: String) {
    let (session, sessionID) = makeMockSession(handler: handler)
    return (GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .immediate), sessionID)
}

/// A client whose every request is answered with `json`, and a way to read the one request
/// each call made.
private struct Recorder {
    let client: GooglePlayClient
    let sessionID: String

    init(_ json: String = "{}", status: Int = 200) {
        (client, sessionID) = makeClient { _ in .json(json, statusCode: status) }
    }

    var requests: [RecordedRequest] { MockURLProtocol.requests(for: sessionID) }

    var last: RecordedRequest? { requests.last }

    /// The last request's body as a dictionary, so assertions do not depend on key order.
    func lastBody() throws -> [String: Any] {
        let data = try #require(last?.body)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private let subscriptionJSON = """
    {"packageName":"com.example.app","productId":"premium_monthly","futureField":{"nested":[1,true,null]},
     "listings":[{"languageCode":"en-US","title":"Premium","description":"All features"}],
     "basePlans":[{"basePlanId":"monthly","state":"ACTIVE",
       "autoRenewingBasePlanType":{"billingPeriodDuration":"P1M"},
       "regionalConfigs":[{"regionCode":"US","newSubscriberAvailability":true,"price":{"currencyCode":"USD","units":"4","nanos":990000000}},
                          {"regionCode":"DE","price":{"currencyCode":"EUR","units":"5"}}],
       "otherRegionsConfig":{"usdPrice":{"currencyCode":"USD","units":"4","nanos":990000000},"eurPrice":{"currencyCode":"EUR","units":"4","nanos":500000000}},
       "offerTags":[{"tag":"main"}]},
      {"basePlanId":"yearly-prepaid","state":"DRAFT","prepaidBasePlanType":{"billingPeriodDuration":"P1Y"}},
      {"basePlanId":"installments","installmentsBasePlanType":{"billingPeriodDuration":"P1M","renewalType":"RENEWAL_TYPE_RENEWS_WITH_COMMITMENT","committedPaymentsCount":12}}]}
    """

@Suite("Monetization models")
struct GooglePlayMonetizationModelTests {

    @Test("a resource keeps every field through a decode and encode, including unknown ones")
    func resourceRoundTrip() throws {
        let decoded = try JSONDecoder().decode(GooglePlaySubscription.self, from: Data(subscriptionJSON.utf8))
        let reencoded = try JSONDecoder().decode(GooglePlayJSON.self, from: JSONEncoder().encode(decoded))
        let original = try JSONDecoder().decode(GooglePlayJSON.self, from: Data(subscriptionJSON.utf8))
        #expect(reencoded == original)
        #expect(decoded.json["futureField"]?["nested"] == .array([.number(1), .bool(true), .null]))
    }

    @Test("typed accessors read base plan type, period, renewal, and prices")
    func basePlanAccessors() throws {
        let subscription = try JSONDecoder().decode(GooglePlaySubscription.self, from: Data(subscriptionJSON.utf8))
        #expect(subscription.productId == "premium_monthly")
        #expect(subscription.listings.first?.title == "Premium")
        let plans = subscription.basePlans
        #expect(plans.map(\.type) == ["autoRenewing", "prepaid", "installments"])
        #expect(plans.map(\.billingPeriodDuration) == ["P1M", "P1Y", "P1M"])
        #expect(plans[0].renewalDescription == "auto-renewing")
        #expect(plans[1].renewalDescription == "prepaid (no renewal)")
        #expect(plans[2].renewalDescription == "installments (RENEWAL_TYPE_RENEWS_WITH_COMMITMENT, 12 committed payments)")
        #expect(plans[0].regionalPrices.map(\.regionCode) == ["US", "DE"])
        #expect(plans[0].regionalPrices.first?.price?.display == "USD 4.99")
        #expect(plans[0].regionalPrices.first?.available == true)
        #expect(plans[0].regionalPrices.last?.price?.display == "EUR 5.00")
        #expect(plans[0].otherRegionsPrices.map(\.display) == ["USD 4.99", "EUR 4.50"])
        #expect(plans[0].offerTags == ["main"])
        #expect(plans[2].state == nil)
        #expect(GooglePlayBasePlan(json: [:]).renewalDescription == nil)
    }

    @Test("one-time products, purchase options, offers, and in-app products expose their key fields")
    func otherAccessors() throws {
        let product = try JSONDecoder().decode(
            GooglePlayOneTimeProduct.self,
            from: Data(
                #"""
                {"productId":"coins_100","regionsVersion":{"version":"2022/02"},"listings":[{"languageCode":"en-US","title":"Coins"}],
                 "purchaseOptions":[{"purchaseOptionId":"buy","state":"ACTIVE","buyOption":{"legacyCompatible":true},
                   "regionalPricingAndAvailabilityConfigs":[{"regionCode":"US","availability":"AVAILABLE","price":{"currencyCode":"USD","nanos":990000000}},
                                                            {"regionCode":"FR","availability":"NO_LONGER_AVAILABLE"}]},
                   {"purchaseOptionId":"rent","rentOption":{"rentalPeriod":"P7D"}}]}
                """#.utf8))
        #expect(product.regionsVersion == "2022/02")
        #expect(product.purchaseOptions.map(\.type) == ["buy", "rent"])
        #expect(product.purchaseOptions[0].legacyCompatible == true)
        #expect(product.purchaseOptions[0].regionalPrices.map(\.available) == [true, false])
        #expect(product.purchaseOptions[0].regionalPrices.first?.price?.display == "USD 0.99")

        let offer = GooglePlayOneTimeProductOffer(json: [
            "offerId": .string("spring"), "preOrderOffer": .object([:]),
            "regionalPricingAndAvailabilityConfigs": .array([.object([:]), .object([:])]),
        ])
        #expect(offer.type == "preOrder")
        #expect(offer.regionCount == 2)

        let subscriptionOffer = try JSONDecoder().decode(
            GooglePlaySubscriptionOffer.self,
            from: Data(#"{"offerId":"intro","phases":[{"duration":"P1W","recurrenceCount":1},{"duration":"P1M"}]}"#.utf8))
        #expect(subscriptionOffer.phases.map(\.duration) == ["P1W", "P1M"])
        #expect(subscriptionOffer.phases.map(\.recurrenceCount) == [1, nil])

        let legacy = GooglePlayInAppProduct(json: [
            "sku": .string("coins_100"),
            "defaultPrice": .object(["priceMicros": .string("1990000"), "currency": .string("USD")]),
            "prices": .object(["US": .object([:]), "DE": .object([:])]),
            "listings": .object(["en-US": .object(["title": .string("Coins")])]),
        ])
        #expect(legacy.defaultPrice?.display == "USD 1.99")
        #expect(legacy.regionalPriceCount == 2)
        #expect(legacy.titles == ["en-US": "Coins"])
        #expect(GooglePlayLegacyPrice(priceMicros: "x", currency: "USD").display == "USD ?")
    }

    @Test(
        "decimal amounts parse into exact units and nanos",
        arguments: [
            ("4.99", "4", 990_000_000), ("0", "0", 0), ("12.5", "12", 500_000_000), ("0.000000001", "0", 1),
            ("1000", "1000", 0),
        ])
    func moneyParses(amount: String, units: String, nanos: Int) throws {
        let money = try GooglePlayMoney.parse(amount: amount, currencyCode: "usd")
        #expect(money == GooglePlayMoney(currencyCode: "USD", units: units, nanos: nanos))
    }

    @Test("malformed amounts and currencies are refused", arguments: ["-1", "4.", ".5", "4,99", "1.0000000001", "abc", ""])
    func moneyRefused(amount: String) {
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayMoney.parse(amount: amount, currencyCode: "USD") }
    }

    @Test("a currency must be three letters")
    func currencyRefused() {
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayMoney.parse(amount: "1", currencyCode: "US") }
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayMoney.parse(amount: "1", currencyCode: "U5D") }
    }

    @Test("money renders with at least two decimal places")
    func moneyDisplay() {
        #expect(GooglePlayMoney(currencyCode: "JPY", units: "650").display == "JPY 650.00")
        #expect(GooglePlayMoney(currencyCode: "USD", units: "0", nanos: 123_400_000).decimal == "0.1234")
        #expect(GooglePlayMoney(currencyCode: "USD", units: "-1", nanos: -500_000_000).decimal == "-1.50")
        #expect(GooglePlayMoney().display == "? 0.00")
    }

    @Test("a JSON object parses, and anything else is refused with the argument's name")
    func jsonObjectParsing() throws {
        #expect(try GooglePlayJSON.object(parsing: #"{"a":"b","n":1.5}"#)["n"] == .number(1.5))
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayJSON.object(parsing: "[1]") }
        do {
            _ = try GooglePlayJSON.object(parsing: "{", name: "body")
            Issue.record("expected a failure")
        } catch {
            #expect(error.localizedDescription.contains("body is not valid JSON"))
        }
        #expect(GooglePlayJSON.string("x").numberValue == nil)
        #expect(GooglePlayJSON.number(1).stringValue == nil)
        #expect(GooglePlayJSON.null["key"] == nil)
    }

    @Test("offer counts sum per subscription and per base plan")
    func offerCounts() {
        let counts = GooglePlayOfferCounts(counts: ["a/x": 2, "a/y": 1, "ab/x": 5], complete: true)
        #expect(counts.count(productId: "a") == 3)
        #expect(counts.count(productId: "a", basePlanId: "y") == 1)
        #expect(counts.count(productId: "b", basePlanId: "x") == 0)
    }
}

@Suite("Monetization identifiers")
struct GooglePlayMonetizationSegmentTests {

    @Test(
        "catalog ids cannot add segments, start a query, end the path, or start a custom method",
        arguments: [("a/b", "a%2Fb"), ("a?b", "a%3Fb"), ("a#b", "a%23b"), ("../x", "..%2Fx"), ("premium_monthly", "premium_monthly")])
    func encoded(value: String, expected: String) throws {
        #expect(try GooglePlayClient.monetizationSegment(value, name: "productId") == expected)
    }

    @Test("'..', '.', empty, and ':' are refused", arguments: ["..", ".", "", "x:archive"])
    func refused(value: String) {
        #expect(throws: GoogleAPIError.self) { _ = try GooglePlayClient.monetizationSegment(value, name: "productId") }
    }

    @Test("query values are strictly percent-encoded")
    func queryEncoding() {
        #expect(GooglePlayClient.catalogQuery([("a", "2022/02"), ("b", nil), ("c", "x&y=z")]) == "?a=2022%2F02&c=x%26y%3Dz")
        #expect(GooglePlayClient.catalogQuery([("a", nil)]) == "")
    }
}

@Suite("Monetization requests", .serialized)
struct GooglePlayMonetizationRequestTests {

    // MARK: Subscriptions

    @Test("subscriptions list, get, and batchGet")
    func subscriptionReads() async throws {
        let recorder = Recorder(#"{"subscriptions":[\#(subscriptionJSON)],"nextPageToken":"next"}"#)
        let page = try await recorder.client.listSubscriptions(packageName: package, pageSize: 10, pageToken: "t 1")
        #expect(page.items.first?.productId == "premium_monthly")
        #expect(page.nextPageToken == "next")
        #expect(recorder.last?.method == "GET")
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions")
        #expect(recorder.last?.query == "pageSize=10&pageToken=t%201")

        let batch = try await recorder.client.getSubscriptions(packageName: package, productIds: ["a", "b"])
        #expect(batch.count == 1)
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions:batchGet")
        #expect(recorder.last?.query == "productIds=a&productIds=b")

        let single = Recorder(subscriptionJSON)
        _ = try await single.client.getSubscription(packageName: package, productId: "premium/monthly")
        #expect(single.last?.encodedPath == "\(app)/subscriptions/premium%2Fmonthly")
    }

    @Test("an empty page token reads as the last page, and page sizes are bounded")
    func pageBounds() async throws {
        let recorder = Recorder(#"{"subscriptions":[],"nextPageToken":""}"#)
        #expect(try await recorder.client.listSubscriptions(packageName: package).nextPageToken == nil)
        #expect(recorder.last?.query == nil)
        await #expect(throws: GoogleAPIError.self) {
            _ = try await recorder.client.listSubscriptions(packageName: package, pageSize: 0)
        }
        await #expect(throws: GoogleAPIError.self) {
            _ = try await recorder.client.listOneTimeProducts(packageName: package, pageSize: 1_001)
        }
        #expect(recorder.requests.count == 1)
    }

    @Test("batch id lists are checked before any request")
    func batchValidation() async throws {
        let recorder = Recorder()
        let tooMany = (0...GooglePlayClient.monetizationBatchLimit).map { "p\($0)" }
        for ids in [[], ["a", "a"], tooMany, ["a/../b", ".."]] {
            await #expect(throws: GoogleAPIError.self) {
                _ = try await recorder.client.getSubscriptions(packageName: package, productIds: ids)
            }
        }
        #expect(recorder.requests.isEmpty)
    }

    @Test("subscription create, patch, and delete")
    func subscriptionWrites() async throws {
        let recorder = Recorder(subscriptionJSON)
        let body = GooglePlaySubscription(json: ["productId": .string("premium_monthly"), "listings": .array([])])
        _ = try await recorder.client.createSubscription(
            packageName: package, productId: "premium_monthly", subscription: body, regionsVersion: "2022/02")
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions")
        #expect(recorder.last?.query == "productId=premium_monthly&regionsVersion.version=2022%2F02")
        #expect(try recorder.lastBody()["productId"] as? String == "premium_monthly")

        _ = try await recorder.client.patchSubscription(
            packageName: package, productId: "premium_monthly", subscription: body, updateMask: "listings,basePlans",
            regionsVersion: "2022/02", allowMissing: true, latencyTolerance: .latencyTolerant)
        #expect(recorder.last?.method == "PATCH")
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions/premium_monthly")
        #expect(
            recorder.last?.query
                == "updateMask=listings%2CbasePlans&regionsVersion.version=2022%2F02&allowMissing=true"
                + "&latencyTolerance=PRODUCT_UPDATE_LATENCY_TOLERANCE_LATENCY_TOLERANT")

        try await recorder.client.deleteSubscription(packageName: package, productId: "premium_monthly")
        #expect(recorder.last?.method == "DELETE")
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions/premium_monthly")

        await #expect(throws: GoogleAPIError.self) {
            _ = try await recorder.client.patchSubscription(
                packageName: package, productId: "p", subscription: body, updateMask: " ", regionsVersion: "2022/02")
        }
        await #expect(throws: GoogleAPIError.self) {
            _ = try await recorder.client.createSubscription(
                packageName: package, productId: "p", subscription: body, regionsVersion: "")
        }
        #expect(recorder.requests.count == 3)
    }

    // MARK: Base plans

    @Test("base plan activate, deactivate, delete, and migratePrices")
    func basePlanWrites() async throws {
        let recorder = Recorder(subscriptionJSON)
        _ = try await recorder.client.activateBasePlan(packageName: package, productId: "premium_monthly", basePlanId: "monthly")
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions/premium_monthly/basePlans/monthly:activate")
        let activate = try recorder.lastBody()
        #expect(activate["packageName"] as? String == package)
        #expect(activate["basePlanId"] as? String == "monthly")
        #expect(activate["latencyTolerance"] == nil)

        _ = try await recorder.client.deactivateBasePlan(
            packageName: package, productId: "premium_monthly", basePlanId: "monthly", latencyTolerance: .latencySensitive)
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions/premium_monthly/basePlans/monthly:deactivate")
        #expect(try recorder.lastBody()["latencyTolerance"] as? String == "PRODUCT_UPDATE_LATENCY_TOLERANCE_LATENCY_SENSITIVE")

        try await recorder.client.deleteBasePlan(packageName: package, productId: "premium_monthly", basePlanId: "monthly")
        #expect(recorder.last?.method == "DELETE")
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions/premium_monthly/basePlans/monthly")

        try await recorder.client.migrateBasePlanPrices(
            packageName: package, productId: "premium_monthly", basePlanId: "monthly",
            regionalPriceMigrations: [
                GooglePlayRegionalPriceMigration(
                    regionCode: "US", oldestAllowedPriceVersionTime: "2026-01-01T00:00:00Z",
                    priceIncreaseType: "PRICE_INCREASE_TYPE_OPT_IN")
            ],
            regionsVersion: "2022/02")
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions/premium_monthly/basePlans/monthly:migratePrices")
        let migrate = try recorder.lastBody()
        #expect((migrate["regionsVersion"] as? [String: Any])?["version"] as? String == "2022/02")
        let regions = try #require(migrate["regionalPriceMigrations"] as? [[String: Any]])
        #expect(regions.first?["regionCode"] as? String == "US")
        #expect(regions.first?["priceIncreaseType"] as? String == "PRICE_INCREASE_TYPE_OPT_IN")

        await #expect(throws: GoogleAPIError.self) {
            try await recorder.client.migrateBasePlanPrices(
                packageName: package, productId: "p", basePlanId: "b", regionalPriceMigrations: [], regionsVersion: "2022/02")
        }
        #expect(recorder.requests.count == 4)
    }

    // MARK: Subscription offers

    @Test("subscription offer reads: list with wildcards, get, and batchGet as a POST")
    func subscriptionOfferReads() async throws {
        let recorder = Recorder(#"{"subscriptionOffers":[{"productId":"p","basePlanId":"b","offerId":"o"}]}"#)
        let page = try await recorder.client.listSubscriptionOffers(
            packageName: package, productId: "-", basePlanId: "-", pageSize: 5)
        #expect(page.items.first?.offerId == "o")
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions/-/basePlans/-/offers")
        #expect(recorder.last?.query == "pageSize=5")

        _ = try await recorder.client.getSubscriptionOffers(
            packageName: package, productId: "p", basePlanId: "b", offerIds: ["o1", "o2"])
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions/p/basePlans/b/offers:batchGet")
        let requests = try #require(try recorder.lastBody()["requests"] as? [[String: Any]])
        #expect(requests.map { $0["offerId"] as? String } == ["o1", "o2"])
        #expect(requests.first?["packageName"] as? String == package)

        let single = Recorder(#"{"offerId":"o"}"#)
        _ = try await single.client.getSubscriptionOffer(packageName: package, productId: "p", basePlanId: "b", offerId: "o")
        #expect(single.last?.method == "GET")
        #expect(single.last?.encodedPath == "\(app)/subscriptions/p/basePlans/b/offers/o")

        await #expect(throws: GoogleAPIError.self) {
            _ = try await recorder.client.listSubscriptionOffers(packageName: package, productId: "-", basePlanId: "b")
        }
        #expect(recorder.requests.count == 2)
    }

    @Test("subscription offer create, patch, activate, deactivate, and delete")
    func subscriptionOfferWrites() async throws {
        let recorder = Recorder(#"{"offerId":"intro","state":"ACTIVE"}"#)
        let offer = GooglePlaySubscriptionOffer(json: ["phases": .array([])])
        _ = try await recorder.client.createSubscriptionOffer(
            packageName: package, productId: "p", basePlanId: "b", offerId: "intro", offer: offer, regionsVersion: "2022/02")
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions/p/basePlans/b/offers")
        #expect(recorder.last?.query == "offerId=intro&regionsVersion.version=2022%2F02")

        _ = try await recorder.client.patchSubscriptionOffer(
            packageName: package, productId: "p", basePlanId: "b", offerId: "intro", offer: offer, updateMask: "phases",
            regionsVersion: "2022/02")
        #expect(recorder.last?.method == "PATCH")
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions/p/basePlans/b/offers/intro")
        #expect(recorder.last?.query == "updateMask=phases&regionsVersion.version=2022%2F02")

        _ = try await recorder.client.activateSubscriptionOffer(
            packageName: package, productId: "p", basePlanId: "b", offerId: "intro")
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions/p/basePlans/b/offers/intro:activate")
        #expect(try recorder.lastBody()["offerId"] as? String == "intro")
        _ = try await recorder.client.deactivateSubscriptionOffer(
            packageName: package, productId: "p", basePlanId: "b", offerId: "intro", latencyTolerance: .latencyTolerant)
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions/p/basePlans/b/offers/intro:deactivate")

        try await recorder.client.deleteSubscriptionOffer(packageName: package, productId: "p", basePlanId: "b", offerId: "intro")
        #expect(recorder.last?.method == "DELETE")
        #expect(recorder.last?.encodedPath == "\(app)/subscriptions/p/basePlans/b/offers/intro")
    }

    @Test("offer counts follow page tokens, and stop at the page limit")
    func countOffers() async throws {
        let (client, sessionID) = makeClient { request in
            if request.url?.query?.contains("pageToken=t2") == true {
                return .json(#"{"subscriptionOffers":[{"productId":"p","basePlanId":"b"}]}"#)
            }
            return .json(
                #"{"subscriptionOffers":[{"productId":"p","basePlanId":"b"},{"productId":"q","basePlanId":"c"}],"nextPageToken":"t2"}"#)
        }
        let counts = try await client.countSubscriptionOffers(packageName: package)
        #expect(counts.complete)
        #expect(counts.counts == ["p/b": 2, "q/c": 1])
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.first?.query == "pageSize=1000")
        #expect(requests.map(\.encodedPath).allSatisfy { $0 == "\(app)/subscriptions/-/basePlans/-/offers" })

        let limited = try await client.countSubscriptionOffers(packageName: package, productId: "p", maxPages: 1)
        #expect(!limited.complete)
        #expect(MockURLProtocol.requests(for: sessionID).last?.encodedPath == "\(app)/subscriptions/p/basePlans/-/offers")
    }

    // MARK: One-time products

    @Test("one-time product list, get, batchGet, patch on its lower-case path, and delete")
    func oneTimeProducts() async throws {
        let recorder = Recorder(#"{"oneTimeProducts":[{"productId":"coins_100"}],"nextPageToken":"n"}"#)
        let page = try await recorder.client.listOneTimeProducts(packageName: package, pageToken: "t")
        #expect(page.items.first?.productId == "coins_100")
        #expect(recorder.last?.encodedPath == "\(app)/oneTimeProducts")
        #expect(recorder.last?.query == "pageToken=t")

        _ = try await recorder.client.getOneTimeProducts(packageName: package, productIds: ["a", "b"])
        #expect(recorder.last?.encodedPath == "\(app)/oneTimeProducts:batchGet")
        #expect(recorder.last?.query == "productIds=a&productIds=b")

        let single = Recorder(#"{"productId":"coins_100"}"#)
        _ = try await single.client.getOneTimeProduct(packageName: package, productId: "coins_100")
        #expect(single.last?.encodedPath == "\(app)/oneTimeProducts/coins_100")

        _ = try await single.client.patchOneTimeProduct(
            packageName: package, productId: "coins_100", product: GooglePlayOneTimeProduct(json: ["listings": .array([])]),
            updateMask: "listings", regionsVersion: "2022/02", allowMissing: true)
        #expect(single.last?.method == "PATCH")
        #expect(single.last?.encodedPath == "\(app)/onetimeproducts/coins_100")
        #expect(single.last?.query == "allowMissing=true&updateMask=listings&regionsVersion.version=2022%2F02")
        #expect(try single.lastBody()["listings"] != nil)

        try await single.client.deleteOneTimeProduct(packageName: package, productId: "coins_100", latencyTolerance: .latencyTolerant)
        #expect(single.last?.method == "DELETE")
        #expect(single.last?.encodedPath == "\(app)/oneTimeProducts/coins_100")
        #expect(single.last?.query == "latencyTolerance=PRODUCT_UPDATE_LATENCY_TOLERANCE_LATENCY_TOLERANT")
    }

    @Test("purchase option states change in one batch request")
    func purchaseOptionStates() async throws {
        let recorder = Recorder(#"{"oneTimeProducts":[{"productId":"coins_100"}]}"#)
        let products = try await recorder.client.updatePurchaseOptionStates(
            packageName: package, productId: "coins_100", purchaseOptionIds: ["buy", "rent"], activate: true)
        #expect(products.count == 1)
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.encodedPath == "\(app)/oneTimeProducts/coins_100/purchaseOptions:batchUpdateStates")
        let requests = try #require(try recorder.lastBody()["requests"] as? [[String: Any]])
        let first = try #require(requests.first?["activatePurchaseOptionRequest"] as? [String: Any])
        #expect(first["purchaseOptionId"] as? String == "buy")
        #expect(first["productId"] as? String == "coins_100")
        #expect(requests.count == 2)

        _ = try await recorder.client.updatePurchaseOptionStates(
            packageName: package, productId: "coins_100", purchaseOptionIds: ["buy"], activate: false)
        let deactivate = try #require(try recorder.lastBody()["requests"] as? [[String: Any]])
        #expect(deactivate.first?["deactivatePurchaseOptionRequest"] != nil)
    }

    @Test("purchase options are deleted one request each, since a batch may not repeat a product")
    func purchaseOptionDeletes() async throws {
        let recorder = Recorder("")
        try await recorder.client.deletePurchaseOptions(
            packageName: package, productId: "coins_100", purchaseOptionIds: ["buy", "rent"], force: true)
        #expect(recorder.requests.count == 2)
        #expect(recorder.requests.allSatisfy { $0.encodedPath == "\(app)/oneTimeProducts/coins_100/purchaseOptions:batchDelete" })
        let requests = try #require(try recorder.lastBody()["requests"] as? [[String: Any]])
        #expect(requests.count == 1)
        #expect(requests.first?["purchaseOptionId"] as? String == "rent")
        #expect(requests.first?["force"] as? Bool == true)
    }

    @Test("a purchase option delete that fails part way names what was already deleted")
    func purchaseOptionPartialFailure() async throws {
        let calls = Mutex(0)
        let (client, sessionID) = makeClient { _ in
            let call = calls.withLock { count in
                count += 1
                return count
            }
            return call == 2 ? .error(statusCode: 400, body: #"{"error":{"message":"has offers"}}"#) : .empty()
        }
        do {
            try await client.deletePurchaseOptions(packageName: package, productId: "coins_100", purchaseOptionIds: ["buy", "rent"])
            Issue.record("expected a failure")
        } catch {
            #expect(error.localizedDescription.contains("has offers"))
            #expect(error.localizedDescription.contains("already deleted purchase options buy"))
        }
        #expect(MockURLProtocol.requests(for: sessionID).count == 2)
    }

    // MARK: One-time product offers

    @Test("one-time product offer list, batchGet, batchUpdate, state changes, and batchDelete")
    func oneTimeProductOffers() async throws {
        let recorder = Recorder(#"{"oneTimeProductOffers":[{"offerId":"spring","state":"ACTIVE"}]}"#)
        _ = try await recorder.client.listOneTimeProductOffers(packageName: package, productId: "coins_100", purchaseOptionId: "-")
        #expect(recorder.last?.method == "GET")
        #expect(recorder.last?.encodedPath == "\(app)/oneTimeProducts/coins_100/purchaseOptions/-/offers")

        _ = try await recorder.client.getOneTimeProductOffers(
            packageName: package, productId: "coins_100", purchaseOptionId: "buy", offerIds: ["spring"])
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.encodedPath == "\(app)/oneTimeProducts/coins_100/purchaseOptions/buy/offers:batchGet")

        let saved = try await recorder.client.saveOneTimeProductOffer(
            packageName: package, productId: "coins_100", purchaseOptionId: "buy",
            offer: GooglePlayOneTimeProductOffer(json: ["offerId": .string("spring"), "discountedOffer": .object([:])]),
            updateMask: "discountedOffer", regionsVersion: "2022/02", allowMissing: true)
        #expect(saved.offerId == "spring")
        #expect(recorder.last?.encodedPath == "\(app)/oneTimeProducts/coins_100/purchaseOptions/buy/offers:batchUpdate")
        let update = try #require((try recorder.lastBody()["requests"] as? [[String: Any]])?.first)
        #expect(update["updateMask"] as? String == "discountedOffer")
        #expect(update["allowMissing"] as? Bool == true)
        #expect((update["regionsVersion"] as? [String: Any])?["version"] as? String == "2022/02")
        #expect((update["oneTimeProductOffer"] as? [String: Any])?["offerId"] as? String == "spring")

        for (verb, call) in [
            ("activate", recorder.client.activateOneTimeProductOffer),
            ("deactivate", recorder.client.deactivateOneTimeProductOffer),
            ("cancel", recorder.client.cancelOneTimeProductOffer),
        ] {
            _ = try await call(package, "coins_100", "buy", "spring", nil)
            #expect(recorder.last?.method == "POST")
            #expect(recorder.last?.encodedPath == "\(app)/oneTimeProducts/coins_100/purchaseOptions/buy/offers/spring:\(verb)")
            #expect(try recorder.lastBody()["purchaseOptionId"] as? String == "buy")
        }

        try await recorder.client.deleteOneTimeProductOffers(
            packageName: package, productId: "coins_100", purchaseOptionId: "buy", offerIds: ["a", "b"])
        #expect(recorder.last?.encodedPath == "\(app)/oneTimeProducts/coins_100/purchaseOptions/buy/offers:batchDelete")
        #expect((try recorder.lastBody()["requests"] as? [[String: Any]])?.count == 2)
    }

    @Test("a batchUpdate that returns no offer is reported, and an offer needs an id")
    func saveOfferEdgeCases() async throws {
        let recorder = Recorder("{}")
        await #expect(throws: GoogleAPIError.self) {
            _ = try await recorder.client.saveOneTimeProductOffer(
                packageName: package, productId: "p", purchaseOptionId: "o",
                offer: GooglePlayOneTimeProductOffer(json: ["offerId": .string("x")]), updateMask: "a", regionsVersion: "v")
        }
        await #expect(throws: GoogleAPIError.self) {
            _ = try await recorder.client.saveOneTimeProductOffer(
                packageName: package, productId: "p", purchaseOptionId: "o", offer: GooglePlayOneTimeProductOffer(json: [:]),
                updateMask: "a", regionsVersion: "v")
        }
        await #expect(throws: GoogleAPIError.self) {
            _ = try await recorder.client.listOneTimeProductOffers(packageName: package, productId: "-", purchaseOptionId: "buy")
        }
        #expect(recorder.requests.count == 1)
    }

    // MARK: In-app products

    @Test("in-app product list, get, batchGet, insert, patch, update, and delete")
    func inAppProducts() async throws {
        let recorder = Recorder(#"{"inappproduct":[{"sku":"coins_100"}],"tokenPagination":{"nextPageToken":"n"}}"#)
        let page = try await recorder.client.listInAppProducts(packageName: package, pageToken: "t")
        #expect(page.items.first?.sku == "coins_100")
        #expect(page.nextPageToken == "n")
        #expect(recorder.last?.encodedPath == "\(app)/inappproducts")
        #expect(recorder.last?.query == "token=t")

        _ = try await recorder.client.getInAppProducts(packageName: package, skus: ["a", "b"])
        #expect(recorder.last?.encodedPath == "\(app)/inappproducts:batchGet")
        #expect(recorder.last?.query == "sku=a&sku=b")

        let single = Recorder(#"{"sku":"coins_100"}"#)
        _ = try await single.client.getInAppProduct(packageName: package, sku: "coins_100")
        #expect(single.last?.encodedPath == "\(app)/inappproducts/coins_100")

        let product = GooglePlayInAppProduct(json: ["sku": .string("coins_100"), "status": .string("active")])
        _ = try await single.client.insertInAppProduct(packageName: package, product: product, autoConvertMissingPrices: true)
        #expect(single.last?.method == "POST")
        #expect(single.last?.encodedPath == "\(app)/inappproducts")
        #expect(single.last?.query == "autoConvertMissingPrices=true")

        _ = try await single.client.patchInAppProduct(
            packageName: package, sku: "coins_100", product: product, latencyTolerance: .latencyTolerant)
        #expect(single.last?.method == "PATCH")
        #expect(single.last?.query == "latencyTolerance=PRODUCT_UPDATE_LATENCY_TOLERANCE_LATENCY_TOLERANT")

        _ = try await single.client.updateInAppProduct(
            packageName: package, sku: "coins_100", product: product, allowMissing: true, autoConvertMissingPrices: false)
        #expect(single.last?.method == "PUT")
        #expect(single.last?.encodedPath == "\(app)/inappproducts/coins_100")
        #expect(single.last?.query == "allowMissing=true&autoConvertMissingPrices=false")
        #expect(try single.lastBody()["status"] as? String == "active")

        try await single.client.deleteInAppProduct(packageName: package, sku: "coins_100")
        #expect(single.last?.method == "DELETE")
        #expect(single.last?.query == nil)
    }

    // MARK: Pricing and retries

    @Test("convertRegionPrices posts the price and decodes every region")
    func convertRegionPrices() async throws {
        let recorder = Recorder(
            #"""
            {"convertedRegionPrices":{"US":{"regionCode":"US","price":{"currencyCode":"USD","units":"4","nanos":990000000},"taxAmount":{"currencyCode":"USD"}}},
             "convertedOtherRegionsPrice":{"usdPrice":{"currencyCode":"USD","units":"4"}},"regionVersion":{"version":"2022/02"}}
            """#)
        let result = try await recorder.client.convertRegionPrices(
            packageName: package, price: GooglePlayMoney(currencyCode: "USD", units: "4", nanos: 990_000_000),
            productTaxCategoryCode: "tax-1")
        #expect(result.regionVersion?.version == "2022/02")
        #expect(result.convertedRegionPrices?["US"]?.price?.display == "USD 4.99")
        #expect(result.convertedOtherRegionsPrice?.usdPrice?.display == "USD 4.00")
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.encodedPath == "\(app)/pricing:convertRegionPrices")
        let body = try recorder.lastBody()
        #expect(body["productTaxCategoryCode"] as? String == "tax-1")
        #expect((body["price"] as? [String: Any])?["units"] as? String == "4")
    }

    @Test("POSTs that only read are never retried; catalog GETs and PUTs are")
    func retries() async throws {
        let failing = Recorder(#"{"error":{"message":"busy"}}"#, status: 503)
        await #expect(throws: GoogleAPIError.self) {
            _ = try await failing.client.convertRegionPrices(packageName: package, price: GooglePlayMoney(currencyCode: "USD", units: "1"))
        }
        #expect(failing.requests.count == 1)
        await #expect(throws: GoogleAPIError.self) {
            _ = try await failing.client.getSubscriptionOffers(packageName: package, productId: "p", basePlanId: "b", offerIds: ["o"])
        }
        #expect(failing.requests.count == 2)
        await #expect(throws: GoogleAPIError.self) {
            _ = try await failing.client.patchSubscription(
                packageName: package, productId: "p", subscription: GooglePlaySubscription(json: [:]), updateMask: "listings",
                regionsVersion: "2022/02")
        }
        #expect(failing.requests.count == 3)
        await #expect(throws: GoogleAPIError.self) {
            _ = try await failing.client.listSubscriptions(packageName: package)
        }
        #expect(failing.requests.count == 3 + GooglePlayRetryPolicy.immediate.maxAttempts)
        await #expect(throws: GoogleAPIError.self) {
            _ = try await failing.client.updateInAppProduct(
                packageName: package, sku: "s", product: GooglePlayInAppProduct(json: [:]))
        }
        #expect(failing.requests.count == 3 + 2 * GooglePlayRetryPolicy.immediate.maxAttempts)
    }
}
