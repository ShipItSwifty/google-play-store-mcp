import Foundation
import GoogleAuthKit
import Logging

/// Read access to the Google Play Developer Reporting API (v1beta1): Android vitals metric
/// sets, error issues and reports, and anomalies.
///
/// Reached through ``GooglePlayClient/reporting``, so it shares that client's `URLSession`,
/// retry policy, and error mapping, and keeps its own `playdeveloperreporting`-scoped token
/// cache for the client's lifetime. It is a lightweight view: creating one costs nothing.
///
/// ## Setup the API needs
/// The Reporting API is a separate API from the Play Developer API. The service account's Google
/// Cloud project must have the **Google Play Developer Reporting API** enabled, and the account
/// needs the Play Console permission Google's reference calls *View app information
/// (read-only)* for the app. A `403` is reported with that guidance attached.
///
/// ## Freshness
/// Vitals are computed with a delay, and querying past the latest computed day fails. The
/// timeline methods first read the metric set's `freshnessInfo` and end the range there.
///
/// ## Retries
/// Metric set queries are `POST …:query`. They only read, but this package never retries a
/// `POST`, so a transient failure of a query is reported rather than repeated. `GET` requests
/// (freshness, error search, anomalies) are retried as usual.
public struct GooglePlayReportingClient: Sendable {

    /// The time zone every daily vitals timeline is measured in. The API supports no other for
    /// `DAILY` aggregation.
    public static let dailyTimeZone = "America/Los_Angeles"

    /// The most rows one `:query` page may return.
    public static let maxPageSize = 10_000

    /// The most days a timeline method reads.
    public static let maxDays = 90

    let client: GooglePlayClient
    private let logger = Logger(label: "GooglePlayKit.Reporting")

    init(client: GooglePlayClient) {
        self.client = client
    }

    // MARK: - Metric sets

    /// Describes a metric set, including how far each aggregation period has been computed.
    public func metricSetInfo(
        _ metricSet: GooglePlayVitalsMetricSet,
        packageName: String
    ) async throws -> GooglePlayVitalsMetricSetInfo {
        try await client.get("/apps/\(packageName)/\(metricSet.resourceName)", api: .reporting)
    }

    /// Fetches one page of a metric set query. Never retried; see the type's discussion.
    public func queryPage(
        _ metricSet: GooglePlayVitalsMetricSet,
        packageName: String,
        query: GooglePlayVitalsQuery
    ) async throws -> GooglePlayVitalsQueryResponse {
        try await client.post(
            "/apps/\(packageName)/\(metricSet.resourceName):query", body: query, api: .reporting)
    }

    /// Runs a metric set query, following page tokens until `maxRows` rows are collected.
    ///
    /// - Returns: The rows, and whether more were available than `maxRows`.
    public func queryRows(
        _ metricSet: GooglePlayVitalsMetricSet,
        packageName: String,
        query: GooglePlayVitalsQuery,
        maxRows: Int = 10_000
    ) async throws -> (rows: [GooglePlayMetricsRow], truncated: Bool) {
        var rows: [GooglePlayMetricsRow] = []
        var request = query
        var seenTokens: Set<String> = []
        while true {
            request.pageSize = max(1, min(maxRows - rows.count, Self.maxPageSize))
            let page = try await queryPage(metricSet, packageName: packageName, query: request)
            rows += page.rows ?? []
            guard let token = page.nextPageToken, !token.isEmpty else { return (rows, false) }
            if rows.count >= maxRows { return (Array(rows.prefix(maxRows)), true) }
            if (page.rows ?? []).isEmpty || !seenTokens.insert(token).inserted { return (rows, false) }
            request.pageToken = token
        }
    }

    /// The last `days` days a metric set has daily data for.
    ///
    /// The range ends at the metric set's `DAILY` freshness, so a call never asks for a day Google
    /// has not computed yet. When the metric set reports no `DAILY` freshness, the range ends
    /// yesterday in ``dailyTimeZone`` and `freshnessKnown` is false.
    public func latestDailyRange(
        _ metricSet: GooglePlayVitalsMetricSet,
        packageName: String,
        days: Int,
        now: Date = Date()
    ) async throws -> (start: GooglePlayCivilDate, endExclusive: GooglePlayCivilDate, freshnessKnown: Bool) {
        try Self.validateDays(days)
        let info = try await metricSetInfo(metricSet, packageName: packageName)
        let endExclusive: GooglePlayCivilDate
        let freshnessKnown: Bool
        if let latest = info.latestEndTime()?.date {
            endExclusive = latest
            freshnessKnown = true
        } else {
            let zone = TimeZone(identifier: Self.dailyTimeZone) ?? .current
            endExclusive = GooglePlayCivilDate.today(in: zone, now: now)
            freshnessKnown = false
            logger.info("\(metricSet.resourceName) reported no DAILY freshness; ending the range yesterday")
        }
        return (endExclusive.adding(days: -days), endExclusive, freshnessKnown)
    }

    /// A daily timeline over the last `days` days Google has data for.
    ///
    /// - Parameters:
    ///   - metricSet: The metric set to query.
    ///   - packageName: The app's package name.
    ///   - days: How many days, ending at the latest computed day (1 through ``maxDays``).
    ///   - metrics: The metrics to fetch; the metric set's ``GooglePlayVitalsMetricSet/defaultMetrics`` when `nil`.
    ///   - dimensions: Dimensions to break down by. The metric set's required dimensions are added.
    ///   - versionCode: When set, only data from this app version code.
    ///   - maxRows: The most rows to fetch across pages.
    public func dailyTimeline(
        _ metricSet: GooglePlayVitalsMetricSet,
        packageName: String,
        days: Int = 7,
        metrics: [String]? = nil,
        dimensions: [String] = [],
        versionCode: Int? = nil,
        maxRows: Int = 10_000
    ) async throws -> GooglePlayVitalsTimeline {
        let unsupported = dimensions.filter { !metricSet.supportedDimensions.contains($0) }
        guard unsupported.isEmpty else {
            throw GoogleAPIError.invalidConfiguration(
                reason: """
                    Google Play vitals: \(metricSet.rawValue) cannot be broken down by \
                    \(unsupported.joined(separator: ", ")). Supported: \
                    \(metricSet.supportedDimensions.joined(separator: ", ")).
                    """
            )
        }
        let range = try await latestDailyRange(metricSet, packageName: packageName, days: days)
        var allDimensions = metricSet.requiredDimensions
        for dimension in dimensions where !allDimensions.contains(dimension) {
            allDimensions.append(dimension)
        }
        let requested = metrics ?? metricSet.defaultMetrics
        let filter = versionCode.map { "versionCode = \($0)" }
        let query = GooglePlayVitalsQuery(
            timelineSpec: GooglePlayTimelineSpec(
                aggregationPeriod: "DAILY",
                startTime: range.start.dateTime(timeZoneID: Self.dailyTimeZone),
                endTime: range.endExclusive.dateTime(timeZoneID: Self.dailyTimeZone)),
            dimensions: allDimensions.isEmpty ? nil : allDimensions,
            metrics: requested,
            filter: filter)

        logger.info("Querying \(metricSet.resourceName) for \(packageName) from \(range.start) for \(days) days")
        let result: (rows: [GooglePlayMetricsRow], truncated: Bool)
        do {
            result = try await queryRows(metricSet, packageName: packageName, query: query, maxRows: maxRows)
        } catch {
            logger.error("Query of \(metricSet.resourceName) for \(packageName) failed: \(error.localizedDescription)")
            throw error
        }
        logger.info("\(metricSet.resourceName) for \(packageName) returned \(result.rows.count) rows")
        return GooglePlayVitalsTimeline(
            metricSet: metricSet,
            startDate: range.start,
            endDate: range.endExclusive.adding(days: -1),
            timeZone: Self.dailyTimeZone,
            freshnessKnown: range.freshnessKnown,
            metrics: requested,
            dimensions: allDimensions,
            filter: filter,
            rows: result.rows,
            truncated: result.truncated)
    }

    /// Crash rate and ANR rate (with their user-perceived variants) over the last `days` days,
    /// fetched concurrently, each ending at its own latest computed day.
    public func vitalsOverview(
        packageName: String,
        days: Int = 7,
        versionCode: Int? = nil
    ) async throws -> GooglePlayVitalsOverview {
        async let crash = dailyTimeline(.crashRate, packageName: packageName, days: days, versionCode: versionCode)
        async let anr = dailyTimeline(.anrRate, packageName: packageName, days: days, versionCode: versionCode)
        return GooglePlayVitalsOverview(crashRate: try await crash, anrRate: try await anr)
    }

    // MARK: - Errors

    /// Searches error issues (crash and ANR clusters). One page.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name.
    ///   - interval: Hour-aligned UTC interval. Google defaults to the last 24 hours when `nil`.
    ///   - filter: An AIP-160 filter, e.g. `errorIssueType = CRASH AND versionCode = 123`.
    ///   - orderBy: `errorReportCount desc` or `distinctUsers desc` (or `asc`).
    ///   - pageSize: At most 1000; Google returns 50 when `nil`.
    ///   - pageToken: A token from a previous page, with every other argument unchanged.
    public func searchErrorIssues(
        packageName: String,
        interval: GooglePlayHourInterval? = nil,
        filter: String? = nil,
        orderBy: String? = nil,
        pageSize: Int? = nil,
        pageToken: String? = nil
    ) async throws -> GooglePlayErrorIssuesResponse {
        var items = interval?.queryItems ?? []
        if let filter { items.append(URLQueryItem(name: "filter", value: filter)) }
        if let orderBy { items.append(URLQueryItem(name: "orderBy", value: orderBy)) }
        if let pageSize { items.append(URLQueryItem(name: "pageSize", value: "\(pageSize)")) }
        if let pageToken { items.append(URLQueryItem(name: "pageToken", value: pageToken)) }
        logger.info("Searching error issues for \(packageName)")
        return try await client.get(
            "/apps/\(packageName)/errorIssues:search\(Self.queryString(items))", api: .reporting)
    }

    /// Searches individual error reports. One page.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name.
    ///   - interval: Hour-aligned UTC interval. Google defaults to the last 24 hours when `nil`.
    ///   - filter: An AIP-160 filter, e.g. `errorIssueId = 1234`.
    ///   - pageSize: At most 100; Google returns 50 when `nil`.
    ///   - pageToken: A token from a previous page, with every other argument unchanged.
    public func searchErrorReports(
        packageName: String,
        interval: GooglePlayHourInterval? = nil,
        filter: String? = nil,
        pageSize: Int? = nil,
        pageToken: String? = nil
    ) async throws -> GooglePlayErrorReportsResponse {
        var items = interval?.queryItems ?? []
        if let filter { items.append(URLQueryItem(name: "filter", value: filter)) }
        if let pageSize { items.append(URLQueryItem(name: "pageSize", value: "\(pageSize)")) }
        if let pageToken { items.append(URLQueryItem(name: "pageToken", value: pageToken)) }
        logger.info("Searching error reports for \(packageName)")
        return try await client.get(
            "/apps/\(packageName)/errorReports:search\(Self.queryString(items))", api: .reporting)
    }

    // MARK: - Anomalies

    /// Lists anomalies Google detected in any of the app's metric sets. One page.
    ///
    /// - Parameters:
    ///   - packageName: The app's package name.
    ///   - filter: e.g. `activeBetween("2021-04-21T11:30:00Z", UNBOUNDED)`.
    ///   - pageSize: At most 100; Google returns 10 when `nil`.
    ///   - pageToken: A token from a previous page, with every other argument unchanged.
    public func listAnomalies(
        packageName: String,
        filter: String? = nil,
        pageSize: Int? = nil,
        pageToken: String? = nil
    ) async throws -> GooglePlayAnomaliesResponse {
        var items: [URLQueryItem] = []
        if let filter { items.append(URLQueryItem(name: "filter", value: filter)) }
        if let pageSize { items.append(URLQueryItem(name: "pageSize", value: "\(pageSize)")) }
        if let pageToken { items.append(URLQueryItem(name: "pageToken", value: pageToken)) }
        logger.info("Listing vitals anomalies for \(packageName)")
        return try await client.get("/apps/\(packageName)/anomalies\(Self.queryString(items))", api: .reporting)
    }

    // MARK: - Helpers

    static func validateDays(_ days: Int) throws {
        guard (1...maxDays).contains(days) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Google Play vitals: days must be between 1 and \(maxDays), got \(days).")
        }
    }

    /// `?name=value&…` with every value percent-encoded, including the `&`, `=`, and `+` that
    /// would otherwise split a filter expression or read as a space.
    static func queryString(_ items: [URLQueryItem]) -> String {
        guard !items.isEmpty else { return "" }
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?/"))
        let pairs = items.map { item in
            let name = item.name.addingPercentEncoding(withAllowedCharacters: allowed) ?? item.name
            let value = item.value ?? ""
            return "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }
        return "?" + pairs.joined(separator: "&")
    }
}

extension GooglePlayClient {
    /// The Play Developer Reporting API (Android vitals), sharing this client's session, retry
    /// policy, and error mapping, and authorized with the `playdeveloperreporting` scope.
    public var reporting: GooglePlayReportingClient {
        GooglePlayReportingClient(client: self)
    }
}
