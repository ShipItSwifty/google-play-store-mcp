import GooglePlayKit
import GooglePlayMCPSDK

extension CallTool.Result {
    /// A result carrying readable text for the model and the same data as `structuredContent`.
    ///
    /// The text stays the primary content: it is compact, and it is what hosts without
    /// structured-output support show. `structuredContent` gives hosts and scripts that do
    /// support it exact values (full version-code lists, fractions as numbers) with no text to
    /// parse.
    static func rendered<Output: Codable>(_ text: String, structured output: Output) throws -> Self {
        try Self(content: [.plainText(text)], structuredContent: output)
    }
}

/// The `structuredContent` payloads returned by each tool.
///
/// MCP requires structured content to be a JSON object, so list results are wrapped in an object
/// keyed by what they hold, alongside the package they describe.
enum ToolOutput {
    struct Overview: Codable {
        let packageName: String
        let tracks: [GooglePlayTrack]
        let bundles: [GooglePlayBundle]
        let apks: [GooglePlayApk]
    }

    struct Tracks: Codable {
        let packageName: String
        let tracks: [GooglePlayTrack]
    }

    struct Bundles: Codable {
        let packageName: String
        let bundles: [GooglePlayBundle]
    }

    struct Apks: Codable {
        let packageName: String
        let apks: [GooglePlayApk]
    }

    struct Reviews: Codable {
        let packageName: String
        let reviews: [GooglePlayReview]
    }

    struct Validation: Codable {
        let packageName: String
        let editId: String
        let valid: Bool
    }

    struct Release: Codable {
        let packageName: String
        let track: String
        let versionCode: Int
        let status: GooglePlayReleaseStatus
        let userFraction: Double?
    }

    /// The track as Play returned it after a committed rollout change.
    struct Rollout: Codable {
        let packageName: String
        let track: GooglePlayTrack
    }

    struct Reply: Codable {
        let packageName: String
        let reviewId: String
        let replyText: String?
        let lastEdited: GooglePlayTimestamp?
    }

    struct DataSafetyUpload: Codable {
        let packageName: String
        let uploaded: Bool
        /// Always false: the Play API cannot read a Data safety declaration back.
        let verifiable: Bool
        /// Which argument the CSV came from: `csvPath` or `safetyLabelsCSV`.
        var source: String? = nil
        /// The size of the CSV sent, in bytes.
        var byteCount: Int? = nil
    }

    // MARK: - Store presence

    struct StoreListing: Codable {
        let packageName: String
        /// The language the read was narrowed to, if any.
        let language: String?
        let details: GooglePlayAppDetails
        /// Every listing read, with full text.
        let listings: [GooglePlayListing]
        /// Language to image type to image count; absent when images were not counted.
        let imageCounts: [String: [String: Int]]?
    }

    struct ImageSet: Codable {
        let imageType: String
        let images: [GooglePlayImage]
    }

    struct Images: Codable {
        let packageName: String
        let language: String
        let imageSets: [ImageSet]
    }

    struct TrackAudience: Codable {
        let packageName: String
        let track: String
        let testers: GooglePlayTesters?
        let countryAvailability: GooglePlayTrackCountryAvailability?
        /// Part (`testers` or `countryAvailability`) to Play's reason for refusing it.
        let unavailable: [String: String]?
    }

    struct ListingsUpdate: Codable {
        let packageName: String
        /// The committed edit.
        let editId: String
        let changes: [GooglePlayListingChange]
    }

    struct ListingsDeletion: Codable {
        let packageName: String
        let editId: String
        let allLanguages: Bool
        let deletedLanguages: [String]
        /// Languages whose delete (with `allLanguages`, the one delete of every listing) a retry
        /// after a transient error answered with 404: deleted by the first attempt, or never there.
        /// Absent when every delete was confirmed.
        var notFoundOnRetry: [String]? = nil
    }

    struct AppDetailsUpdate: Codable {
        let packageName: String
        let editId: String
        /// The details as Play returned them after the change.
        let details: GooglePlayAppDetails
    }

    struct ImagesUpload: Codable {
        let packageName: String
        let editId: String
        let language: String
        let imageType: String
        /// Images removed first because of `replaceExisting`.
        let deleted: [GooglePlayImage]
        let uploaded: [GooglePlayUploadedImage]
    }

    struct ImagesDeletion: Codable {
        let packageName: String
        let editId: String
        let language: String
        let imageType: String
        let allImages: Bool
        let deletedImageIds: [String]
        /// What Play reported removing, for a delete-all.
        let deleted: [GooglePlayImage]?
        /// Image ids whose delete a retry after a transient error answered with 404: deleted by the
        /// first attempt, or never there. Absent when every delete was confirmed.
        var notFoundOnRetry: [String]? = nil
    }

    struct TestersUpdate: Codable {
        let packageName: String
        let editId: String
        let track: String
        let testers: GooglePlayTesters
    }

    // MARK: - Vitals

    /// One day of a vitals timeline.
    struct VitalsPoint: Codable {
        /// `yyyy-MM-dd` in the series' time zone.
        let date: String
        let metrics: [String: Double]
    }

    /// The rows sharing one combination of dimension values, summarized over the range.
    struct VitalsGroup: Codable {
        /// Dimension name to value; empty when the series is not broken down.
        let dimensions: [String: String]
        /// Dimension name to Google's English label for the value, where it gave one.
        let labels: [String: String]?
        /// Per metric over the range: rates are weighted by each day's distinct users,
        /// `distinctUsers` is the mean per day, and counts are summed.
        let summary: [String: Double]
        /// How many daily rows the summary covers.
        let days: Int
        /// The daily values, oldest first. Omitted when the series is broken down by a dimension,
        /// to keep the result a reasonable size.
        let daily: [VitalsPoint]?
    }

    /// A metric set's timeline over the days Google has data for.
    struct VitalsSeries: Codable {
        let metricSet: String
        /// First day covered, inclusive.
        let startDate: String
        /// Last day covered, inclusive.
        let endDate: String
        let timeZone: String
        /// False when Google reported no daily freshness and the range ends yesterday by assumption.
        let freshnessKnown: Bool
        let metrics: [String]
        let dimensions: [String]
        let filter: String?
        /// The largest groups by daily users, up to the call's limit.
        let groups: [VitalsGroup]
        let totalGroups: Int
        /// True when Google had more rows than were fetched.
        let truncatedRows: Bool
    }

    struct VitalsOverview: Codable {
        let packageName: String
        let versionCode: Int?
        let days: Int
        let crashRate: VitalsSeries
        let anrRate: VitalsSeries
    }

    struct VitalsMetric: Codable {
        let packageName: String
        let versionCode: Int?
        let days: Int
        let series: VitalsSeries
    }

    struct ErrorIssues: Codable {
        let packageName: String
        /// The searched interval, RFC 3339 in UTC; `endTime` is exclusive.
        let startTime: String
        let endTime: String
        let filter: String?
        let orderBy: String
        let issues: [GooglePlayErrorIssue]
        let nextPageToken: String?
    }

    struct ErrorReportSummary: Codable {
        let name: String?
        let type: String?
        let issue: String?
        let eventTime: String?
        let versionCode: String?
        let apiLevel: String?
        let deviceModel: String?
        /// The report text, cut at the tool's limit when longer.
        let reportText: String?
        let reportTextTruncated: Bool
        /// How many characters of the report were cut.
        let omittedCharacters: Int
    }

    struct ErrorReports: Codable {
        let packageName: String
        let issueId: String
        let startTime: String
        let endTime: String
        let filter: String
        let reports: [ErrorReportSummary]
        let nextPageToken: String?
    }

    struct Anomalies: Codable {
        let packageName: String
        let filter: String?
        let anomalies: [GooglePlayVitalsAnomaly]
        let nextPageToken: String?
    }
}
