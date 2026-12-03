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
private let token = "exampletoken.AO-J1Oexample-purchase-token"
private let shortToken = "exampl…"
private let orderId = "GPA.1234-5678-9012-34567"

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

/// The structured payload as JSON text, to check what it leaves out.
private func structuredText(of result: CallTool.Result) throws -> String {
    String(decoding: try JSONEncoder().encode(try #require(result.structuredContent)), as: UTF8.self)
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

private struct PurchaseRequest: Sendable {
    let method: String
    let path: String
    let query: String?
    let body: String?

    func json() throws -> [String: Any] {
        let data = Data(try #require(body).utf8)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private final class PurchaseLog: Sendable {
    private let entries = Mutex<[PurchaseRequest]>([])

    func record(_ request: URLRequest) -> PurchaseRequest {
        let path = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath } ?? ""
        let entry = PurchaseRequest(
            method: request.httpMethod ?? "GET", path: path, query: request.url?.query, body: bodyText(request))
        entries.withLock { $0.append(entry) }
        return entry
    }

    var all: [PurchaseRequest] { entries.withLock { $0 } }
    var last: PurchaseRequest? { all.last }
}

private let orderJSON = """
    {"orderId":"GPA.1234-5678-9012-34567","purchaseToken":"\(token)","state":"REFUNDED",
     "createTime":"2026-11-01T10:00:00Z","lastEventTime":"2026-11-03T10:00:00Z","salesChannel":"IN_APP",
     "buyerAddress":{"buyerCountry":"US","buyerState":"CA","buyerPostcode":"94000"},
     "total":{"currencyCode":"USD","units":"4","nanos":990000000},"tax":{"currencyCode":"USD","nanos":400000000},
     "developerRevenueInBuyerCurrency":{"currencyCode":"USD","units":"3","nanos":800000000},"orderDetails":{"taxInclusive":true},
     "lineItems":[{"productId":"premium_monthly","productTitle":"Premium","total":{"currencyCode":"USD","units":"4","nanos":990000000},
       "subscriptionDetails":{"basePlanId":"monthly","offerPhaseDetails":{"baseDetails":{}},
         "servicePeriodStartTime":"2026-11-01T10:00:00Z","servicePeriodEndTime":"2026-12-01T10:00:00Z"}},
      {"productId":"coins_100","oneTimePurchaseDetails":{"purchaseOptionId":"buy","quantity":3}}],
     "orderHistory":{"processedEvent":{"eventTime":"2026-11-01T10:00:05Z"},"cancellationEvent":{"eventTime":"2026-11-02T00:00:00Z"},
       "refundEvent":{"eventTime":"2026-11-03T10:00:00Z","refundReason":"CHARGEBACK","refundDetails":{"total":{"currencyCode":"USD","units":"4","nanos":990000000}}},
       "partialRefundEvents":[{"state":"PENDING","createTime":"2026-11-02T10:00:00Z","refundDetails":{"total":{"currencyCode":"USD","units":"1"}}}]}}
    """

private let subscriptionJSON = """
    {"subscriptionState":"SUBSCRIPTION_STATE_CANCELED","acknowledgementState":"ACKNOWLEDGEMENT_STATE_ACKNOWLEDGED",
     "startTime":"2026-01-01T00:00:00Z","regionCode":"DE","etag":"etag-1","testPurchase":{},
     "linkedPurchaseToken":"oldertoken-should-not-appear-in-full",
     "externalAccountIdentifiers":{"obfuscatedExternalAccountId":"account-1","externalAccountId":"external-1"},
     "subscribeWithGoogleInfo":{"emailAddress":"user@example.com","givenName":"Example","familyName":"User","profileId":"profile-9"},
     "outOfAppPurchaseContext":{"expiredPurchaseToken":"expired-token-value"},
     "pausedStateContext":{"autoResumeTime":"2026-12-15T00:00:00Z"},
     "inGracePeriodStateContext":{"renewalDeclined":{"pendingOrderId":"GPA.9"}},
     "canceledStateContext":{"userInitiatedCancellation":{"cancelTime":"2026-11-02T00:00:00Z",
       "cancelSurveyResult":{"reason":"CANCEL_SURVEY_REASON_OTHERS","reasonUserInput":"private free text"}}},
     "lineItems":[{"productId":"premium_monthly","expiryTime":"2026-12-01T00:00:00Z","latestSuccessfulOrderId":"GPA.8",
       "offerDetails":{"basePlanId":"monthly","offerId":"intro"},"offerPhase":{"basePrice":{}},
       "autoRenewingPlan":{"autoRenewEnabled":false,"recurringPrice":{"currencyCode":"EUR","units":"5"},
         "priceChangeDetails":{"priceChangeState":"OUTSTANDING","priceChangeMode":"PRICE_INCREASE","newPrice":{"currencyCode":"EUR","units":"6"},
           "expectedNewPriceChargeTime":"2027-01-01T00:00:00Z"},
         "planTransitionDetails":{"productId":"premium_yearly","basePlanId":"yearly",
           "transitionInfo":{"transitionState":"SCHEDULED","expectedTransitionTime":"2026-12-01T00:00:00Z"}}},
       "developerTargetedOffers":[{"offerId":"winback"}],"deferredItemReplacement":{"productId":"premium_plus"},"deferredItemRemoval":{}}]}
    """

/// Answers the purchase endpoints with fictional resources, logging every request. `override`
/// answers first when it returns a response.
private func purchaseProvider(
    _ log: PurchaseLog,
    override: @escaping @Sendable (PurchaseRequest) -> (Int, String)? = { _ in nil }
) -> PlayTools.ClientProvider {
    stubClientProvider { request in
        let entry = log.record(request)
        if let answer = override(entry) { return answer }
        let path = entry.path
        switch entry.method {
        case "GET" where path.hasSuffix("/orders:batchGet"):
            return (200, #"{"orders":[\#(orderJSON),{"orderId":"GPA.2","state":"PROCESSED"}]}"#)
        case "GET" where path.contains("/orders/"):
            return (200, orderJSON)
        case "GET" where path.contains("/productsv2/tokens/"):
            return (
                200,
                #"{"orderId":"GPA.5","purchaseStateContext":{"purchaseState":"PURCHASED"},"acknowledgementState":"ACKNOWLEDGEMENT_STATE_PENDING","#
                    + #""purchaseCompletionTime":"2026-11-01T10:00:00Z","regionCode":"US","testPurchaseContext":{"fopType":"TEST"},"#
                    + #""obfuscatedExternalAccountId":"account-1","productLineItem":[{"productId":"coins_100","productOfferDetails":"#
                    + #"{"purchaseOptionId":"buy","quantity":2,"refundableQuantity":2,"consumptionState":"CONSUMPTION_STATE_YET_TO_BE_CONSUMED"}}]}"#
            )
        case "GET" where path.contains("/purchases/products/"):
            return (
                200,
                #"{"productId":"coins_100","orderId":"GPA.6","purchaseState":0,"consumptionState":0,"acknowledgementState":1,"#
                    + #""purchaseType":2,"purchaseTimeMillis":"1761991200000","quantity":1,"developerPayload":"secret payload"}"#
            )
        case "GET" where path.contains("/subscriptionsv2/tokens/"):
            return (200, subscriptionJSON)
        case "GET" where path.hasSuffix("/voidedpurchases"):
            return (
                200,
                #"{"voidedPurchases":[{"orderId":"GPA.7","purchaseToken":"\#(token)","purchaseTimeMillis":"1761991200000","#
                    + #""voidedTimeMillis":"1762077600000","voidedSource":0,"voidedReason":1,"voidedQuantity":1}],"#
                    + #""tokenPagination":{"nextPageToken":"page-2"}}"#
            )
        case "GET" where path.contains("/externalTransactions/"):
            return (
                200,
                #"{"externalTransactionId":"txn-0001","transactionState":"TRANSACTION_REPORTED","oneTimeTransaction":{},"#
                    + #""transactionTime":"2026-11-01T10:00:00Z","createTime":"2026-11-01T10:05:00Z","#
                    + #""originalPreTaxAmount":{"priceMicros":"9990000","currency":"USD"},"originalTaxAmount":{"priceMicros":"800000","currency":"USD"},"#
                    + #""currentPreTaxAmount":{"priceMicros":"8000000","currency":"USD"},"currentTaxAmount":{"priceMicros":"640000","currency":"USD"},"#
                    + #""userTaxAddress":{"regionCode":"IN","administrativeArea":"KERALA"},"testPurchase":{}}"#
            )
        case "POST" where path.hasSuffix(":defer"):
            return (200, #"{"itemExpiryTimeDetails":[{"productId":"premium_monthly","expiryTime":"2026-12-08T00:00:00Z"}]}"#)
        case "POST" where path.hasSuffix(":schedulePlanTransition"):
            return (
                200,
                #"{"planTransitionDetails":{"productId":"premium_monthly","basePlanId":"yearly","transitionInfo":{"transitionState":"SCHEDULED"}}}"#
            )
        case "POST" where path.contains("/externalTransactions"):
            return (
                200,
                #"{"externalTransactionId":"txn-0001","transactionState":"TRANSACTION_REPORTED","currentPreTaxAmount":{"priceMicros":"8010000","currency":"USD"}}"#
            )
        case "POST":
            return (200, "{}")
        default:
            return (404, #"{"error":{"message":"unexpected \#(entry.method) \#(path)"}}"#)
        }
    }
}

private func call(
    _ name: String, _ arguments: [String: Value],
    capabilities: Set<PlayTools.Capability> = [.writes, .purchaseWrites],
    provider: @escaping PlayTools.ClientProvider
) async throws -> CallTool.Result {
    var all = arguments
    all["packageName"] = .string("com.example.app")
    return try await PlayTools.call(name: name, arguments: all, capabilities: capabilities, clientProvider: provider)
}

/// The message of the error a call throws, or `nil` if it succeeds.
private func failure(
    _ name: String, _ arguments: [String: Value], provider: @escaping PlayTools.ClientProvider
) async -> String? {
    do {
        _ = try await call(name, arguments, provider: provider)
        return nil
    } catch {
        return error.localizedDescription
    }
}

/// Arguments that pass every check of each write tool except `confirm`.
private let validWrites: [(String, [String: Value])] = [
    ("play_manage_order", ["action": "refund", "orderId": .string(orderId), "revoke": true]),
    (
        "play_manage_order",
        [
            "action": "reviewRefund", "orderId": .string(orderId),
            "body": .string(#"{"refundPreference":"DECLINE","pendingRefundToken":"pending-1","sampleContentProvided":false}"#),
        ]
    ),
    ("play_manage_product_purchase", ["action": "acknowledge", "productId": "coins_100", "token": .string(token)]),
    ("play_manage_product_purchase", ["action": "consume", "productId": "coins_100", "token": .string(token)]),
    (
        "play_manage_subscription_purchase",
        ["action": "cancel", "token": .string(token), "cancellationType": "USER_REQUESTED_STOP_RENEWALS"]
    ),
    ("play_manage_subscription_purchase", ["action": "revoke", "token": .string(token), "refundType": "prorated"]),
    ("play_manage_subscription_purchase", ["action": "defer", "token": .string(token), "deferDays": 7, "etag": "etag-1"]),
    ("play_manage_subscription_purchase", ["action": "acknowledge", "token": .string(token), "productId": "premium_monthly"]),
    (
        "play_manage_subscriber_plan",
        [
            "action": "schedulePlanTransition", "token": .string(token), "productId": "premium_monthly",
            "earliestTransitionEffectiveTime": "2026-12-01T00:00:00Z",
        ]
    ),
    ("play_manage_subscriber_plan", ["action": "cancelPlanTransition", "token": .string(token), "productId": "premium_monthly"]),
    ("play_manage_subscriber_plan", ["action": "activateOfferTargeting", "token": .string(token), "offerId": "winback"]),
    ("play_manage_subscriber_plan", ["action": "deactivateOfferTargeting", "token": .string(token), "offerId": "winback"]),
    (
        "play_manage_external_transaction",
        [
            "action": "create", "externalTransactionId": "txn-0001",
            "body": .string(
                #"{"originalPreTaxAmount":{"priceMicros":"9990000","currency":"USD"},"originalTaxAmount":{"priceMicros":"0","currency":"USD"},"#
                    + #""transactionTime":"2026-11-01T10:00:00Z","userTaxAddress":{"regionCode":"US"},"oneTimeTransaction":{}}"#),
        ]
    ),
    (
        "play_manage_external_transaction",
        ["action": "refund", "externalTransactionId": "txn-0001", "refundTime": "2026-11-05T00:00:00Z", "refundType": "full"]
    ),
]

private let combinations: [Set<PlayTools.Capability>] = [[], [.writes], [.purchaseWrites], [.writes, .purchaseWrites]]

@Suite("Purchase tool gate", .serialized)
struct PurchaseToolGateTests {

    static let writeTools = [
        "play_manage_order", "play_manage_product_purchase", "play_manage_subscription_purchase", "play_manage_subscriber_plan",
        "play_manage_external_transaction",
    ]

    static let readTools = [
        "play_get_orders", "play_get_product_purchase", "play_get_subscription_purchase", "play_list_voided_purchases",
        "play_get_external_transaction",
    ]

    @Test("purchase write tools need both switches, and every other tool behaves as before", arguments: combinations)
    func advertised(capabilities: Set<PlayTools.Capability>) {
        let names = Set(PlayTools.specs(enabled: capabilities).map(\.name))
        let open = capabilities.contains(.writes) && capabilities.contains(.purchaseWrites)
        for tool in Self.writeTools {
            #expect(names.contains(tool) == open, "\(tool) with \(capabilities)")
        }
        for tool in Self.readTools {
            #expect(names.contains(tool), "\(tool) with \(capabilities)")
        }
        let ordinaryWrites = PlayTools.writeSpecs.filter { !$0.requiredCapabilities.contains(.purchaseWrites) }
        for spec in ordinaryWrites {
            #expect(names.contains(spec.name) == capabilities.contains(.writes), "\(spec.name) with \(capabilities)")
        }
        let legacy = Set(PlayTools.specs(writesEnabled: capabilities.contains(.writes)).map(\.name))
        #expect(legacy == names.subtracting(Self.writeTools))
    }

    @Test(
        "a direct call to a purchase write tool is refused, naming each missing variable, unless both switches are on",
        arguments: combinations)
    func directCalls(capabilities: Set<PlayTools.Capability>) async throws {
        let open = capabilities.contains(.writes) && capabilities.contains(.purchaseWrites)
        for (tool, arguments) in validWrites {
            let log = PurchaseLog()
            do {
                _ = try await call(tool, arguments, capabilities: capabilities, provider: purchaseProvider(log))
                Issue.record("\(tool) should be refused (no confirm, or gated)")
            } catch let error as GoogleAPIError {
                let message = error.localizedDescription
                #expect(message.contains("GOOGLE_PLAY_ENABLE_WRITES") == !capabilities.contains(.writes), "\(tool): \(message)")
                #expect(
                    message.contains("GOOGLE_PLAY_ENABLE_PURCHASE_WRITES") == !capabilities.contains(.purchaseWrites),
                    "\(tool): \(message)")
                #expect(message.contains("Pass confirm: true") == open, "\(tool): \(message)")
                #expect(!message.contains(token))
                #expect(!message.contains(orderId))
            }
            #expect(log.all.isEmpty)
        }
    }

    @Test("with both switches and confirm, each write tool sends exactly one POST")
    func confirmedWritesSendOnePost() async throws {
        for (tool, arguments) in validWrites {
            let log = PurchaseLog()
            var confirmed = arguments
            confirmed["confirm"] = true
            _ = try await call(tool, confirmed, provider: purchaseProvider(log))
            #expect(log.all.count == 1, "\(tool)")
            #expect(log.last?.method == "POST", "\(tool)")
        }
    }

    @Test("a purchase write that fails is not retried and its error shows only a token prefix")
    func failedWriteIsNotRetried() async throws {
        let log = PurchaseLog()
        let provider = purchaseProvider(log) { _ in (503, #"{"error":{"message":"unavailable for \#(token)"}}"#) }
        let message = await failure(
            "play_manage_subscription_purchase",
            ["action": "revoke", "token": .string(token), "refundType": "full", "confirm": true], provider: provider)
        let text = try #require(message)
        #expect(text.contains("503"))
        #expect(!text.contains(token))
        #expect(text.contains(shortToken))
        #expect(log.all.count == 1)
    }

    @Test("purchase tools are not edit-scoped, take no commit arguments, and tell the agent to act only on request")
    func descriptions() throws {
        for tool in Self.writeTools {
            let spec = try #require(PlayTools.allSpecs.first { $0.name == tool })
            #expect(!spec.isReadOnly)
            #expect(spec.requiredCapabilities == [.writes, .purchaseWrites])
            #expect(Set(spec.arguments.map(\.name)).isDisjoint(with: PlayTools.commitArguments.map(\.name)))
            #expect(spec.description.contains("explicitly asks"))
            #expect(spec.arguments.contains { $0.name == "confirm" })
        }
        for tool in Self.readTools {
            let spec = try #require(PlayTools.allSpecs.first { $0.name == tool })
            #expect(spec.isReadOnly)
            #expect(spec.requiredCapabilities.isEmpty)
        }
    }
}

@Suite("Purchase read tools", .serialized)
struct PurchaseReadToolTests {

    @Test("play_get_orders reads one order with orders.get and renders state, money, history, and a shortened token")
    func oneOrder() async throws {
        let log = PurchaseLog()
        let result = try await call("play_get_orders", ["orderIds": .array([.string(orderId)])], provider: purchaseProvider(log))
        #expect(log.all.map(\.method) == ["GET"])
        #expect(log.last?.path == "\(app)/orders/\(orderId)")
        let rendered = try text(of: result)
        #expect(rendered.contains("Order \(orderId) (com.example.app): REFUNDED"))
        #expect(rendered.contains("buyer country US"))
        #expect(rendered.contains("total USD 4.99"))
        #expect(rendered.contains("tax USD 0.40 (included in the price)"))
        #expect(rendered.contains("developer revenue USD 3.80"))
        #expect(rendered.contains("purchase token \(shortToken)"))
        #expect(!rendered.contains(token))
        #expect(rendered.contains("premium_monthly \"Premium\" subscription monthly phase base"))
        #expect(rendered.contains("coins_100 oneTime buy x3"))
        #expect(rendered.contains("refunded 2026-11-03T10:00:00Z (CHARGEBACK) USD 4.99"))
        #expect(rendered.contains("canceled 2026-11-02T00:00:00Z"))
        #expect(rendered.contains("partial refund USD 1.00 PENDING"))
        let output = try structured(ToolOutput.Orders.self, of: result)
        #expect(output.orders.first?.purchaseToken == token)
        #expect(output.orders.first?.buyerCountry == "US")
        let json = try structuredText(of: result)
        #expect(!json.contains("94000"))
        #expect(!json.contains("buyerState"))
    }

    @Test("play_get_orders reads several orders in one orders.batchGet and refuses too many")
    func severalOrders() async throws {
        let log = PurchaseLog()
        let result = try await call(
            "play_get_orders", ["orderIds": .array([.string(orderId), .string("GPA.2")])], provider: purchaseProvider(log))
        #expect(log.all.count == 1)
        #expect(log.last?.path == "\(app)/orders:batchGet")
        #expect(log.last?.query == "orderIds=\(orderId)&orderIds=GPA.2")
        #expect(try structured(ToolOutput.Orders.self, of: result).orders.count == 2)
        #expect(try text(of: result).contains("Order GPA.2 (com.example.app): PROCESSED"))

        let tooMany = Value.array((0...PlayTools.maxOrdersPerCall).map { .string("GPA.\($0)") })
        #expect(await failure("play_get_orders", ["orderIds": tooMany], provider: purchaseProvider(log))?.contains("at most") == true)
        #expect(await failure("play_get_orders", [:], provider: purchaseProvider(log))?.contains("orderIds") == true)
        let empty = try await call(
            "play_get_orders", ["orderIds": .array([.string("GPA.3"), .string("GPA.4")])],
            provider: purchaseProvider(log) { _ in (200, "{}") })
        #expect(try text(of: empty).contains("no orders"))
        #expect(log.all.count == 2)
    }

    @Test("play_get_product_purchase uses the v2 method by default and leaves account ids out")
    func productPurchaseV2() async throws {
        let log = PurchaseLog()
        let result = try await call("play_get_product_purchase", ["token": .string(token)], provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/purchases/productsv2/tokens/\(token)")
        let rendered = try text(of: result)
        #expect(rendered.contains("One-time purchase \(shortToken) (com.example.app, v2): PURCHASED"))
        #expect(rendered.contains("TEST purchase"))
        #expect(rendered.contains("order GPA.5"))
        #expect(rendered.contains("coins_100 buy x2 refundable 2 CONSUMPTION_STATE_YET_TO_BE_CONSUMED"))
        #expect(!rendered.contains(token))
        let output = try structured(ToolOutput.ProductPurchase.self, of: result)
        #expect(output.api == "productsv2")
        #expect(output.testPurchase)
        #expect(output.lineItems?.first?.quantity == 2)
        #expect(!(try structuredText(of: result)).contains("account-1"))
        let refused = await failure(
            "play_get_product_purchase", ["token": .string(token), "productId": "coins_100"], provider: purchaseProvider(log))
        #expect(refused?.contains("only for api v1") == true)
    }

    @Test("play_get_product_purchase api v1 needs productId and reports the purchase type")
    func productPurchaseV1() async throws {
        let log = PurchaseLog()
        let result = try await call(
            "play_get_product_purchase", ["token": .string(token), "api": "v1", "productId": "coins_100"],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/purchases/products/coins_100/tokens/\(token)")
        let rendered = try text(of: result)
        #expect(rendered.contains("older v1 method"))
        #expect(rendered.contains("rewarded purchase"))
        #expect(rendered.contains("purchased 2025-11-01T10:00:00Z"))
        let output = try structured(ToolOutput.ProductPurchase.self, of: result)
        #expect(output.purchaseType == "rewarded")
        #expect(output.consumptionState == "not consumed")
        #expect(output.testPurchase == false)
        #expect(!(try structuredText(of: result)).contains("secret payload"))
        #expect(
            await failure("play_get_product_purchase", ["token": .string(token), "api": "v1"], provider: purchaseProvider(log))?
                .contains("productId") == true)
        #expect(
            await failure("play_get_product_purchase", ["token": .string(token), "api": "v3"], provider: purchaseProvider(log))?
                .contains("api") == true)
    }

    @Test("play_get_subscription_purchase renders state and items, and keeps personal fields and other tokens out")
    func subscriptionPurchase() async throws {
        let log = PurchaseLog()
        let result = try await call("play_get_subscription_purchase", ["token": .string(token)], provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/purchases/subscriptionsv2/tokens/\(token)")
        let rendered = try text(of: result)
        #expect(rendered.contains("Subscription purchase \(shortToken) (com.example.app): SUBSCRIPTION_STATE_CANCELED"))
        #expect(rendered.contains("TEST purchase"))
        #expect(rendered.contains("paused; resumes 2026-12-15T00:00:00Z"))
        #expect(rendered.contains("pending order GPA.9"))
        #expect(rendered.contains("canceled by user at 2026-11-02T00:00:00Z survey reason CANCEL_SURVEY_REASON_OTHERS"))
        #expect(rendered.contains("premium_monthly monthly/intro autoRenewing auto-renew OFF expires 2026-12-01T00:00:00Z"))
        #expect(rendered.contains("price EUR 5.00"))
        #expect(rendered.contains("latest order GPA.8"))
        #expect(rendered.contains("price change OUTSTANDING (PRICE_INCREASE) to EUR 6.00"))
        #expect(rendered.contains("plan transition SCHEDULED to premium_yearly/yearly"))
        #expect(rendered.contains("targeted offers: winback"))
        #expect(rendered.contains("to be replaced by premium_plus"))
        #expect(rendered.contains("to be removed at next renewal"))
        #expect(rendered.contains("token oldert…"))
        #expect(rendered.contains("omitted"))
        let output = try structured(ToolOutput.SubscriptionPurchase.self, of: result)
        #expect(output.etag == "etag-1")
        #expect(output.linkedPurchaseToken == "oldert…")
        #expect(output.omittedFields == ["externalAccountIdentifiers", "subscribeWithGoogleInfo", "outOfAppPurchaseContext"])
        let everything = rendered + (try structuredText(of: result))
        for secret in [
            token, "oldertoken-should-not-appear-in-full", "user@example.com", "Example", "profile-9", "account-1", "external-1",
            "private free text", "expired-token-value",
        ] {
            #expect(!everything.contains(secret), "\(secret) leaked")
        }
    }

    @Test("play_list_voided_purchases maps the window, type, and paging, and shortens tokens in the text")
    func voidedPurchases() async throws {
        let log = PurchaseLog()
        let result = try await call(
            "play_list_voided_purchases",
            [
                "startTime": "2025-11-01T00:00:00Z", "endTime": "1762041600000", "type": 1,
                "includeQuantityBasedPartialRefund": true, "maxResults": 20,
            ],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/purchases/voidedpurchases")
        #expect(
            log.last?.query == "startTime=1761955200000&endTime=1762041600000&type=1&includeQuantityBasedPartialRefund=true&maxResults=20")
        let rendered = try text(of: result)
        #expect(rendered.contains("order GPA.7 token \(shortToken) voided 2025-11-02T10:00:00Z by user reason remorse quantity 1"))
        #expect(rendered.contains("pass pageToken page-2"))
        #expect(!rendered.contains(token))
        let output = try structured(ToolOutput.VoidedPurchases.self, of: result)
        #expect(output.voidedPurchases.first?.purchaseToken == token)
        #expect(output.nextPageToken == "page-2")

        _ = try await call("play_list_voided_purchases", ["pageToken": "page-2"], provider: purchaseProvider(log))
        #expect(log.last?.query == "maxResults=100&token=page-2")
        let none = try await call("play_list_voided_purchases", [:], provider: purchaseProvider(log) { _ in (200, "{}") })
        #expect(try text(of: none).contains("No voided purchases"))
    }

    @Test(
        "play_list_voided_purchases refuses malformed arguments before any request",
        arguments: [
            ["startTime": Value.string("yesterday")], ["type": 2], ["maxResults": 0], ["maxResults": 1_001],
            ["startTime": "2026-11-02T00:00:00Z", "endTime": "2026-11-01T00:00:00Z"], ["pageToken": "p", "startIndex": 1],
            ["endTime": "99999999999999999999999"],
        ] as [[String: Value]])
    func voidedPurchasesValidation(arguments: [String: Value]) async {
        let log = PurchaseLog()
        #expect(await failure("play_list_voided_purchases", arguments, provider: purchaseProvider(log)) != nil)
        #expect(log.all.isEmpty)
    }

    @Test("play_get_external_transaction renders amounts and state")
    func externalTransaction() async throws {
        let log = PurchaseLog()
        let result = try await call("play_get_external_transaction", ["externalTransactionId": "txn-0001"], provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/externalTransactions/txn-0001")
        let rendered = try text(of: result)
        #expect(rendered.contains("External transaction txn-0001 (com.example.app): TRANSACTION_REPORTED"))
        #expect(rendered.contains("original: pre-tax USD 9.99, tax USD 0.80"))
        #expect(rendered.contains("current (after refunds): pre-tax USD 8.00, tax USD 0.64"))
        #expect(rendered.contains("tax region IN"))
        #expect(rendered.contains("TEST purchase"))
        let output = try structured(ToolOutput.ExternalTransaction.self, of: result)
        #expect(output.kind == "oneTime")
        #expect(!(try structuredText(of: result)).contains("KERALA"))
        #expect(
            await failure("play_get_external_transaction", ["externalTransactionId": ".."], provider: purchaseProvider(log)) != nil)
    }
}

@Suite("Purchase write tools", .serialized)
struct PurchaseWriteToolTests {

    @Test("play_manage_order refund needs confirm, names the order by prefix, and sends revoke")
    func refund() async throws {
        let log = PurchaseLog()
        let refused = await failure(
            "play_manage_order", ["action": "refund", "orderId": .string(orderId), "revoke": true], provider: purchaseProvider(log))
        let message = try #require(refused)
        #expect(message.contains("refunds order GPA.12…"))
        #expect(message.contains("ends their access"))
        #expect(!message.contains(orderId))
        #expect(log.all.isEmpty)

        let result = try await call(
            "play_manage_order", ["action": "refund", "orderId": .string(orderId), "revoke": true, "confirm": true],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/orders/\(orderId):refund")
        #expect(log.last?.query == "revoke=true")
        #expect(try text(of: result).contains("Refunded order \(orderId) of com.example.app and revoked access"))
        let output = try structured(ToolOutput.PurchaseWrite.self, of: result)
        #expect(output.resource == "order")
        #expect(output.applied)

        #expect(
            await failure(
                "play_manage_order", ["action": "refund", "orderId": .string(orderId), "body": "{}", "confirm": true],
                provider: purchaseProvider(log))?.contains("does not take body") == true)
    }

    @Test("play_manage_order reviewRefund checks the body against Google's request shape")
    func reviewRefund() async throws {
        let log = PurchaseLog()
        let base: [String: Value] = ["action": "reviewRefund", "orderId": .string(orderId), "confirm": true]
        let bad = [
            "[]", #"{"refundPreference":"MAYBE","pendingRefundToken":"p","sampleContentProvided":true}"#,
            #"{"refundPreference":"APPROVE","sampleContentProvided":true}"#,
            #"{"refundPreference":"APPROVE","pendingRefundToken":"p"}"#,
            #"{"refundPreference":"APPROVE","pendingRefundToken":"p","sampleContentProvided":true,"consumptionPercentageMilliunits":100001}"#,
            #"{"refundPreference":"APPROVE","pendingRefundToken":"p","sampleContentProvided":true,"consumptionUsageEvents":[1]}"#,
            #"{"refundPreference":"APPROVE","pendingRefundToken":"p","sampleContentProvided":true,"orderId":"x"}"#,
        ]
        for body in bad {
            var arguments = base
            arguments["body"] = .string(body)
            #expect(await failure("play_manage_order", arguments, provider: purchaseProvider(log)) != nil, "\(body)")
        }
        #expect(log.all.isEmpty)
        var arguments = base
        arguments["body"] = .string(
            #"{"refundPreference":"APPROVE","pendingRefundToken":"pending-1","sampleContentProvided":true,"consumptionPercentageMilliunits":45200,"#
                + #""consumptionUsageEvents":[{"consumptionTime":"2026-11-01T00:00:00Z"}]}"#)
        let result = try await call("play_manage_order", arguments, provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/orders/\(orderId):reviewrefund")
        #expect(try log.last?.json()["consumptionPercentageMilliunits"] as? Int == 45200)
        #expect(try text(of: result).contains("Sent refund preference APPROVE"))
    }

    @Test("play_manage_product_purchase acknowledges with a payload and consumes")
    func productPurchase() async throws {
        let log = PurchaseLog()
        let acknowledged = try await call(
            "play_manage_product_purchase",
            ["action": "acknowledge", "productId": "coins_100", "token": .string(token), "developerPayload": "ref-1", "confirm": true],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/purchases/products/coins_100/tokens/\(token):acknowledge")
        #expect(try log.last?.json()["developerPayload"] as? String == "ref-1")
        #expect(try text(of: acknowledged).contains("Acknowledged the purchase of 'coins_100' (token \(shortToken))"))
        #expect(try structured(ToolOutput.PurchaseWrite.self, of: acknowledged).ids == ["productId": "coins_100", "token": shortToken])

        let refused = await failure(
            "play_manage_product_purchase", ["action": "consume", "productId": "coins_100", "token": .string(token)],
            provider: purchaseProvider(log))
        #expect(refused?.contains("consumes the purchase of 'coins_100' (token \(shortToken))") == true)
        #expect(
            await failure(
                "play_manage_product_purchase",
                ["action": "consume", "productId": "coins_100", "token": .string(token), "developerPayload": "x", "confirm": true],
                provider: purchaseProvider(log))?.contains("does not take developerPayload") == true)
        _ = try await call(
            "play_manage_product_purchase", ["action": "consume", "productId": "coins_100", "token": .string(token), "confirm": true],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/purchases/products/coins_100/tokens/\(token):consume")
        #expect(log.all.count == 2)
    }

    @Test("play_manage_subscription_purchase cancel and revoke send their contexts")
    func cancelAndRevoke() async throws {
        let log = PurchaseLog()
        _ = try await call(
            "play_manage_subscription_purchase",
            [
                "action": "cancel", "token": .string(token), "cancellationType": "DEVELOPER_REQUESTED_STOP_PAYMENTS", "etag": "etag-1",
                "confirm": true,
            ],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/purchases/subscriptionsv2/tokens/\(token):cancel")
        let context = try #require(try log.last?.json()["cancellationContext"] as? [String: Any])
        #expect(context["cancellationType"] as? String == "DEVELOPER_REQUESTED_STOP_PAYMENTS")
        #expect(context["etag"] as? String == "etag-1")

        let revoked = try await call(
            "play_manage_subscription_purchase",
            ["action": "revoke", "token": .string(token), "refundType": "item", "productId": "addon", "confirm": true],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/purchases/subscriptionsv2/tokens/\(token):revoke")
        let revocation = try #require(try log.last?.json()["revocationContext"] as? [String: Any])
        #expect((revocation["itemBasedRefund"] as? [String: Any])?["productId"] as? String == "addon")
        #expect(try structured(ToolOutput.PurchaseWrite.self, of: revoked).ids["productId"] == "addon")

        let failures: [[String: Value]] = [
            ["action": "cancel", "token": .string(token), "confirm": true],
            ["action": "cancel", "token": .string(token), "cancellationType": "LATER", "confirm": true],
            ["action": "revoke", "token": .string(token), "confirm": true],
            ["action": "revoke", "token": .string(token), "refundType": "item", "confirm": true],
            ["action": "revoke", "token": .string(token), "refundType": "full", "productId": "addon", "confirm": true],
            ["action": "cancel", "token": .string(token), "cancellationType": "USER_REQUESTED_STOP_RENEWALS", "deferDays": 3],
        ]
        for arguments in failures {
            #expect(await failure("play_manage_subscription_purchase", arguments, provider: purchaseProvider(log)) != nil, "\(arguments)")
        }
        #expect(log.all.count == 2)
    }

    @Test("play_manage_subscription_purchase defer needs the etag and days, and validateOnly needs no confirm")
    func deferral() async throws {
        let log = PurchaseLog()
        let checked = try await call(
            "play_manage_subscription_purchase",
            ["action": "defer", "token": .string(token), "deferDays": 7, "etag": "etag-1", "validateOnly": true],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/purchases/subscriptionsv2/tokens/\(token):defer")
        let context = try #require(try log.last?.json()["deferralContext"] as? [String: Any])
        #expect(context["deferDuration"] as? String == "604800s")
        #expect(context["validateOnly"] as? Bool == true)
        #expect(try text(of: checked).contains("nothing was changed"))
        #expect(try structured(ToolOutput.PurchaseWrite.self, of: checked).applied == false)

        let applied = try await call(
            "play_manage_subscription_purchase",
            ["action": "defer", "token": .string(token), "deferDays": 7, "etag": "etag-1", "confirm": true],
            provider: purchaseProvider(log))
        #expect(try log.last?.json()["deferralContext"].flatMap { $0 as? [String: Any] }?["validateOnly"] == nil)
        #expect(try text(of: applied).contains("New expiry: premium_monthly until 2026-12-08T00:00:00Z"))
        let output = try structured(ToolOutput.PurchaseWrite.self, of: applied)
        #expect(output.deferral?.itemExpiryTimeDetails?.first?.productId == "premium_monthly")

        let failures: [[String: Value]] = [
            ["action": "defer", "token": .string(token), "deferDays": 7, "confirm": true],
            ["action": "defer", "token": .string(token), "etag": "etag-1", "confirm": true],
            ["action": "defer", "token": .string(token), "deferDays": 400, "etag": "etag-1", "confirm": true],
            ["action": "defer", "token": .string(token), "deferDays": 7, "etag": "etag-1"],
        ]
        for arguments in failures {
            #expect(await failure("play_manage_subscription_purchase", arguments, provider: purchaseProvider(log)) != nil, "\(arguments)")
        }
        #expect(log.all.count == 2)
    }

    @Test("play_manage_subscription_purchase acknowledge goes to the v1 method with the subscription id")
    func acknowledgeSubscription() async throws {
        let log = PurchaseLog()
        let result = try await call(
            "play_manage_subscription_purchase",
            ["action": "acknowledge", "token": .string(token), "productId": "premium_monthly", "confirm": true],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/purchases/subscriptions/premium_monthly/tokens/\(token):acknowledge")
        #expect(try text(of: result).contains("Acknowledged subscription purchase \(shortToken)"))
        #expect(
            await failure(
                "play_manage_subscription_purchase", ["action": "acknowledge", "token": .string(token), "confirm": true],
                provider: purchaseProvider(log))?.contains("productId") == true)
    }

    @Test("play_manage_subscriber_plan schedules and cancels transitions and changes offer targeting")
    func subscriberPlan() async throws {
        let log = PurchaseLog()
        let scheduled = try await call(
            "play_manage_subscriber_plan",
            [
                "action": "schedulePlanTransition", "token": .string(token), "productId": "premium_monthly",
                "earliestTransitionEffectiveTime": "2026-12-01T00:00:00Z", "transitionMode": "definite", "etag": "etag-1",
                "confirm": true,
            ],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/purchases/subscriptionsv2/tokens/\(token):schedulePlanTransition")
        let body = try #require(try log.last?.json())
        #expect(body["definiteTransition"] != nil)
        #expect(body["etag"] as? String == "etag-1")
        #expect(try text(of: scheduled).contains("to premium_monthly/yearly, state SCHEDULED"))
        #expect(try structured(ToolOutput.PurchaseWrite.self, of: scheduled).planTransition?.basePlanId == "yearly")

        let definite = await failure(
            "play_manage_subscriber_plan",
            [
                "action": "schedulePlanTransition", "token": .string(token), "productId": "premium_monthly",
                "earliestTransitionEffectiveTime": "2026-12-01T00:00:00Z", "transitionMode": "definite",
            ],
            provider: purchaseProvider(log))
        #expect(definite?.contains("cannot be canceled afterwards") == true)

        _ = try await call(
            "play_manage_subscriber_plan",
            ["action": "cancelPlanTransition", "token": .string(token), "productId": "premium_monthly", "confirm": true],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/purchases/subscriptionsv2/tokens/\(token):cancelPlanTransition")

        let targeted = try await call(
            "play_manage_subscriber_plan",
            ["action": "activateOfferTargeting", "token": .string(token), "offerId": "winback", "confirm": true],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/purchases/subscriptionsv2/tokens/\(token):activateOfferTargeting")
        #expect(try log.last?.json()["offerId"] as? String == "winback")
        #expect(try text(of: targeted).contains("Targeted offer winback at"))
        let withdrawn = try await call(
            "play_manage_subscriber_plan",
            ["action": "deactivateOfferTargeting", "token": .string(token), "offerId": "winback", "confirm": true],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/purchases/subscriptionsv2/tokens/\(token):deactivateOfferTargeting")
        #expect(try text(of: withdrawn).contains("Withdrew offer winback from"))

        let failures: [[String: Value]] = [
            ["action": "schedulePlanTransition", "token": .string(token), "productId": "p", "confirm": true],
            [
                "action": "schedulePlanTransition", "token": .string(token), "productId": "p",
                "earliestTransitionEffectiveTime": "soon", "confirm": true,
            ],
            ["action": "activateOfferTargeting", "token": .string(token), "confirm": true],
            ["action": "activateOfferTargeting", "token": .string(token), "offerId": "a:b", "confirm": true],
            ["action": "cancelPlanTransition", "token": .string(token), "offerId": "winback", "productId": "p", "confirm": true],
        ]
        for arguments in failures {
            #expect(await failure("play_manage_subscriber_plan", arguments, provider: purchaseProvider(log)) != nil, "\(arguments)")
        }
        #expect(log.all.count == 4)
    }

    @Test("play_manage_external_transaction create checks the body and reports it")
    func createExternalTransaction() async throws {
        let log = PurchaseLog()
        let valid =
            #"{"originalPreTaxAmount":{"priceMicros":"9990000","currency":"USD"},"originalTaxAmount":{"priceMicros":"0","currency":"USD"},"#
            + #""transactionTime":"2026-11-01T10:00:00Z","userTaxAddress":{"regionCode":"US"},"oneTimeTransaction":{"externalTransactionToken":"t"}}"#
        let result = try await call(
            "play_manage_external_transaction",
            ["action": "create", "externalTransactionId": "txn-0001", "body": .string(valid), "confirm": true],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/externalTransactions")
        #expect(log.last?.query == "externalTransactionId=txn-0001")
        #expect(try log.last?.json()["transactionTime"] as? String == "2026-11-01T10:00:00Z")
        #expect(try text(of: result).contains("Reported external transaction txn-0001"))
        #expect(try structured(ToolOutput.PurchaseWrite.self, of: result).externalTransaction?.transactionState == "TRANSACTION_REPORTED")

        let bad = [
            #"{"externalTransactionId":"other","originalPreTaxAmount":{},"originalTaxAmount":{},"transactionTime":"2026-11-01T10:00:00Z","userTaxAddress":{},"oneTimeTransaction":{}}"#,
            #"{"originalPreTaxAmount":{},"transactionTime":"2026-11-01T10:00:00Z","userTaxAddress":{},"oneTimeTransaction":{}}"#,
            #"{"originalPreTaxAmount":{},"originalTaxAmount":{},"transactionTime":"2026-11-01T10:00:00Z","userTaxAddress":{}}"#,
            #"{"originalPreTaxAmount":{},"originalTaxAmount":{},"transactionTime":"later","userTaxAddress":{},"oneTimeTransaction":{}}"#,
        ]
        for body in bad {
            #expect(
                await failure(
                    "play_manage_external_transaction",
                    ["action": "create", "externalTransactionId": "txn-0002", "body": .string(body), "confirm": true],
                    provider: purchaseProvider(log)) != nil, "\(body)")
        }
        #expect(
            await failure(
                "play_manage_external_transaction",
                ["action": "create", "externalTransactionId": "txn 2", "body": .string(valid), "confirm": true],
                provider: purchaseProvider(log)) != nil)
        #expect(log.all.count == 1)
    }

    @Test("play_manage_external_transaction refund converts a partial amount to micros")
    func refundExternalTransaction() async throws {
        let log = PurchaseLog()
        let refused = await failure(
            "play_manage_external_transaction",
            [
                "action": "refund", "externalTransactionId": "txn-0001", "refundTime": "2026-11-05T00:00:00Z", "refundType": "partial",
                "refundId": "refund-1", "refundAmount": "1.99", "currency": "usd",
            ],
            provider: purchaseProvider(log))
        #expect(refused?.contains("records a partial refund of USD 1.99 of external transaction txn-…") == true)
        let result = try await call(
            "play_manage_external_transaction",
            [
                "action": "refund", "externalTransactionId": "txn-0001", "refundTime": "2026-11-05T00:00:00Z", "refundType": "partial",
                "refundId": "refund-1", "refundAmount": "1.99", "currency": "usd", "confirm": true,
            ],
            provider: purchaseProvider(log))
        #expect(log.last?.path == "\(app)/externalTransactions/txn-0001:refund")
        let partial = try #require(try log.last?.json()["partialRefund"] as? [String: Any])
        #expect((partial["refundPreTaxAmount"] as? [String: Any])?["priceMicros"] as? String == "1990000")
        #expect((partial["refundPreTaxAmount"] as? [String: Any])?["currency"] as? String == "USD")
        #expect(try text(of: result).contains("Refunded external transaction txn-0001"))

        let base: [String: Value] = [
            "action": "refund", "externalTransactionId": "txn-0001", "refundTime": "2026-11-05T00:00:00Z", "confirm": true,
        ]
        let failures: [[String: Value]] = [
            ["refundType": "partial", "refundId": "r", "refundAmount": "1.9999999", "currency": "USD"],
            ["refundType": "partial", "refundId": "r", "refundAmount": "0", "currency": "USD"],
            ["refundType": "partial", "refundAmount": "1", "currency": "USD"],
            ["refundType": "full", "refundAmount": "1"],
            ["refundType": "full", "refundTime": "tomorrow"],
            [:],
        ]
        for extra in failures {
            let arguments = base.merging(extra) { _, new in new }
            #expect(await failure("play_manage_external_transaction", arguments, provider: purchaseProvider(log)) != nil, "\(extra)")
        }
        #expect(log.all.count == 1)
    }
}
