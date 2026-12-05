import Foundation
import GoogleAuthKit

// MARK: - Arbitrary JSON

/// Any JSON value, kept exactly as Google sent it.
///
/// The monetization resources (subscriptions, base plans, offers, one-time products, in-app
/// products) are large, deeply nested, and still growing. Modelling every field would drop the
/// ones Google adds next; holding the resource as JSON keeps them, so a value read here can be
/// written back, or handed to a caller, without losing anything.
public enum GooglePlayJSON: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([GooglePlayJSON])
    case object([String: GooglePlayJSON])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([GooglePlayJSON].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: GooglePlayJSON].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    /// The number as an `Int`, truncated toward zero, or `nil` when it is not a number or does not
    /// fit. `Int(_:)` traps on a value outside `Int`'s range, and a response is not trusted to
    /// stay inside it.
    var integerValue: Int? {
        numberValue.flatMap { Int(exactly: $0.rounded(.towardZero)) }
    }

    public var arrayValue: [GooglePlayJSON]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: GooglePlayJSON]? {
        if case .object(let value) = self { return value }
        return nil
    }

    /// The member `key` of an object, or `nil` for any other value.
    public subscript(key: String) -> GooglePlayJSON? {
        objectValue?[key]
    }

    /// Parses `text` as a JSON object.
    ///
    /// - Parameters:
    ///   - text: The JSON text, such as `{"listings":[]}`.
    ///   - name: What the text is, for the error message.
    /// - Throws: `GoogleAPIError.invalidConfiguration(reason:)` when the text is not valid JSON
    ///   or is valid JSON but not an object.
    public static func object(parsing text: String, name: String = "body") throws -> [String: GooglePlayJSON] {
        let value: GooglePlayJSON
        do {
            value = try JSONDecoder().decode(GooglePlayJSON.self, from: Data(text.utf8))
        } catch {
            throw GoogleAPIError.invalidConfiguration(reason: "\(name) is not valid JSON: \(error.localizedDescription)")
        }
        guard let object = value.objectValue else {
            throw GoogleAPIError.invalidConfiguration(reason: "\(name) must be a JSON object.")
        }
        return object
    }
}

/// A Play resource held as its full JSON object, with typed accessors for the fields this
/// package reads.
///
/// Encoding writes the object back unchanged, so unknown fields survive a round trip.
public protocol GooglePlayJSONResource: Codable, Sendable, Equatable {
    /// The resource exactly as Google sent it, or as it will be sent.
    var json: [String: GooglePlayJSON] { get }
    init(json: [String: GooglePlayJSON])
}

extension GooglePlayJSONResource {
    public init(from decoder: any Decoder) throws {
        self.init(json: try [String: GooglePlayJSON](from: decoder))
    }

    public func encode(to encoder: any Encoder) throws {
        try json.encode(to: encoder)
    }

    func string(_ key: String) -> String? { json[key]?.stringValue }

    func objects(_ key: String) -> [[String: GooglePlayJSON]] {
        (json[key]?.arrayValue ?? []).compactMap(\.objectValue)
    }

    /// The `tag` of each entry in the resource's `offerTags`.
    public var offerTags: [String] {
        objects("offerTags").compactMap { $0["tag"]?.stringValue }
    }
}

// MARK: - Money

/// An amount of money (`google.type.Money`): whole `units` as a decimal string and `nanos`.
public struct GooglePlayMoney: Codable, Sendable, Equatable {
    /// ISO 4217 code, such as `USD`.
    public var currencyCode: String?
    /// Whole units, as Google sends them: a decimal string such as `"4"`.
    public var units: String?
    /// Billionths of a unit, between -999,999,999 and 999,999,999.
    public var nanos: Int?

    public init(currencyCode: String? = nil, units: String? = nil, nanos: Int? = nil) {
        self.currencyCode = currencyCode
        self.units = units
        self.nanos = nanos
    }

    init?(json: GooglePlayJSON?) {
        guard let object = json?.objectValue else { return nil }
        self.init(
            currencyCode: object["currencyCode"]?.stringValue,
            units: object["units"]?.stringValue,
            nanos: object["nanos"]?.integerValue)
    }

    /// Parses a non-negative decimal amount such as `4.99` into units and nanos, exactly.
    ///
    /// - Throws: `GoogleAPIError.invalidConfiguration(reason:)` unless `amount` is digits with
    ///   at most nine decimal places and `currencyCode` is three letters.
    public static func parse(amount: String, currencyCode: String) throws -> GooglePlayMoney {
        let currency = currencyCode.uppercased()
        guard currency.count == 3, currency.unicodeScalars.allSatisfy({ ("A"..."Z").contains($0) }) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Currency '\(currencyCode)' is not a three-letter ISO 4217 code such as USD.")
        }
        let parts = amount.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let digits = CharacterSet(charactersIn: "0123456789")
        let whole = parts[0]
        let fraction = parts.count > 1 ? parts[1] : ""
        guard !whole.isEmpty, whole.unicodeScalars.allSatisfy(digits.contains),
            fraction.unicodeScalars.allSatisfy(digits.contains), fraction.count <= 9, parts.count == 1 || !fraction.isEmpty,
            whole.count <= 18
        else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Amount '\(amount)' is not a non-negative decimal with at most nine decimal places, such as 4.99.")
        }
        let padded = fraction.padding(toLength: 9, withPad: "0", startingAt: 0)
        let units = String(Int64(whole) ?? 0)
        return GooglePlayMoney(currencyCode: currency, units: units, nanos: Int(padded) ?? 0)
    }

    /// The amount as a decimal with at least two places, such as `4.99` or `650.00`.
    public var decimal: String {
        let rawUnits = units ?? "0"
        let rawNanos = nanos ?? 0
        let negative = rawUnits.hasPrefix("-") || rawNanos < 0
        let wholeDigits = rawUnits.hasPrefix("-") ? String(rawUnits.dropFirst()) : rawUnits
        // Uses magnitude rather than abs(_:), which traps on Int.min.
        let digits = String(rawNanos.magnitude)
        var fraction = String(repeating: "0", count: max(0, 9 - digits.count)) + digits
        while fraction.count > 2, fraction.hasSuffix("0") { fraction.removeLast() }
        return "\(negative ? "-" : "")\(wholeDigits.isEmpty ? "0" : wholeDigits).\(fraction)"
    }

    /// The currency and amount, such as `USD 4.99`.
    public var display: String {
        "\(currencyCode ?? "?") \(decimal)"
    }
}

/// One region's price on a base plan or purchase option, read from its regional configuration.
public struct GooglePlayRegionalPrice: Codable, Sendable, Equatable {
    /// ISO 3166-1 alpha-2 region code, such as `US`.
    public let regionCode: String
    public let price: GooglePlayMoney?
    /// Whether new buyers can purchase in this region, when Google says.
    public let available: Bool?

    public init(regionCode: String, price: GooglePlayMoney?, available: Bool?) {
        self.regionCode = regionCode
        self.price = price
        self.available = available
    }
}

/// A localized title and description of a subscription or one-time product.
public struct GooglePlayProductListing: Codable, Sendable, Equatable {
    public let languageCode: String?
    public let title: String?
    public let description: String?

    public init(languageCode: String? = nil, title: String? = nil, description: String? = nil) {
        self.languageCode = languageCode
        self.title = title
        self.description = description
    }

    init(json: [String: GooglePlayJSON]) {
        self.init(
            languageCode: json["languageCode"]?.stringValue, title: json["title"]?.stringValue,
            description: json["description"]?.stringValue)
    }
}

/// How quickly a catalog change must reach users (`latencyTolerance`).
///
/// Google's `PRODUCT_UPDATE_LATENCY_TOLERANCE_UNSPECIFIED` means the default, latency-sensitive,
/// so it is not a case here: leave the value `nil` instead.
public enum GooglePlayLatencyTolerance: String, Codable, Sendable, CaseIterable {
    /// The change propagates within minutes. Google's default.
    case latencySensitive = "PRODUCT_UPDATE_LATENCY_TOLERANCE_LATENCY_SENSITIVE"
    /// The change may take up to about 24 hours, in exchange for higher update throughput.
    case latencyTolerant = "PRODUCT_UPDATE_LATENCY_TOLERANCE_LATENCY_TOLERANT"
}

/// One page of a catalog list.
public struct GooglePlayCatalogPage<Item: Codable & Sendable>: Codable, Sendable {
    public let items: [Item]
    /// Pass to the same list call to read the next page; `nil` on the last page.
    public let nextPageToken: String?

    public init(items: [Item], nextPageToken: String?) {
        self.items = items
        self.nextPageToken = nextPageToken
    }
}

/// Regional configuration entries read as prices.
private func regionalPriceList(
    _ configs: [[String: GooglePlayJSON]],
    availability: ([String: GooglePlayJSON]) -> Bool?
) -> [GooglePlayRegionalPrice] {
    configs.compactMap { config in
        config["regionCode"]?.stringValue.map { code in
            GooglePlayRegionalPrice(
                regionCode: code, price: GooglePlayMoney(json: config["price"]), available: availability(config))
        }
    }
}

// MARK: - Subscriptions

/// A subscription (`monetization.subscriptions`): its listings and base plans.
public struct GooglePlaySubscription: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    public var packageName: String? { string("packageName") }
    public var productId: String? { string("productId") }
    public var listings: [GooglePlayProductListing] { objects("listings").map(GooglePlayProductListing.init(json:)) }
    public var basePlans: [GooglePlayBasePlan] { objects("basePlans").map(GooglePlayBasePlan.init(json:)) }
}

/// A subscription's base plan: its billing period, renewal type, state, and regional prices.
public struct GooglePlayBasePlan: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    public var basePlanId: String? { string("basePlanId") }
    /// `DRAFT`, `ACTIVE`, or `INACTIVE`.
    public var state: String? { string("state") }

    /// Which kind of base plan this is: `autoRenewing`, `prepaid`, or `installments`.
    public var type: String? {
        ["autoRenewing", "prepaid", "installments"].first { json["\($0)BasePlanType"]?.objectValue != nil }
    }

    private var typeConfig: [String: GooglePlayJSON]? {
        type.flatMap { json["\($0)BasePlanType"]?.objectValue }
    }

    /// The ISO 8601 billing period, such as `P1M`.
    public var billingPeriodDuration: String? { typeConfig?["billingPeriodDuration"]?.stringValue }

    /// How the plan renews, in words: `auto-renewing`, `prepaid (no renewal)`, or the
    /// installments renewal type and committed payment count.
    public var renewalDescription: String? {
        switch type {
        case "autoRenewing": return "auto-renewing"
        case "prepaid": return "prepaid (no renewal)"
        case "installments":
            let renewal = typeConfig?["renewalType"]?.stringValue ?? "RENEWAL_TYPE_UNSPECIFIED"
            let payments = typeConfig?["committedPaymentsCount"]?.integerValue.map { ", \($0) committed payments" } ?? ""
            return "installments (\(renewal)\(payments))"
        default: return nil
        }
    }

    public var regionalPrices: [GooglePlayRegionalPrice] {
        regionalPriceList(objects("regionalConfigs")) { $0["newSubscriberAvailability"]?.boolValue }
    }

    /// The USD and EUR prices for regions Play may launch in later, when set.
    public var otherRegionsPrices: [GooglePlayMoney] {
        let config = json["otherRegionsConfig"]
        return [config?["usdPrice"], config?["eurPrice"]].compactMap(GooglePlayMoney.init(json:))
    }
}

/// A subscription offer (`monetization.subscriptions.basePlans.offers`).
public struct GooglePlaySubscriptionOffer: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    public var packageName: String? { string("packageName") }
    public var productId: String? { string("productId") }
    public var basePlanId: String? { string("basePlanId") }
    public var offerId: String? { string("offerId") }
    /// `DRAFT`, `ACTIVE`, or `INACTIVE`.
    public var state: String? { string("state") }
    public var startTime: String? { string("startTime") }
    public var endTime: String? { string("endTime") }

    /// Each phase's ISO 8601 duration and how many times it recurs, in order.
    public var phases: [(duration: String?, recurrenceCount: Int?)] {
        objects("phases").map { phase in
            (phase["duration"]?.stringValue, phase["recurrenceCount"]?.integerValue)
        }
    }

    /// How many regions the offer is configured for.
    public var regionCount: Int { objects("regionalConfigs").count }
}

// MARK: - One-time products

/// A one-time product (`monetization.onetimeproducts`): its listings and purchase options.
public struct GooglePlayOneTimeProduct: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    public var packageName: String? { string("packageName") }
    public var productId: String? { string("productId") }
    public var listings: [GooglePlayProductListing] { objects("listings").map(GooglePlayProductListing.init(json:)) }
    public var purchaseOptions: [GooglePlayPurchaseOption] {
        objects("purchaseOptions").map(GooglePlayPurchaseOption.init(json:))
    }
    /// The regions version the product was generated with (output only).
    public var regionsVersion: String? { json["regionsVersion"]?["version"]?.stringValue }
}

/// A purchase option of a one-time product: buy or rent, with its state and regional prices.
public struct GooglePlayPurchaseOption: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    public var purchaseOptionId: String? { string("purchaseOptionId") }
    /// `DRAFT`, `ACTIVE`, `INACTIVE`, or `INACTIVE_PUBLISHED`.
    public var state: String? { string("state") }

    /// `buy` or `rent`.
    public var type: String? {
        ["buy", "rent"].first { json["\($0)Option"]?.objectValue != nil }
    }

    /// Whether the buy option is offered to billing library versions that predate purchase options.
    public var legacyCompatible: Bool? { json["buyOption"]?["legacyCompatible"]?.boolValue }

    public var regionalPrices: [GooglePlayRegionalPrice] {
        regionalPriceList(objects("regionalPricingAndAvailabilityConfigs")) { config in
            config["availability"]?.stringValue.map { $0 == "AVAILABLE" }
        }
    }
}

/// An offer on a one-time product's purchase option: a discount, pre-order, or game reward.
public struct GooglePlayOneTimeProductOffer: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    public var packageName: String? { string("packageName") }
    public var productId: String? { string("productId") }
    public var purchaseOptionId: String? { string("purchaseOptionId") }
    public var offerId: String? { string("offerId") }
    /// `DRAFT`, `ACTIVE`, `CANCELLED`, or `INACTIVE`.
    public var state: String? { string("state") }

    /// `discounted`, `preOrder`, or `gameReward`.
    public var type: String? {
        ["discounted", "preOrder", "gameReward"].first { json["\($0)Offer"]?.objectValue != nil }
    }

    /// How many regions the offer is configured for.
    public var regionCount: Int { objects("regionalPricingAndAvailabilityConfigs").count }
}

// MARK: - In-app products (older API)

/// A price in the older in-app products API: micros of the currency as a decimal string.
public struct GooglePlayLegacyPrice: Codable, Sendable, Equatable {
    public let priceMicros: String?
    public let currency: String?

    public init(priceMicros: String?, currency: String?) {
        self.priceMicros = priceMicros
        self.currency = currency
    }

    /// The currency and amount, such as `USD 0.99`.
    public var display: String {
        guard let micros = priceMicros.flatMap({ Int64($0) }) else { return "\(currency ?? "?") ?" }
        let money = GooglePlayMoney(
            currencyCode: currency, units: String(micros / 1_000_000), nanos: Int(micros % 1_000_000) * 1_000)
        return money.display
    }
}

/// A managed product in the older `inappproducts` API.
///
/// Google steers new work to ``GooglePlayOneTimeProduct``: products converted to the newer model
/// in the Play Console are managed only through `monetization.onetimeproducts`, and subscriptions
/// are no longer supported here at all. Google can also switch the older API off for an app, after
/// which every `inappproducts` call answers `403` asking to migrate to the new publishing API.
public struct GooglePlayInAppProduct: GooglePlayJSONResource {
    public let json: [String: GooglePlayJSON]

    public init(json: [String: GooglePlayJSON]) {
        self.json = json
    }

    public var packageName: String? { string("packageName") }
    public var sku: String? { string("sku") }
    /// `active` or `inactive`.
    public var status: String? { string("status") }
    /// `managedUser` or (no longer supported) `subscription`.
    public var purchaseType: String? { string("purchaseType") }
    public var defaultLanguage: String? { string("defaultLanguage") }

    public var defaultPrice: GooglePlayLegacyPrice? {
        json["defaultPrice"]?.objectValue.map {
            GooglePlayLegacyPrice(priceMicros: $0["priceMicros"]?.stringValue, currency: $0["currency"]?.stringValue)
        }
    }

    /// How many regions have their own price.
    public var regionalPriceCount: Int { json["prices"]?.objectValue?.count ?? 0 }

    /// Language to title, from the product's listings.
    public var titles: [String: String] {
        (json["listings"]?.objectValue ?? [:]).compactMapValues { $0["title"]?.stringValue }
    }
}

// MARK: - Pricing

/// One region's price from `convertRegionPrices`.
public struct GooglePlayConvertedRegionPrice: Codable, Sendable, Equatable {
    public let regionCode: String?
    /// The converted price, tax inclusive.
    public let price: GooglePlayMoney?
    /// The tax included in ``price``.
    public let taxAmount: GooglePlayMoney?

    public init(regionCode: String? = nil, price: GooglePlayMoney? = nil, taxAmount: GooglePlayMoney? = nil) {
        self.regionCode = regionCode
        self.price = price
        self.taxAmount = taxAmount
    }
}

/// The USD and EUR prices to use for regions Play does not price in their own currency.
public struct GooglePlayConvertedOtherRegionsPrice: Codable, Sendable, Equatable {
    public let usdPrice: GooglePlayMoney?
    public let eurPrice: GooglePlayMoney?

    public init(usdPrice: GooglePlayMoney? = nil, eurPrice: GooglePlayMoney? = nil) {
        self.usdPrice = usdPrice
        self.eurPrice = eurPrice
    }
}

/// A regions version (`RegionsVersion`), such as `2022/02`.
public struct GooglePlayRegionsVersion: Codable, Sendable, Equatable {
    public let version: String?

    public init(version: String?) {
        self.version = version
    }
}

/// The result of `monetization.convertRegionPrices`.
public struct GooglePlayConvertedRegionPrices: Codable, Sendable, Equatable {
    /// Region code to converted price.
    public let convertedRegionPrices: [String: GooglePlayConvertedRegionPrice]?
    public let convertedOtherRegionsPrice: GooglePlayConvertedOtherRegionsPrice?
    /// The regions version the prices were generated for; pass it as `regionsVersion` when
    /// writing these prices.
    public let regionVersion: GooglePlayRegionsVersion?

    public init(
        convertedRegionPrices: [String: GooglePlayConvertedRegionPrice]? = nil,
        convertedOtherRegionsPrice: GooglePlayConvertedOtherRegionsPrice? = nil,
        regionVersion: GooglePlayRegionsVersion? = nil
    ) {
        self.convertedRegionPrices = convertedRegionPrices
        self.convertedOtherRegionsPrice = convertedOtherRegionsPrice
        self.regionVersion = regionVersion
    }
}

// MARK: - Price migration

/// One region of a base plan price migration (`RegionalPriceMigrationConfig`).
public struct GooglePlayRegionalPriceMigration: Codable, Sendable, Equatable {
    /// ISO 3166-1 alpha-2 region code, such as `US`.
    public let regionCode: String
    /// RFC 3339 time: subscribers in every legacy price cohort before it move to the current price.
    public let oldestAllowedPriceVersionTime: String
    /// `PRICE_INCREASE_TYPE_OPT_IN` or `PRICE_INCREASE_TYPE_OPT_OUT`; `nil` leaves Google's default.
    public let priceIncreaseType: String?

    public init(regionCode: String, oldestAllowedPriceVersionTime: String, priceIncreaseType: String? = nil) {
        self.regionCode = regionCode
        self.oldestAllowedPriceVersionTime = oldestAllowedPriceVersionTime
        self.priceIncreaseType = priceIncreaseType
    }

    /// Google's price increase types, without the unspecified placeholder.
    public static let priceIncreaseTypes = ["PRICE_INCREASE_TYPE_OPT_IN", "PRICE_INCREASE_TYPE_OPT_OUT"]
}

/// How many offers each base plan has, keyed `productId/basePlanId`.
public struct GooglePlayOfferCounts: Codable, Sendable, Equatable {
    public let counts: [String: Int]
    /// False when there were more offers than the pages read, so the counts are lower bounds.
    public let complete: Bool

    public init(counts: [String: Int], complete: Bool) {
        self.counts = counts
        self.complete = complete
    }

    /// Offers on one base plan.
    public func count(productId: String, basePlanId: String) -> Int {
        counts["\(productId)/\(basePlanId)"] ?? 0
    }

    /// Offers on every base plan of one subscription.
    public func count(productId: String) -> Int {
        counts.filter { $0.key.hasPrefix("\(productId)/") }.values.reduce(0, +)
    }
}
