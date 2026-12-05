import Foundation

// MARK: - Metric sets

/// A Play Developer Reporting API metric set: one family of Android vitals metrics.
///
/// Each case knows its resource name, the metrics this package asks for by default, the
/// dimensions it can be broken down by, and any dimension the API requires on every query.
/// Every metric set supports `DAILY` aggregation in `America/Los_Angeles`; a few also support
/// `HOURLY`, which this package does not use.
public enum GooglePlayVitalsMetricSet: String, Codable, Sendable, CaseIterable {
    case crashRate
    case anrRate
    case slowStartRate
    /// Available only for apps categorised as games; Google refuses it for any other app.
    case slowRenderingRate
    case excessiveWakeupRate
    case stuckBackgroundWakelockRate
    case lmkRate
    case bitmapMemoryUsage
    case anonRssAndSwapMemoryUsage
    case errorCount

    /// The singleton resource under `apps/{packageName}/`, e.g. `crashRateMetricSet`.
    public var resourceName: String { "\(rawValue)MetricSet" }

    /// The metrics requested when the caller does not name any.
    ///
    /// The rolling 7- and 28-day variants are left out: a daily timeline already shows the trend,
    /// and the variants are derived from the same data.
    public var defaultMetrics: [String] {
        switch self {
        case .crashRate: ["crashRate", "userPerceivedCrashRate", "distinctUsers"]
        case .anrRate: ["anrRate", "userPerceivedAnrRate", "distinctUsers"]
        case .slowStartRate: ["slowStartRate", "distinctUsers"]
        case .slowRenderingRate: ["slowRenderingRate20Fps", "slowRenderingRate30Fps", "distinctUsers"]
        case .excessiveWakeupRate: ["excessiveWakeupRate", "distinctUsers"]
        case .stuckBackgroundWakelockRate: ["stuckBgWakelockRate", "distinctUsers"]
        case .lmkRate: ["userPerceivedLmkRate", "distinctUsers"]
        case .bitmapMemoryUsage:
            ["bitmapMemoryUsageP50", "bitmapMemoryUsageP90", "bitmapMemoryUsageP99", "distinctUsers"]
        case .anonRssAndSwapMemoryUsage:
            [
                "anonRssAndSwapMemoryUsageP50", "anonRssAndSwapMemoryUsageP90", "anonRssAndSwapMemoryUsageP99",
                "distinctUsers",
            ]
        case .errorCount: ["errorReportCount", "distinctUsers"]
        }
    }

    /// Dimensions the API rejects a query without. They are always added to the request.
    public var requiredDimensions: [String] {
        switch self {
        case .slowStartRate: ["startType"]
        case .errorCount: ["reportType"]
        default: []
        }
    }

    /// Dimensions a query on this metric set may break down by.
    public var supportedDimensions: [String] {
        switch self {
        case .errorCount:
            ["apiLevel", "versionCode", "deviceModel", "deviceType", "reportType", "issueId"]
                + Self.hardwareDimensions
        case .bitmapMemoryUsage, .anonRssAndSwapMemoryUsage:
            Self.commonDimensions + Self.hardwareDimensions + ["processName", "appState"]
        case .slowStartRate:
            Self.commonDimensions + Self.hardwareDimensions + ["startType"]
        default:
            Self.commonDimensions + Self.hardwareDimensions
        }
    }

    /// Every dimension any metric set supports, for advertising a schema `enum`.
    public static var allDimensions: [String] {
        var seen: Set<String> = []
        return allCases.flatMap(\.supportedDimensions).filter { seen.insert($0).inserted }
    }

    private static let commonDimensions = [
        "apiLevel", "versionCode", "deviceModel", "deviceBrand", "deviceType", "countryCode",
    ]

    private static let hardwareDimensions = [
        "deviceRamBucket", "deviceSocMake", "deviceSocModel", "deviceCpuMake", "deviceCpuModel",
        "deviceGpuMake", "deviceGpuModel", "deviceGpuVersion", "deviceVulkanVersion", "deviceGlEsVersion",
        "deviceScreenSize", "deviceScreenDpi",
    ]
}

// MARK: - Shared value types

/// `google.type.DateTime`: a civil date and time, optionally in a named time zone.
///
/// Daily vitals timelines use only `year`, `month`, `day`, and `timeZone`; the hour and smaller
/// fields must be left unset for them.
public struct GooglePlayDateTime: Codable, Sendable, Equatable {
    public var year: Int?
    public var month: Int?
    public var day: Int?
    public var hours: Int?
    public var minutes: Int?
    public var seconds: Int?
    public var nanos: Int?
    public var timeZone: GooglePlayTimeZone?
    public var utcOffset: String?

    public init(
        year: Int? = nil, month: Int? = nil, day: Int? = nil, hours: Int? = nil, minutes: Int? = nil,
        seconds: Int? = nil, nanos: Int? = nil, timeZone: GooglePlayTimeZone? = nil, utcOffset: String? = nil
    ) {
        self.year = year
        self.month = month
        self.day = day
        self.hours = hours
        self.minutes = minutes
        self.seconds = seconds
        self.nanos = nanos
        self.timeZone = timeZone
        self.utcOffset = utcOffset
    }

    /// The calendar date part, when year, month, and day are all present.
    public var date: GooglePlayCivilDate? {
        guard let year, let month, let day else { return nil }
        return GooglePlayCivilDate(year: year, month: month, day: day)
    }
}

/// `google.type.TimeZone`: an IANA time zone.
public struct GooglePlayTimeZone: Codable, Sendable, Equatable {
    public var id: String?
    public var version: String?

    public init(id: String?, version: String? = nil) {
        self.id = id
        self.version = version
    }
}

/// A calendar date with no time or zone, used to do day arithmetic on vitals timelines.
public struct GooglePlayCivilDate: Codable, Sendable, Equatable, Comparable, CustomStringConvertible {
    public let year: Int
    public let month: Int
    public let day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// The date `days` later (or earlier, when negative), by the Gregorian calendar.
    public func adding(days: Int) -> GooglePlayCivilDate {
        let calendar = Self.calendar
        let components = DateComponents(year: year, month: month, day: day)
        guard let base = calendar.date(from: components),
            let shifted = calendar.date(byAdding: .day, value: days, to: base)
        else { return self }
        let result = calendar.dateComponents([.year, .month, .day], from: shifted)
        return GooglePlayCivilDate(year: result.year ?? year, month: result.month ?? month, day: result.day ?? day)
    }

    /// Today's date as observed in `timeZone`.
    public static func today(in timeZone: TimeZone, now: Date = Date()) -> GooglePlayCivilDate {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: now)
        return GooglePlayCivilDate(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1)
    }

    /// This date as a daily-aligned `DateTime` in `timeZoneID`.
    public func dateTime(timeZoneID: String) -> GooglePlayDateTime {
        GooglePlayDateTime(year: year, month: month, day: day, timeZone: GooglePlayTimeZone(id: timeZoneID))
    }

    /// `yyyy-MM-dd`.
    public var description: String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func < (lhs: GooglePlayCivilDate, rhs: GooglePlayCivilDate) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? calendar.timeZone
        return calendar
    }()
}

/// `google.type.Decimal`: a decimal number carried as a string to keep its precision.
public struct GooglePlayDecimal: Codable, Sendable, Equatable {
    public var value: String?

    public init(value: String?) {
        self.value = value
    }

    /// The value as a `Double`. An empty string reads as `0`, as the type's definition says.
    public var doubleValue: Double? {
        guard let value else { return nil }
        if value.isEmpty { return 0 }
        return Double(value)
    }
}

// MARK: - Metric set queries

/// The description of a metric set, as `GET apps/{app}/{metricSet}` returns it.
public struct GooglePlayVitalsMetricSetInfo: Codable, Sendable, Equatable {
    public var name: String?
    public var freshnessInfo: GooglePlayFreshnessInfo?

    public init(name: String? = nil, freshnessInfo: GooglePlayFreshnessInfo? = nil) {
        self.name = name
        self.freshnessInfo = freshnessInfo
    }

    /// The latest end time Google has data for at `aggregationPeriod`, exclusive.
    public func latestEndTime(aggregationPeriod: String = "DAILY") -> GooglePlayDateTime? {
        freshnessInfo?.freshnesses?.first { $0.aggregationPeriod == aggregationPeriod }?.latestEndTime
    }
}

/// How far each aggregation period of a metric set has been computed.
public struct GooglePlayFreshnessInfo: Codable, Sendable, Equatable {
    public var freshnesses: [Freshness]?

    public init(freshnesses: [Freshness]?) {
        self.freshnesses = freshnesses
    }

    public struct Freshness: Codable, Sendable, Equatable {
        public var aggregationPeriod: String?
        /// Exclusive: a `DAILY` value of 2021-06-24 means data through 2021-06-23.
        public var latestEndTime: GooglePlayDateTime?

        public init(aggregationPeriod: String?, latestEndTime: GooglePlayDateTime?) {
            self.aggregationPeriod = aggregationPeriod
            self.latestEndTime = latestEndTime
        }
    }
}

/// The aggregation and range of a timeline. `startTime` is inclusive and `endTime` exclusive.
public struct GooglePlayTimelineSpec: Codable, Sendable, Equatable {
    public var aggregationPeriod: String?
    public var startTime: GooglePlayDateTime?
    public var endTime: GooglePlayDateTime?

    public init(aggregationPeriod: String?, startTime: GooglePlayDateTime?, endTime: GooglePlayDateTime?) {
        self.aggregationPeriod = aggregationPeriod
        self.startTime = startTime
        self.endTime = endTime
    }
}

/// The body of a metric set `:query` request.
public struct GooglePlayVitalsQuery: Codable, Sendable, Equatable {
    public var timelineSpec: GooglePlayTimelineSpec?
    public var dimensions: [String]?
    public var metrics: [String]?
    /// An AIP-160 filter on dimension equality, e.g. `versionCode = 123`.
    public var filter: String?
    public var pageSize: Int?
    public var pageToken: String?
    /// `OS_PUBLIC` (Google's default), `APP_TESTERS`, or `OS_BETA`.
    public var userCohort: String?

    public init(
        timelineSpec: GooglePlayTimelineSpec?, dimensions: [String]? = nil, metrics: [String]? = nil,
        filter: String? = nil, pageSize: Int? = nil, pageToken: String? = nil, userCohort: String? = nil
    ) {
        self.timelineSpec = timelineSpec
        self.dimensions = dimensions
        self.metrics = metrics
        self.filter = filter
        self.pageSize = pageSize
        self.pageToken = pageToken
        self.userCohort = userCohort
    }
}

/// One page of a metric set `:query` response.
public struct GooglePlayVitalsQueryResponse: Codable, Sendable, Equatable {
    public var rows: [GooglePlayMetricsRow]?
    public var nextPageToken: String?

    public init(rows: [GooglePlayMetricsRow]?, nextPageToken: String? = nil) {
        self.rows = rows
        self.nextPageToken = nextPageToken
    }
}

/// One row of a vitals timeline: a period, its dimension values, and its metric values.
public struct GooglePlayMetricsRow: Codable, Sendable, Equatable {
    public var aggregationPeriod: String?
    public var startTime: GooglePlayDateTime?
    public var dimensions: [GooglePlayDimensionValue]?
    public var metrics: [GooglePlayMetricValue]?

    public init(
        aggregationPeriod: String? = nil, startTime: GooglePlayDateTime? = nil,
        dimensions: [GooglePlayDimensionValue]? = nil, metrics: [GooglePlayMetricValue]? = nil
    ) {
        self.aggregationPeriod = aggregationPeriod
        self.startTime = startTime
        self.dimensions = dimensions
        self.metrics = metrics
    }

    /// The value of `metric` in this row, if present and numeric.
    public func value(of metric: String) -> Double? {
        metrics?.first { $0.metric == metric }?.decimalValue?.doubleValue
    }
}

/// The value of one dimension in a row.
public struct GooglePlayDimensionValue: Codable, Sendable, Equatable {
    public var dimension: String?
    public var stringValue: String?
    public var int64Value: String?
    /// A human-friendly English label, e.g. `Spain` for `ES`. Not stable; do not key on it.
    public var valueLabel: String?

    public init(dimension: String?, stringValue: String? = nil, int64Value: String? = nil, valueLabel: String? = nil) {
        self.dimension = dimension
        self.stringValue = stringValue
        self.int64Value = int64Value
        self.valueLabel = valueLabel
    }

    /// The value, whichever type the API used for it.
    public var value: String? { stringValue ?? int64Value }
}

/// The value of one metric, with its confidence interval when the API supplies one.
public struct GooglePlayMetricValue: Codable, Sendable, Equatable {
    public var metric: String?
    public var decimalValue: GooglePlayDecimal?
    public var decimalValueConfidenceInterval: ConfidenceInterval?

    public init(
        metric: String?, decimalValue: GooglePlayDecimal?, decimalValueConfidenceInterval: ConfidenceInterval? = nil
    ) {
        self.metric = metric
        self.decimalValue = decimalValue
        self.decimalValueConfidenceInterval = decimalValueConfidenceInterval
    }

    public struct ConfidenceInterval: Codable, Sendable, Equatable {
        public var lowerBound: GooglePlayDecimal?
        public var upperBound: GooglePlayDecimal?

        public init(lowerBound: GooglePlayDecimal?, upperBound: GooglePlayDecimal?) {
            self.lowerBound = lowerBound
            self.upperBound = upperBound
        }
    }
}

/// A daily vitals timeline fetched within the range Google has data for.
public struct GooglePlayVitalsTimeline: Codable, Sendable, Equatable {
    public let metricSet: GooglePlayVitalsMetricSet
    /// The first day covered, inclusive.
    public let startDate: GooglePlayCivilDate
    /// The last day covered, inclusive.
    public let endDate: GooglePlayCivilDate
    /// The zone the days are measured in; always `America/Los_Angeles` for daily vitals.
    public let timeZone: String
    /// False when the metric set reported no `DAILY` freshness, so the range ends yesterday
    /// (in ``timeZone``) on the assumption that today is not ready.
    public let freshnessKnown: Bool
    public let metrics: [String]
    public let dimensions: [String]
    public let filter: String?
    public let rows: [GooglePlayMetricsRow]
    /// True when more rows existed than were fetched.
    public let truncated: Bool

    public init(
        metricSet: GooglePlayVitalsMetricSet, startDate: GooglePlayCivilDate, endDate: GooglePlayCivilDate,
        timeZone: String, freshnessKnown: Bool, metrics: [String], dimensions: [String], filter: String?,
        rows: [GooglePlayMetricsRow], truncated: Bool
    ) {
        self.metricSet = metricSet
        self.startDate = startDate
        self.endDate = endDate
        self.timeZone = timeZone
        self.freshnessKnown = freshnessKnown
        self.metrics = metrics
        self.dimensions = dimensions
        self.filter = filter
        self.rows = rows
        self.truncated = truncated
    }
}

/// Crash and ANR timelines over the same window, for a rollout go/no-go check.
public struct GooglePlayVitalsOverview: Codable, Sendable, Equatable {
    public let crashRate: GooglePlayVitalsTimeline
    public let anrRate: GooglePlayVitalsTimeline

    public init(crashRate: GooglePlayVitalsTimeline, anrRate: GooglePlayVitalsTimeline) {
        self.crashRate = crashRate
        self.anrRate = anrRate
    }
}

// MARK: - Errors

/// The type of an error issue or report.
public enum GooglePlayErrorType: String, Codable, Sendable, CaseIterable {
    case crash = "CRASH"
    case applicationNotResponding = "APPLICATION_NOT_RESPONDING"
    case nonFatal = "NON_FATAL"
    case unspecified = "ERROR_TYPE_UNSPECIFIED"

    /// The value `errorIssueType` takes in a search filter, which spells ANR differently from
    /// the resource's own `type` field.
    public var filterValue: String {
        switch self {
        case .crash: "CRASH"
        case .applicationNotResponding: "ANR"
        case .nonFatal: "NON_FATAL"
        case .unspecified: "ERROR_TYPE_UNSPECIFIED"
        }
    }
}

/// An app version as the Reporting API describes it.
public struct GooglePlayReportingAppVersion: Codable, Sendable, Equatable {
    public var versionCode: String?

    public init(versionCode: String?) {
        self.versionCode = versionCode
    }
}

/// An Android version as the Reporting API describes it.
public struct GooglePlayReportingOsVersion: Codable, Sendable, Equatable {
    public var apiLevel: String?

    public init(apiLevel: String?) {
        self.apiLevel = apiLevel
    }
}

/// A cluster of error reports likely to share a root cause.
public struct GooglePlayErrorIssue: Codable, Sendable, Equatable {
    /// `apps/{packageName}/errorIssues/{issue}`.
    public var name: String?
    /// The raw type, e.g. `CRASH` or `APPLICATION_NOT_RESPONDING`. Kept as text so a new type
    /// Google adds does not fail decoding.
    public var type: String?
    public var cause: String?
    public var location: String?
    public var errorReportCount: String?
    public var distinctUsers: String?
    public var distinctUsersPercent: GooglePlayDecimal?
    public var firstAppVersion: GooglePlayReportingAppVersion?
    public var lastAppVersion: GooglePlayReportingAppVersion?
    public var firstOsVersion: GooglePlayReportingOsVersion?
    public var lastOsVersion: GooglePlayReportingOsVersion?
    public var lastErrorReportTime: String?
    public var issueUri: String?
    public var sampleErrorReports: [String]?
    public var annotations: [Annotation]?

    public init(name: String?, type: String? = nil) {
        self.name = name
        self.type = type
    }

    /// The issue id: the last segment of ``name``, which is what report filters take.
    public var issueID: String? {
        name?.split(separator: "/").last.map(String.init)
    }

    public struct Annotation: Codable, Sendable, Equatable {
        public var category: String?
        public var title: String?
        public var body: String?

        public init(category: String?, title: String?, body: String?) {
            self.category = category
            self.title = title
            self.body = body
        }
    }
}

/// One page of `errorIssues:search`.
public struct GooglePlayErrorIssuesResponse: Codable, Sendable, Equatable {
    public var errorIssues: [GooglePlayErrorIssue]?
    public var nextPageToken: String?

    public init(errorIssues: [GooglePlayErrorIssue]?, nextPageToken: String? = nil) {
        self.errorIssues = errorIssues
        self.nextPageToken = nextPageToken
    }
}

/// One deduplicated error report, with the platform's text (stack trace) for it.
public struct GooglePlayErrorReport: Codable, Sendable, Equatable {
    /// `apps/{packageName}/errorReports/{report}`.
    public var name: String?
    public var type: String?
    /// The issue this report belongs to.
    public var issue: String?
    /// The sanitized report the platform produced, usually a stack trace.
    public var reportText: String?
    public var eventTime: String?
    public var appVersion: GooglePlayReportingAppVersion?
    public var osVersion: GooglePlayReportingOsVersion?
    public var deviceModel: DeviceModel?
    public var vcsInformation: String?

    public init(name: String?, reportText: String? = nil) {
        self.name = name
        self.reportText = reportText
    }

    public struct DeviceModel: Codable, Sendable, Equatable {
        public var marketingName: String?
        public var deviceUri: String?
        public var deviceId: DeviceID?

        public init(marketingName: String?, deviceUri: String? = nil, deviceId: DeviceID? = nil) {
            self.marketingName = marketingName
            self.deviceUri = deviceUri
            self.deviceId = deviceId
        }
    }

    public struct DeviceID: Codable, Sendable, Equatable {
        public var buildBrand: String?
        public var buildDevice: String?

        public init(buildBrand: String?, buildDevice: String?) {
            self.buildBrand = buildBrand
            self.buildDevice = buildDevice
        }
    }
}

/// One page of `errorReports:search`.
public struct GooglePlayErrorReportsResponse: Codable, Sendable, Equatable {
    public var errorReports: [GooglePlayErrorReport]?
    public var nextPageToken: String?

    public init(errorReports: [GooglePlayErrorReport]?, nextPageToken: String? = nil) {
        self.errorReports = errorReports
        self.nextPageToken = nextPageToken
    }
}

// MARK: - Anomalies

/// A stretch of a vitals timeline Google's anomaly detection flagged as unexpectedly worse.
public struct GooglePlayVitalsAnomaly: Codable, Sendable, Equatable {
    public var name: String?
    /// The metric set resource the anomaly was found in, e.g. `apps/com.example.app/crashRateMetricSet`.
    public var metricSet: String?
    public var metric: GooglePlayMetricValue?
    public var dimensions: [GooglePlayDimensionValue]?
    public var timelineSpec: GooglePlayTimelineSpec?

    public init(name: String?, metricSet: String? = nil, metric: GooglePlayMetricValue? = nil) {
        self.name = name
        self.metricSet = metricSet
        self.metric = metric
    }
}

/// One page of `anomalies.list`.
public struct GooglePlayAnomaliesResponse: Codable, Sendable, Equatable {
    public var anomalies: [GooglePlayVitalsAnomaly]?
    public var nextPageToken: String?

    public init(anomalies: [GooglePlayVitalsAnomaly]?, nextPageToken: String? = nil) {
        self.anomalies = anomalies
        self.nextPageToken = nextPageToken
    }
}

// MARK: - Hourly intervals

/// An hour-aligned UTC interval, as the error search methods take it. `end` is exclusive.
public struct GooglePlayHourInterval: Sendable, Equatable {
    public let start: Date
    public let end: Date

    public init(start: Date, end: Date) {
        self.start = start
        self.end = end
    }

    /// The `days` whole days that end at the start of the current UTC hour.
    public static func lastDays(_ days: Int, now: Date = Date()) -> GooglePlayHourInterval {
        let hourStart = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 3600).rounded(.down) * 3600)
        return GooglePlayHourInterval(start: hourStart.addingTimeInterval(-Double(days) * 86_400), end: hourStart)
    }

    /// The flattened `interval.startTime.*` / `interval.endTime.*` query items, in UTC.
    public var queryItems: [URLQueryItem] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? calendar.timeZone
        var items: [URLQueryItem] = []
        for (label, date) in [("startTime", start), ("endTime", end)] {
            let parts = calendar.dateComponents([.year, .month, .day, .hour], from: date)
            items += [
                URLQueryItem(name: "interval.\(label).year", value: "\(parts.year ?? 1970)"),
                URLQueryItem(name: "interval.\(label).month", value: "\(parts.month ?? 1)"),
                URLQueryItem(name: "interval.\(label).day", value: "\(parts.day ?? 1)"),
                URLQueryItem(name: "interval.\(label).hours", value: "\(parts.hour ?? 0)"),
                URLQueryItem(name: "interval.\(label).timeZone.id", value: "UTC"),
            ]
        }
        return items
    }
}
