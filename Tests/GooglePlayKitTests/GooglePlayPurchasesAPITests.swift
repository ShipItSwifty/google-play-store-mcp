import Foundation
import GoogleAuthKit
import Testing

@testable import GooglePlayKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let app = "/androidpublisher/v3/applications/com.example.app"
private let package = "com.example.app"
private let token = "exampletoken.AO-J1Oexample-purchase-token"
private let orderId = "GPA.1234-5678-9012-34567"

/// A client whose every request is answered by `respond`, and the requests it recorded.
private struct Recorder {
    let client: GooglePlayClient
    let sessionID: String

    init(_ json: String = "{}", status: Int = 200) {
        self.init { _ in .json(json, statusCode: status) }
    }

    init(respond: @escaping MockURLProtocol.Handler) {
        let (session, sessionID) = makeMockSession(handler: respond)
        client = GooglePlayClient(tokenProvider: { "test-token" }, session: session, retryPolicy: .immediate)
        self.sessionID = sessionID
    }

    var requests: [RecordedRequest] { MockURLProtocol.requests(for: sessionID) }

    var last: RecordedRequest? { requests.last }

    func lastBody() throws -> [String: Any] {
        let data = try #require(last?.body)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private let orderJSON = """
    {"orderId":"GPA.1234-5678-9012-34567","purchaseToken":"exampletoken.AO-J1Oexample-purchase-token","state":"PARTIALLY_REFUNDED",
     "createTime":"2026-11-01T10:00:00Z","lastEventTime":"2026-11-03T10:00:00Z","salesChannel":"IN_APP",
     "buyerAddress":{"buyerCountry":"US","buyerState":"CA","buyerPostcode":"94000"},
     "total":{"currencyCode":"USD","units":"4","nanos":990000000},"tax":{"currencyCode":"USD","nanos":400000000},
     "developerRevenueInBuyerCurrency":{"currencyCode":"USD","units":"3","nanos":800000000},"orderDetails":{"taxInclusive":false},
     "lineItems":[{"productId":"premium_monthly","productTitle":"Premium","total":{"currencyCode":"USD","units":"4","nanos":990000000},
       "subscriptionDetails":{"basePlanId":"monthly","offerId":"intro","offerPhaseDetails":{"introductoryPriceDetails":{}},
         "servicePeriodStartTime":"2026-11-01T10:00:00Z","servicePeriodEndTime":"2026-12-01T10:00:00Z"}},
      {"productId":"coins_100","oneTimePurchaseDetails":{"purchaseOptionId":"buy","quantity":3}},
      {"productId":"com.example.app","paidAppDetails":{}}],
     "orderHistory":{"processedEvent":{"eventTime":"2026-11-01T10:00:05Z"},
       "partialRefundEvents":[{"state":"PROCESSED_SUCCESSFULLY","createTime":"2026-11-03T10:00:00Z",
         "refundDetails":{"total":{"currencyCode":"USD","units":"1"}}}]},
     "futureField":{"kept":true}}
    """

@Suite("Purchase models")
struct GooglePlayPurchaseModelTests {

    @Test("an order exposes its state, money, buyer country, line items, and history, and keeps every field")
    func order() throws {
        let order = try JSONDecoder().decode(GooglePlayOrder.self, from: Data(orderJSON.utf8))
        #expect(order.orderId == orderId)
        #expect(order.purchaseToken == token)
        #expect(order.state == "PARTIALLY_REFUNDED")
        #expect(order.salesChannel == "IN_APP")
        #expect(order.buyerCountry == "US")
        #expect(order.total?.display == "USD 4.99")
        #expect(order.tax?.display == "USD 0.40")
        #expect(order.developerRevenueInBuyerCurrency?.display == "USD 3.80")
        #expect(order.taxInclusive == false)
        #expect(order.lineItems.map(\.kind) == ["subscription", "oneTime", "paidApp"])
        #expect(order.lineItems[0].offerPhase == "introductory")
        #expect(order.lineItems[0].basePlanId == "monthly")
        #expect(order.lineItems[0].servicePeriodEndTime == "2026-12-01T10:00:00Z")
        #expect(order.lineItems[1].quantity == 3)
        #expect(order.lineItems[1].purchaseOptionId == "buy")
        #expect(order.history.processedTime == "2026-11-01T10:00:05Z")
        #expect(order.history.partialRefunds.first?.total?.display == "USD 1.00")
        #expect(order.history.refundTime == nil)
        #expect(order.json["futureField"]?["kept"] == .bool(true))
        let deprecatedPhase = GooglePlayOrderLineItem(json: ["subscriptionDetails": .object(["offerPhase": .string("BASE")])])
        #expect(deprecatedPhase.offerPhase == "BASE")
    }

    @Test("a v2 product purchase reads its state context, test flag, and line items")
    func productPurchaseV2() throws {
        let purchase = try JSONDecoder().decode(
            GooglePlayProductPurchaseV2.self,
            from: Data(
                #"""
                {"orderId":"GPA.1","purchaseStateContext":{"purchaseState":"PURCHASED"},"acknowledgementState":"ACKNOWLEDGEMENT_STATE_PENDING",
                 "purchaseCompletionTime":"2026-11-01T10:00:00Z","regionCode":"US","testPurchaseContext":{"fopType":"TEST"},
                 "obfuscatedExternalAccountId":"account-1",
                 "productLineItem":[{"productId":"coins_100","productOfferDetails":{"purchaseOptionId":"buy","offerId":"sale","quantity":2,
                   "refundableQuantity":1,"consumptionState":"CONSUMPTION_STATE_YET_TO_BE_CONSUMED","offerTags":["spring"],
                   "rentOfferDetails":{},"preorderOfferDetails":{"preorderReleaseTime":"2026-12-01T00:00:00Z"}}}]}
                """#.utf8))
        #expect(purchase.purchaseState == "PURCHASED")
        #expect(purchase.acknowledgementState == "ACKNOWLEDGEMENT_STATE_PENDING")
        #expect(purchase.isTestPurchase)
        #expect(purchase.regionCode == "US")
        let item = try #require(purchase.lineItems.first)
        #expect(item.productId == "coins_100")
        #expect(item.quantity == 2)
        #expect(item.refundableQuantity == 1)
        #expect(item.offerTags == ["spring"])
        #expect(item.isRental)
        #expect(item.preorderReleaseTime == "2026-12-01T00:00:00Z")
        #expect(!GooglePlayProductPurchaseV2(json: [:]).isTestPurchase)
    }

    @Test("a v1 product purchase names its integer states")
    func productPurchaseV1() {
        let purchase = GooglePlayProductPurchase(json: [
            "purchaseState": .number(2), "consumptionState": .number(1), "acknowledgementState": .number(0),
            "purchaseType": .number(1), "quantity": .number(3), "refundableQuantity": .number(2),
        ])
        #expect(purchase.purchaseStateName == "pending")
        #expect(purchase.consumptionStateName == "consumed")
        #expect(purchase.acknowledgementStateName == "not acknowledged")
        #expect(purchase.purchaseTypeName == "promo")
        #expect(purchase.quantity == 3)
        #expect(GooglePlayProductPurchase(json: ["purchaseState": .number(9)]).purchaseStateName == "unknown (9)")
        #expect(GooglePlayProductPurchase(json: [:]).purchaseTypeName == nil)
    }

    @Test("a subscription purchase reads its state, contexts, and items, and only flags personal fields")
    func subscriptionPurchase() throws {
        let purchase = try JSONDecoder().decode(
            GooglePlaySubscriptionPurchase.self,
            from: Data(
                #"""
                {"subscriptionState":"SUBSCRIPTION_STATE_CANCELED","acknowledgementState":"ACKNOWLEDGEMENT_STATE_ACKNOWLEDGED",
                 "startTime":"2026-01-01T00:00:00Z","regionCode":"DE","etag":"etag-1","testPurchase":{},"linkedPurchaseToken":"older-token-value",
                 "externalAccountIdentifiers":{"obfuscatedExternalAccountId":"account-1"},
                 "subscribeWithGoogleInfo":{"emailAddress":"user@example.com","givenName":"Example"},
                 "canceledStateContext":{"userInitiatedCancellation":{"cancelTime":"2026-11-02T00:00:00Z",
                   "cancelSurveyResult":{"reason":"CANCEL_SURVEY_REASON_COST_RELATED","reasonUserInput":"free text"}}},
                 "inGracePeriodStateContext":{"renewalDeclined":{"pendingOrderId":"GPA.9"}},
                 "lineItems":[{"productId":"premium_monthly","expiryTime":"2026-12-01T00:00:00Z","latestSuccessfulOrderId":"GPA.8",
                   "offerDetails":{"basePlanId":"monthly","offerId":"intro","offerTags":["trial"]},"offerPhase":{"freeTrial":{}},
                   "autoRenewingPlan":{"autoRenewEnabled":false,"recurringPrice":{"currencyCode":"EUR","units":"5"},
                     "priceChangeDetails":{"priceChangeState":"OUTSTANDING","priceChangeMode":"PRICE_INCREASE",
                       "newPrice":{"currencyCode":"EUR","units":"6"},"expectedNewPriceChargeTime":"2027-01-01T00:00:00Z"},
                     "planTransitionDetails":{"productId":"premium_yearly","basePlanId":"yearly",
                       "transitionInfo":{"transitionState":"SCHEDULED","expectedTransitionTime":"2026-12-01T00:00:00Z"}}},
                   "developerTargetedOffers":[{"offerId":"winback"}],"deferredItemReplacement":{"productId":"premium_plus"},
                   "deferredItemRemoval":{}},
                  {"productId":"addon","prepaidPlan":{"allowExtendAfterTime":"2026-11-20T00:00:00Z"}}]}
                """#.utf8))
        #expect(purchase.subscriptionState == "SUBSCRIPTION_STATE_CANCELED")
        #expect(purchase.etag == "etag-1")
        #expect(purchase.isTestPurchase)
        #expect(purchase.linkedPurchaseToken == "older-token-value")
        #expect(purchase.pendingOrderId == "GPA.9")
        #expect(purchase.hasExternalAccountIdentifiers)
        #expect(purchase.hasSubscribeWithGoogleInfo)
        let cancellation = try #require(purchase.cancellation)
        #expect(cancellation.initiator == "user")
        #expect(cancellation.surveyReason == "CANCEL_SURVEY_REASON_COST_RELATED")
        let encoded = String(decoding: try JSONEncoder().encode(cancellation), as: UTF8.self)
        #expect(!encoded.contains("free text"))
        let item = purchase.lineItems[0]
        #expect(item.plan == "autoRenewing")
        #expect(item.autoRenewEnabled == false)
        #expect(item.recurringPrice?.display == "EUR 5.00")
        #expect(item.offerPhase == "freeTrial")
        #expect(item.priceChangeNewPrice?.display == "EUR 6.00")
        #expect(item.planTransition?.basePlanId == "yearly")
        #expect(item.planTransition?.transitionState == "SCHEDULED")
        #expect(item.targetedOfferIds == ["winback"])
        #expect(item.deferredReplacementProductId == "premium_plus")
        #expect(item.deferredRemoval)
        #expect(purchase.lineItems[1].plan == "prepaid")
        #expect(purchase.lineItems[1].allowExtendAfterTime == "2026-11-20T00:00:00Z")
        let paused = GooglePlaySubscriptionPurchase(json: [
            "pausedStateContext": .object(["autoResumeTime": .string("2026-12-01T00:00:00Z")]),
            "onHoldStateContext": .object(["renewalDeclined": .object(["pendingOrderId": .string("GPA.7")])]),
        ])
        #expect(paused.autoResumeTime == "2026-12-01T00:00:00Z")
        #expect(paused.pendingOrderId == "GPA.7")
        #expect(paused.cancellation == nil)
        #expect(GooglePlaySubscriptionCancellation(json: ["systemInitiatedCancellation": .object([:])]).initiator == "system")
    }

    @Test("a voided purchase names its source and reason")
    func voidedPurchase() {
        let voided = GooglePlayVoidedPurchase(json: [
            "voidedSource": .number(2), "voidedReason": .number(7), "voidedQuantity": .number(1),
        ])
        #expect(voided.voidedSourceName == "google")
        #expect(voided.voidedReasonName == "chargeback")
        #expect(voided.voidedQuantity == 1)
        #expect(GooglePlayVoidedPurchase(json: ["voidedReason": .number(42)]).voidedReasonName == "unknown (42)")
    }

    @Test("an external transaction reads its amounts, kind, and region")
    func externalTransaction() {
        let price: GooglePlayJSON = .object(["priceMicros": .string("9990000"), "currency": .string("USD")])
        let transaction = GooglePlayExternalTransaction(json: [
            "externalTransactionId": .string("txn-0001"), "transactionState": .string("TRANSACTION_REPORTED"),
            "originalPreTaxAmount": price, "currentPreTaxAmount": price, "testPurchase": .object([:]),
            "recurringTransaction": .object(["initialExternalTransactionId": .string("txn-0000")]),
            "userTaxAddress": .object(["regionCode": .string("IN"), "administrativeArea": .string("KERALA")]),
        ])
        #expect(transaction.originalPreTaxAmount?.display == "USD 9.99")
        #expect(transaction.originalTaxAmount == nil)
        #expect(transaction.kind == "recurring")
        #expect(transaction.initialExternalTransactionId == "txn-0000")
        #expect(transaction.userRegionCode == "IN")
        #expect(transaction.isTestPurchase)
        #expect(GooglePlayExternalTransaction(json: ["oneTimeTransaction": .object([:])]).kind == "oneTime")
        #expect(GooglePlayExternalTransaction(json: [:]).kind == nil)
    }
}

@Suite("Purchase identifiers and redaction")
struct GooglePlayPurchaseRedactionTests {

    @Test(
        "loggablePath hides the id after tokens/, orders/, and externalTransactions/, keeping only known methods",
        arguments: [
            ("/androidpublisher/v3/applications/a/orders/GPA.1234-5678", "/androidpublisher/v3/applications/a/orders/…"),
            ("/androidpublisher/v3/applications/a/orders/GPA.1234:refund", "/androidpublisher/v3/applications/a/orders/…:refund"),
            (
                "/androidpublisher/v3/applications/a/orders/GPA.1:reviewrefund",
                "/androidpublisher/v3/applications/a/orders/…:reviewrefund"
            ),
            (
                "/androidpublisher/v3/applications/a/purchases/subscriptionsv2/tokens/secret:revoke",
                "/androidpublisher/v3/applications/a/purchases/subscriptionsv2/tokens/…:revoke"
            ),
            (
                "/androidpublisher/v3/applications/a/purchases/products/coins/tokens/sec%2Fret%3Fx:consume",
                "/androidpublisher/v3/applications/a/purchases/products/coins/tokens/…:consume"
            ),
            (
                "/androidpublisher/v3/applications/a/purchases/subscriptionsv2/tokens/secret:leak",
                "/androidpublisher/v3/applications/a/purchases/subscriptionsv2/tokens/…"
            ),
            (
                "/androidpublisher/v3/applications/a/externalTransactions/txn-1",
                "/androidpublisher/v3/applications/a/externalTransactions/…"
            ),
            (
                "/androidpublisher/v3/applications/a/externalTransactions/txn-1:refund",
                "/androidpublisher/v3/applications/a/externalTransactions/…:refund"
            ),
            ("/androidpublisher/v3/applications/a/orders:batchGet?orderIds=GPA.1", "/androidpublisher/v3/applications/a/orders:batchGet"),
            (
                "/androidpublisher/v3/applications/a/purchases/voidedpurchases",
                "/androidpublisher/v3/applications/a/purchases/voidedpurchases"
            ),
            ("/v1beta1/apps/a/anomalies", "/v1beta1/apps/a/anomalies"),
            (
                "/androidpublisher/v3/applications/a/purchases/subscriptionsv2/%74okens/secret",
                "/androidpublisher/v3/applications/a/purchases/subscriptionsv2/%74okens/…"
            ),
            ("/androidpublisher/v3/applications/a/%6Frders/GPA.1234", "/androidpublisher/v3/applications/a/%6Frders/…"),
            ("/androidpublisher/v3/developers/1/%75sers/user@example.com", "/androidpublisher/v3/developers/1/%75sers/…"),
            (
                "/androidpublisher/v3/applications/a/external%54ransactions/txn-1",
                "/androidpublisher/v3/applications/a/external%54ransactions/…"
            ),
            ("/androidpublisher/v3/applications/a/Orders/GPA.1234", "/androidpublisher/v3/applications/a/Orders/GPA.1234"),
        ])
    func loggablePath(path: String, expected: String) {
        #expect(GooglePlayClient.loggablePath(path) == expected)
    }

    @Test("abbreviatedIdentifier keeps at most six characters and never more than half")
    func abbreviation() {
        #expect(GooglePlayClient.abbreviatedIdentifier(token) == "exampl…")
        #expect(GooglePlayClient.abbreviatedIdentifier(orderId) == "GPA.12…")
        #expect(GooglePlayClient.abbreviatedIdentifier("txn-1") == "tx…")
        #expect(GooglePlayClient.abbreviatedIdentifier("a") == "…")
    }

    @Test("purchaseSegment encodes /, ?, and #, refuses '..' and ':', and names the value only by a prefix")
    func purchaseSegment() throws {
        #expect(try GooglePlayClient.purchaseSegment("abc/def?g#h", name: "token") == "abc%2Fdef%3Fg%23h")
        #expect(try GooglePlayClient.purchaseSegment(orderId, name: "orderId") == orderId)
        #expect(try GooglePlayClient.purchaseSegment("GPA.1234..5", name: "orderId") == "GPA.1234..5")
        for bad in ["", ".", "..", "secret-token:refund"] {
            do {
                _ = try GooglePlayClient.purchaseSegment(bad, name: "token")
                Issue.record("Expected '\(bad)' to be refused")
            } catch let error as GoogleAPIError {
                #expect(error.localizedDescription.contains("token"))
                if !bad.isEmpty, bad.count > 2 { #expect(!error.localizedDescription.contains(bad)) }
            }
        }
    }

    @Test("an encoded token keeps the request on its resource, and the error after a failure shows only its prefix")
    func encodedTokenAndRedactedError() async throws {
        let secret = "secret-token/../../edits?x#y"
        let recorder = Recorder { _ in
            .error(
                statusCode: 404, body: #"{"error":{"message":"No purchase for token secret-token/../../edits?x#y","status":"NOT_FOUND"}}"#)
        }
        do {
            _ = try await recorder.client.getSubscriptionPurchase(packageName: package, token: secret)
            Issue.record("Expected a 404")
        } catch let error as GoogleAPIError {
            let message = error.localizedDescription
            #expect(!message.contains(secret))
            #expect(message.contains("secret…"))
        }
        #expect(
            recorder.last?.encodedPath == "\(app)/purchases/subscriptionsv2/tokens/secret-token%2F..%2F..%2Fedits%3Fx%23y")
    }

    @Test("a malformed response names the path without the token")
    func decodingFailureIsRedacted() async throws {
        let recorder = Recorder("not json")
        do {
            _ = try await recorder.client.getProductPurchaseV2(packageName: package, token: token)
            Issue.record("Expected a decoding failure")
        } catch let error as GoogleAPIError {
            guard case .decodingFailed(let path, _, _) = error else {
                Issue.record("Expected .decodingFailed, got \(error)")
                return
            }
            #expect(path == "\(app)/purchases/productsv2/tokens/…")
            #expect(!error.localizedDescription.contains(token))
        }
    }

    @Test("redacting shortens percent-encoded secrets and leaves other errors alone")
    func redactingForms() {
        let redacted = GooglePlayClient.redacting(.invalidConfiguration(reason: "bad a%2Fb and a/b"), ["a/b"])
        guard case .invalidConfiguration(let reason) = redacted else {
            Issue.record("Expected .invalidConfiguration")
            return
        }
        #expect(!reason.contains("a/b") && !reason.contains("a%2Fb"))
        let upload = GooglePlayClient.redacting(.uploadFailed(asset: "a/b", reason: "a/b"), ["a/b"])
        #expect(!upload.localizedDescription.contains("a/b"))
        let decoding = GooglePlayClient.redacting(
            .decodingFailed(path: "/x/a/b", type: "T", underlying: GoogleAPIError.invalidConfiguration(reason: "")), ["a/b"])
        #expect(!decoding.localizedDescription.contains("a/b"))
    }
}

@Suite("Purchases API", .serialized)
struct GooglePlayPurchasesAPITests {

    @Test("getOrder GETs one order by encoded id")
    func getOrder() async throws {
        let recorder = Recorder(orderJSON)
        let order = try await recorder.client.getOrder(packageName: package, orderId: orderId)
        #expect(order.orderId == orderId)
        #expect(recorder.last?.method == "GET")
        #expect(recorder.last?.encodedPath == "\(app)/orders/GPA.1234-5678-9012-34567")
        #expect(recorder.last?.query == nil)
    }

    @Test("getOrders sends every id as a repeated orderIds query parameter to orders:batchGet")
    func getOrders() async throws {
        let recorder = Recorder("{\"orders\":[\(orderJSON),{\"orderId\":\"GPA.2\"}]}")
        let orders = try await recorder.client.getOrders(packageName: package, orderIds: [orderId, "GPA.2"])
        #expect(orders.map(\.orderId) == [orderId, "GPA.2"])
        #expect(recorder.last?.method == "GET")
        #expect(recorder.last?.encodedPath == "\(app)/orders:batchGet")
        #expect(recorder.last?.query == "orderIds=GPA.1234-5678-9012-34567&orderIds=GPA.2")
        let empty = try await Recorder("{}").client.getOrders(packageName: package, orderIds: ["GPA.3"])
        #expect(empty.isEmpty)
    }

    @Test("getOrders refuses an empty, oversized, repeated, or unusable id list before any request")
    func getOrdersValidation() async {
        let recorder = Recorder()
        let lists: [[String]] = [[], (0...GooglePlayClient.orderBatchLimit).map { "GPA.\($0)" }, ["GPA.1", "GPA.1"], ["GPA.1", ".."]]
        for ids in lists {
            await #expect(throws: GoogleAPIError.self) { _ = try await recorder.client.getOrders(packageName: package, orderIds: ids) }
        }
        #expect(recorder.requests.isEmpty)
    }

    @Test("refundOrder POSTs :refund once, with revoke only when given, and is never retried")
    func refundOrder() async throws {
        let recorder = Recorder("")
        try await recorder.client.refundOrder(packageName: package, orderId: orderId, revoke: true)
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.encodedPath == "\(app)/orders/GPA.1234-5678-9012-34567:refund")
        #expect(recorder.last?.query == "revoke=true")
        try await recorder.client.refundOrder(packageName: package, orderId: orderId)
        #expect(recorder.last?.query == nil)

        let failing = Recorder("{}", status: 503)
        await #expect(throws: GoogleAPIError.self) { try await failing.client.refundOrder(packageName: package, orderId: orderId) }
        #expect(failing.requests.count == 1)
    }

    @Test("reviewOrderRefund POSTs the review body to :reviewrefund and shortens the refund token in errors")
    func reviewOrderRefund() async throws {
        let review = GooglePlayOrderRefundReview(json: [
            "refundPreference": .string("DECLINE"), "pendingRefundToken": .string("pending-refund-token"),
            "sampleContentProvided": .bool(false),
        ])
        let recorder = Recorder("")
        try await recorder.client.reviewOrderRefund(packageName: package, orderId: orderId, review: review)
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.encodedPath == "\(app)/orders/GPA.1234-5678-9012-34567:reviewrefund")
        let body = try recorder.lastBody()
        #expect(body["refundPreference"] as? String == "DECLINE")
        #expect(body["sampleContentProvided"] as? Bool == false)

        let failing = Recorder(#"{"error":{"message":"bad pending-refund-token for GPA.1234-5678-9012-34567"}}"#, status: 400)
        do {
            try await failing.client.reviewOrderRefund(packageName: package, orderId: orderId, review: review)
            Issue.record("Expected a 400")
        } catch let error as GoogleAPIError {
            #expect(!error.localizedDescription.contains("pending-refund-token"))
            #expect(!error.localizedDescription.contains(orderId))
        }
    }

    @Test("product purchase reads go to productsv2 by token, or to products/{productId}/tokens for v1")
    func productPurchaseReads() async throws {
        let recorder = Recorder(#"{"purchaseStateContext":{"purchaseState":"PURCHASED"},"purchaseState":0}"#)
        let v2 = try await recorder.client.getProductPurchaseV2(packageName: package, token: token)
        #expect(v2.purchaseState == "PURCHASED")
        #expect(recorder.last?.method == "GET")
        #expect(recorder.last?.encodedPath == "\(app)/purchases/productsv2/tokens/\(token)")
        let v1 = try await recorder.client.getProductPurchase(packageName: package, productId: "coins_100", token: token)
        #expect(v1.purchaseStateName == "purchased")
        #expect(recorder.last?.encodedPath == "\(app)/purchases/products/coins_100/tokens/\(token)")
    }

    @Test("acknowledge and consume POST once to the product purchase's custom methods")
    func acknowledgeAndConsumeProductPurchase() async throws {
        let recorder = Recorder("")
        try await recorder.client.acknowledgeProductPurchase(
            packageName: package, productId: "coins_100", token: token, developerPayload: "order-ref")
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.encodedPath == "\(app)/purchases/products/coins_100/tokens/\(token):acknowledge")
        #expect(try recorder.lastBody()["developerPayload"] as? String == "order-ref")
        try await recorder.client.acknowledgeProductPurchase(packageName: package, productId: "coins_100", token: token)
        #expect(try recorder.lastBody().isEmpty)
        try await recorder.client.consumeProductPurchase(packageName: package, productId: "coins_100", token: token)
        #expect(recorder.last?.encodedPath == "\(app)/purchases/products/coins_100/tokens/\(token):consume")
        #expect(recorder.last?.body?.isEmpty ?? true)
        await #expect(throws: GoogleAPIError.self) {
            try await recorder.client.consumeProductPurchase(packageName: package, productId: "coins:1", token: token)
        }
        #expect(recorder.requests.count == 3)
    }

    @Test("getSubscriptionPurchase GETs subscriptionsv2 by token")
    func getSubscriptionPurchase() async throws {
        let recorder = Recorder(#"{"subscriptionState":"SUBSCRIPTION_STATE_ACTIVE"}"#)
        let purchase = try await recorder.client.getSubscriptionPurchase(packageName: package, token: token)
        #expect(purchase.subscriptionState == "SUBSCRIPTION_STATE_ACTIVE")
        #expect(recorder.last?.method == "GET")
        #expect(recorder.last?.encodedPath == "\(app)/purchases/subscriptionsv2/tokens/\(token)")
    }

    @Test("cancel sends the cancellation context, with etag only when given")
    func cancelSubscription() async throws {
        let recorder = Recorder("{}")
        try await recorder.client.cancelSubscriptionPurchase(
            packageName: package, token: token, cancellationType: .developerRequestedStopPayments, etag: "etag-1")
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.encodedPath == "\(app)/purchases/subscriptionsv2/tokens/\(token):cancel")
        let context = try #require(try recorder.lastBody()["cancellationContext"] as? [String: Any])
        #expect(context["cancellationType"] as? String == "DEVELOPER_REQUESTED_STOP_PAYMENTS")
        #expect(context["etag"] as? String == "etag-1")
        try await recorder.client.cancelSubscriptionPurchase(
            packageName: package, token: token, cancellationType: .userRequestedStopRenewals)
        let second = try #require(try recorder.lastBody()["cancellationContext"] as? [String: Any])
        #expect(second["etag"] == nil)
        #expect(second["cancellationType"] as? String == "USER_REQUESTED_STOP_RENEWALS")
    }

    @Test(
        "revoke sends exactly one refund kind in the revocation context",
        arguments: [
            (GooglePlayRevocationRefund.full, "fullRefund"), (.prorated, "proratedRefund"), (.item(productId: "addon"), "itemBasedRefund"),
        ])
    func revokeSubscription(refund: GooglePlayRevocationRefund, key: String) async throws {
        let recorder = Recorder("{}")
        try await recorder.client.revokeSubscriptionPurchase(packageName: package, token: token, refund: refund, etag: "etag-1")
        #expect(recorder.last?.encodedPath == "\(app)/purchases/subscriptionsv2/tokens/\(token):revoke")
        let context = try #require(try recorder.lastBody()["revocationContext"] as? [String: Any])
        #expect(Set(context.keys) == [key, "etag"])
        if case .item = refund {
            #expect((context[key] as? [String: Any])?["productId"] as? String == "addon")
        }
    }

    @Test("defer sends the duration in seconds with the etag and returns the new expiry times")
    func deferSubscription() async throws {
        let recorder = Recorder(#"{"itemExpiryTimeDetails":[{"productId":"premium_monthly","expiryTime":"2026-12-08T00:00:00Z"}]}"#)
        let deferral = try await recorder.client.deferSubscriptionPurchase(
            packageName: package, token: token, duration: .seconds(7 * 86_400), etag: "etag-1", validateOnly: true)
        #expect(deferral.itemExpiryTimeDetails?.first?.expiryTime == "2026-12-08T00:00:00Z")
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.encodedPath == "\(app)/purchases/subscriptionsv2/tokens/\(token):defer")
        let context = try #require(try recorder.lastBody()["deferralContext"] as? [String: Any])
        #expect(context["deferDuration"] as? String == "604800s")
        #expect(context["etag"] as? String == "etag-1")
        #expect(context["validateOnly"] as? Bool == true)
        for (duration, etag) in [(Duration.seconds(0), "etag-1"), (.milliseconds(1_500), "etag-1"), (.seconds(60), "")] {
            await #expect(throws: GoogleAPIError.self) {
                _ = try await recorder.client.deferSubscriptionPurchase(packageName: package, token: token, duration: duration, etag: etag)
            }
        }
        #expect(recorder.requests.count == 1)
    }

    @Test("offer targeting POSTs the offer id to activateOfferTargeting and deactivateOfferTargeting")
    func offerTargeting() async throws {
        let recorder = Recorder("{}")
        try await recorder.client.activateOfferTargeting(packageName: package, token: token, offerId: "winback")
        #expect(recorder.last?.encodedPath == "\(app)/purchases/subscriptionsv2/tokens/\(token):activateOfferTargeting")
        #expect(try recorder.lastBody()["offerId"] as? String == "winback")
        try await recorder.client.deactivateOfferTargeting(packageName: package, token: token, offerId: "winback")
        #expect(recorder.last?.encodedPath == "\(app)/purchases/subscriptionsv2/tokens/\(token):deactivateOfferTargeting")
        #expect(recorder.last?.method == "POST")
    }

    @Test("schedulePlanTransition sends the product, time, mode, and etag, and reads the transition back")
    func schedulePlanTransition() async throws {
        let recorder = Recorder(
            #"{"planTransitionDetails":{"productId":"premium_monthly","basePlanId":"yearly","transitionInfo":{"transitionState":"SCHEDULED"}}}"#
        )
        let transition = try await recorder.client.schedulePlanTransition(
            packageName: package, token: token, productId: "premium_monthly", earliestTransitionEffectiveTime: "2026-12-01T00:00:00Z",
            mode: .tentative, etag: "etag-1")
        #expect(transition?.basePlanId == "yearly")
        #expect(transition?.transitionState == "SCHEDULED")
        #expect(recorder.last?.encodedPath == "\(app)/purchases/subscriptionsv2/tokens/\(token):schedulePlanTransition")
        let body = try recorder.lastBody()
        #expect(body["productId"] as? String == "premium_monthly")
        #expect(body["earliestTransitionEffectiveTime"] as? String == "2026-12-01T00:00:00Z")
        #expect(body["tentativeTransition"] != nil && body["definiteTransition"] == nil)
        #expect(body["etag"] as? String == "etag-1")
        let plain = Recorder("{}")
        let none = try await plain.client.schedulePlanTransition(
            packageName: package, token: token, productId: "premium_monthly", earliestTransitionEffectiveTime: "2026-12-01T00:00:00Z",
            mode: .definite)
        #expect(none == nil)
        #expect(try plain.lastBody()["definiteTransition"] != nil)
    }

    @Test("cancelPlanTransition POSTs the product id")
    func cancelPlanTransition() async throws {
        let recorder = Recorder("{}")
        try await recorder.client.cancelPlanTransition(packageName: package, token: token, productId: "premium_monthly", etag: "etag-1")
        #expect(recorder.last?.encodedPath == "\(app)/purchases/subscriptionsv2/tokens/\(token):cancelPlanTransition")
        let body = try recorder.lastBody()
        #expect(body["productId"] as? String == "premium_monthly")
        #expect(body["etag"] as? String == "etag-1")
    }

    @Test("the v1 subscription methods address subscriptions/{subscriptionId}/tokens/{token}")
    func legacySubscriptionMethods() async throws {
        let recorder = Recorder(#"{"newExpiryTimeMillis":"1767225600000"}"#)
        try await recorder.client.acknowledgeSubscriptionPurchase(
            packageName: package, subscriptionId: "premium_monthly", token: token, developerPayload: "ref",
            obfuscatedAccountId: "account-1", obfuscatedProfileId: "profile-1")
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.encodedPath == "\(app)/purchases/subscriptions/premium_monthly/tokens/\(token):acknowledge")
        let body = try recorder.lastBody()
        #expect(body["developerPayload"] as? String == "ref")
        #expect((body["externalAccountIds"] as? [String: Any])?["obfuscatedProfileId"] as? String == "profile-1")
        try await recorder.client.acknowledgeSubscriptionPurchase(packageName: package, subscriptionId: "premium_monthly", token: token)
        #expect(try recorder.lastBody().isEmpty)

        try await recorder.client.cancelLegacySubscriptionPurchase(packageName: package, subscriptionId: "premium_monthly", token: token)
        #expect(recorder.last?.encodedPath == "\(app)/purchases/subscriptions/premium_monthly/tokens/\(token):cancel")

        let deferral = try await recorder.client.deferLegacySubscriptionPurchase(
            packageName: package, subscriptionId: "premium_monthly", token: token, expectedExpiryTimeMillis: 1_764_547_200_000,
            desiredExpiryTimeMillis: 1_767_225_600_000)
        #expect(deferral.newExpiryTimeMillis == "1767225600000")
        #expect(recorder.last?.encodedPath == "\(app)/purchases/subscriptions/premium_monthly/tokens/\(token):defer")
        let info = try #require(try recorder.lastBody()["deferralInfo"] as? [String: Any])
        #expect(info["expectedExpiryTimeMillis"] as? String == "1764547200000")
        #expect(info["desiredExpiryTimeMillis"] as? String == "1767225600000")
    }

    @Test("listVoidedPurchases sends the window, type, flags, and paging as query parameters")
    func listVoidedPurchases() async throws {
        let recorder = Recorder(
            #"{"voidedPurchases":[{"orderId":"GPA.1","voidedReason":1}],"tokenPagination":{"nextPageToken":"next"},"pageInfo":{"totalResults":2}}"#
        )
        let page = try await recorder.client.listVoidedPurchases(
            packageName: package,
            query: GooglePlayVoidedPurchasesQuery(
                startTimeMillis: 1_761_955_200_000, endTimeMillis: 1_762_041_600_000, includeSubscriptions: true,
                includeQuantityBasedPartialRefund: true, maxResults: 50))
        #expect(page.voidedPurchases.first?.voidedReasonName == "remorse")
        #expect(page.nextPageToken == "next")
        #expect(recorder.last?.method == "GET")
        #expect(recorder.last?.encodedPath == "\(app)/purchases/voidedpurchases")
        #expect(
            recorder.last?.query
                == "startTime=1761955200000&endTime=1762041600000&type=1&includeQuantityBasedPartialRefund=true&maxResults=50")

        let next = Recorder(#"{"tokenPagination":{"nextPageToken":""}}"#)
        let last = try await next.client.listVoidedPurchases(
            packageName: package, query: GooglePlayVoidedPurchasesQuery(pageToken: "page 2"))
        #expect(last.voidedPurchases.isEmpty)
        #expect(last.nextPageToken == nil)
        #expect(next.last?.query == "token=page%202")
        _ = try await next.client.listVoidedPurchases(packageName: package, query: GooglePlayVoidedPurchasesQuery(startIndex: 10))
        #expect(next.last?.query == "startIndex=10")
        _ = try await next.client.listVoidedPurchases(packageName: package)
        #expect(next.last?.query == nil)
    }

    @Test(
        "listVoidedPurchases refuses a bad query before any request",
        arguments: [
            GooglePlayVoidedPurchasesQuery(maxResults: 0), GooglePlayVoidedPurchasesQuery(maxResults: 1_001),
            GooglePlayVoidedPurchasesQuery(startTimeMillis: 2, endTimeMillis: 1), GooglePlayVoidedPurchasesQuery(startIndex: -1),
            GooglePlayVoidedPurchasesQuery(pageToken: "next", startIndex: 1),
        ])
    func voidedPurchasesValidation(query: GooglePlayVoidedPurchasesQuery) async {
        let recorder = Recorder()
        await #expect(throws: GoogleAPIError.self) { _ = try await recorder.client.listVoidedPurchases(packageName: package, query: query) }
        #expect(recorder.requests.isEmpty)
    }

    @Test("external transactions: get by id, create with the id as a query parameter, refund full or partial")
    func externalTransactions() async throws {
        let recorder = Recorder(#"{"externalTransactionId":"txn-0001","transactionState":"TRANSACTION_REPORTED"}"#)
        let read = try await recorder.client.getExternalTransaction(packageName: package, externalTransactionId: "txn-0001")
        #expect(read.transactionState == "TRANSACTION_REPORTED")
        #expect(recorder.last?.method == "GET")
        #expect(recorder.last?.encodedPath == "\(app)/externalTransactions/txn-0001")

        let transaction = GooglePlayExternalTransaction(json: [
            "transactionTime": .string("2026-11-01T10:00:00Z"), "oneTimeTransaction": .object([:]),
        ])
        _ = try await recorder.client.createExternalTransaction(
            packageName: package, externalTransactionId: "txn-0001", transaction: transaction)
        #expect(recorder.last?.method == "POST")
        #expect(recorder.last?.encodedPath == "\(app)/externalTransactions")
        #expect(recorder.last?.query == "externalTransactionId=txn-0001")
        #expect(try recorder.lastBody()["transactionTime"] as? String == "2026-11-01T10:00:00Z")

        _ = try await recorder.client.refundExternalTransaction(
            packageName: package, externalTransactionId: "txn-0001", refundTime: "2026-11-05T00:00:00Z", refund: .full)
        #expect(recorder.last?.encodedPath == "\(app)/externalTransactions/txn-0001:refund")
        let full = try recorder.lastBody()
        #expect(full["refundTime"] as? String == "2026-11-05T00:00:00Z")
        #expect(full["fullRefund"] != nil && full["partialRefund"] == nil)

        _ = try await recorder.client.refundExternalTransaction(
            packageName: package, externalTransactionId: "txn-0001", refundTime: "2026-11-05T00:00:00Z",
            refund: .partial(refundId: "refund-1", preTaxAmount: GooglePlayLegacyPrice(priceMicros: "1990000", currency: "USD")))
        let partial = try #require(try recorder.lastBody()["partialRefund"] as? [String: Any])
        #expect(partial["refundId"] as? String == "refund-1")
        #expect((partial["refundPreTaxAmount"] as? [String: Any])?["priceMicros"] as? String == "1990000")
        #expect(recorder.requests.count == 4)
    }

    @Test("external transaction ids are checked against Google's character set before any request")
    func externalTransactionIdValidation() async {
        let recorder = Recorder()
        for bad in ["", String(repeating: "a", count: 64), "txn/1", "txn 1", "txn.1"] {
            await #expect(throws: GoogleAPIError.self) {
                _ = try await recorder.client.createExternalTransaction(
                    packageName: package, externalTransactionId: bad, transaction: GooglePlayExternalTransaction(json: [:]))
            }
        }
        await #expect(throws: GoogleAPIError.self) {
            _ = try await recorder.client.refundExternalTransaction(
                packageName: package, externalTransactionId: "txn-1", refundTime: "2026-11-05T00:00:00Z",
                refund: .partial(refundId: "", preTaxAmount: GooglePlayLegacyPrice(priceMicros: "1", currency: "USD")))
        }
        #expect(recorder.requests.isEmpty)
    }
}
