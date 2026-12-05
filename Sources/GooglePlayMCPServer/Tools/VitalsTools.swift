import Foundation
import GoogleAuthKit
import GooglePlayKit
import GooglePlayMCPSDK

/// Android vitals tools, over the Play Developer Reporting API.
extension PlayTools {

    /// The longest window a vitals tool reads, in days.
    static let maxVitalsDays = 30

    /// The longest a single error report's text may be in a tool result. Stack traces of deep
    /// native crashes run to tens of thousands of characters; the top frames are what matter.
    static let maxReportTextLength = 6_000

    /// The tool-facing error types, mapped to the values the search filter takes.
    static let errorTypes: [String: GooglePlayErrorType] = [
        "crash": .crash, "anr": .applicationNotResponding, "nonFatal": .nonFatal,
    ]

    /// The tool-facing metric set names, in a stable order.
    static let metricSetNames = GooglePlayVitalsMetricSet.allCases.map(\.rawValue)

    private static let daysArgument = ToolArgument.integer(
        "days",
        "How many days to cover, ending at the latest day Google has data for (1-\(maxVitalsDays), default 7).",
        minimum: 1, maximum: maxVitalsDays)

    private static let versionCodeArgument = ToolArgument.integer(
        "versionCode", "Only data from this app version code. Omit for every version.", minimum: 1)

    private static let pageTokenArgument = ToolArgument.string(
        "pageToken", "nextPageToken from a previous call with otherwise identical arguments.")

    static let vitalsSpecs: [ToolSpec] = [
        ToolSpec(
            name: "play_vitals_overview",
            description: """
                Headline Android vitals for an app in one call: crash rate and ANR rate, each with its \
                user-perceived variant and daily distinct users, over the last N days Google has data \
                for (vitals lag by a day or two; the range actually covered is in the result). Narrow \
                to one versionCode to judge a staged rollout. Check this before advancing a rollout. \
                Values are Google's decimals verbatim; Google defines the rates as the share of distinct \
                users affected. Reads the Play Developer Reporting API.
                """,
            arguments: [packageArgument, daysArgument, versionCodeArgument],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let days = try arguments.boundedInt("days", default: 7, in: 1...maxVitalsDays)
            let versionCode = try arguments.optionalInt("versionCode")
            let overview = try await client().reporting.vitalsOverview(
                packageName: packageName, days: days, versionCode: versionCode)
            let crash = series(from: overview.crashRate, limit: 1, includeDaily: true)
            let anr = series(from: overview.anrRate, limit: 1, includeDaily: true)
            let scope = versionCode.map { "versionCode \($0)" } ?? "all versions"
            let text = [
                "Android vitals for \(packageName) (\(scope)):",
                render(series: crash, title: "Crash rate"),
                render(series: anr, title: "ANR rate"),
                vitalsFootnote,
            ].joined(separator: "\n\n")
            return try .rendered(
                text,
                structured: ToolOutput.VitalsOverview(
                    packageName: packageName, versionCode: versionCode, days: days, crashRate: crash, anrRate: anr))
        },

        ToolSpec(
            name: "play_query_vitals_metric",
            description: """
                Query one Android vitals metric set over the last N days Google has data for, \
                optionally for one versionCode and broken down by one dimension (e.g. versionCode, \
                deviceModel, apiLevel, countryCode). Metric sets: crashRate, anrRate, slowStartRate \
                (always split by startType), slowRenderingRate (only for apps categorised as games; \
                Google refuses it with a 403 for any other app), excessiveWakeupRate, \
                stuckBackgroundWakelockRate, lmkRate (low-memory kills), bitmapMemoryUsage, \
                anonRssAndSwapMemoryUsage, errorCount (always split by reportType). Not every \
                dimension applies to every set: memory sets add processName and appState, errorCount \
                drops deviceBrand and countryCode and adds issueId. A breakdown returns the largest \
                groups by daily users with a range summary each; without one, daily values are included.
                """,
            arguments: [
                packageArgument,
                .string("metricSet", "The metric set to query.", required: true, allowedValues: metricSetNames),
                daysArgument,
                versionCodeArgument,
                .string(
                    "dimension", "Break the results down by this dimension. It must be one the metric set supports.",
                    allowedValues: GooglePlayVitalsMetricSet.allDimensions),
                .integer(
                    "limit", "With a dimension, how many groups to return, largest first (1-100, default 25).",
                    minimum: 1, maximum: 100),
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            guard
                let name = try arguments.choice("metricSet", from: metricSetNames),
                let metricSet = GooglePlayVitalsMetricSet(rawValue: name)
            else {
                throw GoogleAPIError.invalidConfiguration(reason: "Missing required argument 'metricSet'.")
            }
            let days = try arguments.boundedInt("days", default: 7, in: 1...maxVitalsDays)
            let versionCode = try arguments.optionalInt("versionCode")
            let limit = try arguments.boundedInt("limit", default: 25, in: 1...100)
            let dimension = try arguments.choice("dimension", from: GooglePlayVitalsMetricSet.allDimensions)
            if let dimension, !metricSet.supportedDimensions.contains(dimension) {
                throw GoogleAPIError.invalidConfiguration(
                    reason: """
                        \(metricSet.rawValue) cannot be broken down by \(dimension). Supported: \
                        \(metricSet.supportedDimensions.joined(separator: ", ")).
                        """
                )
            }
            let timeline = try await client().reporting.dailyTimeline(
                metricSet, packageName: packageName, days: days,
                dimensions: dimension.map { [$0] } ?? [], versionCode: versionCode)
            let result = series(from: timeline, limit: limit, includeDaily: dimension == nil)
            let scope = versionCode.map { "versionCode \($0)" } ?? "all versions"
            let text = [
                "\(metricSet.rawValue) for \(packageName) (\(scope)):",
                render(series: result, title: metricSet.rawValue),
                vitalsFootnote,
            ].joined(separator: "\n\n")
            return try .rendered(
                text,
                structured: ToolOutput.VitalsMetric(
                    packageName: packageName, versionCode: versionCode, days: days, series: result))
        },

        ToolSpec(
            name: "play_list_error_issues",
            description: """
                List crash and ANR clusters (error issues) for an app over the last N days, most \
                reports (or most affected users) first, with cause, location, report and user counts, \
                the app and Android versions affected, and a Play Console link. Filter by errorType and \
                versionCode. Pass an issue's id to play_list_error_reports for its stack traces.
                """,
            arguments: [
                packageArgument,
                .string("errorType", "Only issues of this type.", allowedValues: errorTypes.keys.sorted()),
                versionCodeArgument,
                daysArgument,
                .string(
                    "orderBy", "Sort by report count or by distinct users, descending. Defaults to errorReportCount.",
                    allowedValues: ["errorReportCount", "distinctUsers"]),
                .integer("limit", "How many issues to return (1-100, default 20).", minimum: 1, maximum: 100),
                pageTokenArgument,
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let errorType = try arguments.choice("errorType", from: errorTypes.keys.sorted()).flatMap { errorTypes[$0] }
            let versionCode = try arguments.optionalInt("versionCode")
            let days = try arguments.boundedInt("days", default: 7, in: 1...maxVitalsDays)
            let orderField =
                try arguments.choice("orderBy", from: ["errorReportCount", "distinctUsers"]) ?? "errorReportCount"
            let limit = try arguments.boundedInt("limit", default: 20, in: 1...100)
            let filter = errorFilter([
                errorType.map { "errorIssueType = \($0.filterValue)" },
                versionCode.map { "versionCode = \($0)" },
            ])
            let interval = GooglePlayHourInterval.lastDays(days)
            let orderBy = "\(orderField) desc"
            let page = try await client().reporting.searchErrorIssues(
                packageName: packageName, interval: interval, filter: filter, orderBy: orderBy, pageSize: limit,
                pageToken: arguments.string("pageToken"))
            let issues = page.errorIssues ?? []
            let output = ToolOutput.ErrorIssues(
                packageName: packageName, startTime: rfc3339(interval.start), endTime: rfc3339(interval.end),
                filter: filter, orderBy: orderBy, issues: issues, nextPageToken: page.nextPageToken)
            return try .rendered(render(errorIssues: output), structured: output)
        },

        ToolSpec(
            name: "play_list_error_reports",
            description: """
                List individual error reports, with stack traces, for one error issue from \
                play_list_error_issues: when, on which app version, Android API level, and device. \
                Each report's text is cut at \(maxReportTextLength) characters with a marker. Use it to \
                see where a crash or ANR happens, not how often (play_list_error_issues has the counts).
                """,
            arguments: [
                packageArgument,
                .string(
                    "issueId", "The issue's id (or its full name, apps/…/errorIssues/…) from play_list_error_issues.",
                    required: true),
                versionCodeArgument,
                daysArgument,
                .integer("limit", "How many reports to return (1-20, default 5).", minimum: 1, maximum: 20),
                pageTokenArgument,
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let issueId = try issueID(from: arguments.require("issueId"))
            let versionCode = try arguments.optionalInt("versionCode")
            let days = try arguments.boundedInt("days", default: 7, in: 1...maxVitalsDays)
            let limit = try arguments.boundedInt("limit", default: 5, in: 1...20)
            let filter =
                errorFilter(["errorIssueId = \(issueId)", versionCode.map { "versionCode = \($0)" }])
                ?? "errorIssueId = \(issueId)"
            let interval = GooglePlayHourInterval.lastDays(days)
            let page = try await client().reporting.searchErrorReports(
                packageName: packageName, interval: interval, filter: filter, pageSize: limit,
                pageToken: arguments.string("pageToken"))
            let output = ToolOutput.ErrorReports(
                packageName: packageName, issueId: issueId, startTime: rfc3339(interval.start),
                endTime: rfc3339(interval.end), filter: filter,
                reports: (page.errorReports ?? []).map(summary(of:)), nextPageToken: page.nextPageToken)
            return try .rendered(render(errorReports: output), structured: output)
        },

        ToolSpec(
            name: "play_list_vitals_anomalies",
            description: """
                List anomalies Google's vitals monitoring flagged for an app: stretches where a metric \
                (crash rate, ANR rate, and so on) became unexpectedly worse, with the metric set, \
                value, dimensions, and period. Pass days to keep only anomalies active in that window.
                """,
            arguments: [
                packageArgument,
                .integer(
                    "days", "Only anomalies active in the last N days (1-\(GooglePlayReportingClient.maxDays)). Omit for all.",
                    minimum: 1, maximum: GooglePlayReportingClient.maxDays),
                .integer("limit", "How many anomalies to return (1-100, default 20).", minimum: 1, maximum: 100),
                pageTokenArgument,
            ],
            isReadOnly: true
        ) { arguments, client in
            let packageName = try arguments.packageName()
            let days = try arguments.optionalInt("days")
            if let days { try validateRange("days", days, 1...GooglePlayReportingClient.maxDays) }
            let limit = try arguments.boundedInt("limit", default: 20, in: 1...100)
            let filter = days.map { days in
                let start = Date().addingTimeInterval(-Double(days) * 86_400)
                return "activeBetween(\"\(rfc3339(start))\", UNBOUNDED)"
            }
            let page = try await client().reporting.listAnomalies(
                packageName: packageName, filter: filter, pageSize: limit, pageToken: arguments.string("pageToken"))
            let output = ToolOutput.Anomalies(
                packageName: packageName, filter: filter, anomalies: page.anomalies ?? [],
                nextPageToken: page.nextPageToken)
            return try .rendered(render(anomalies: output), structured: output)
        },
    ]

    // MARK: - Summaries

    private static let vitalsFootnote = """
        Values are Google's decimals as returned; range figures weight each day's rate by its distinct \
        users. Daily vitals are measured in America/Los_Angeles days.
        """

    /// Groups a timeline's rows by dimension values and summarizes each group over the range.
    static func series(
        from timeline: GooglePlayVitalsTimeline,
        limit: Int,
        includeDaily: Bool
    ) -> ToolOutput.VitalsSeries {
        var order: [[String]] = []
        var grouped: [[String]: [GooglePlayMetricsRow]] = [:]
        for row in timeline.rows {
            let key = timeline.dimensions.map { name in
                row.dimensions?.first { $0.dimension == name }?.value ?? ""
            }
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(row)
        }

        var groups: [ToolOutput.VitalsGroup] = order.map { key in
            let rows = (grouped[key] ?? []).sorted { ($0.startTime?.date ?? .distantPast) < ($1.startTime?.date ?? .distantPast) }
            var labels: [String: String] = [:]
            for row in rows {
                for value in row.dimensions ?? [] {
                    if let name = value.dimension, let label = value.valueLabel { labels[name] = label }
                }
            }
            let daily = rows.map { row in
                ToolOutput.VitalsPoint(
                    date: row.startTime?.date?.description ?? "",
                    metrics: Dictionary(
                        timeline.metrics.compactMap { name in row.value(of: name).map { (name, $0) } },
                        uniquingKeysWith: { first, _ in first }))
            }
            return ToolOutput.VitalsGroup(
                dimensions: Dictionary(
                    zip(timeline.dimensions, key).map { ($0, $1) }, uniquingKeysWith: { first, _ in first }),
                labels: labels.isEmpty ? nil : labels,
                summary: summarize(rows: rows, metrics: timeline.metrics),
                days: rows.count,
                daily: includeDaily ? daily : nil)
        }
        groups.sort { ($0.summary["distinctUsers"] ?? -1) > ($1.summary["distinctUsers"] ?? -1) }
        return ToolOutput.VitalsSeries(
            metricSet: timeline.metricSet.resourceName,
            startDate: timeline.startDate.description,
            endDate: timeline.endDate.description,
            timeZone: timeline.timeZone,
            freshnessKnown: timeline.freshnessKnown,
            metrics: timeline.metrics,
            dimensions: timeline.dimensions,
            filter: timeline.filter,
            groups: Array(groups.prefix(limit)),
            totalGroups: groups.count,
            truncatedRows: timeline.truncated)
    }

    /// Range figures per metric: counts are summed, `distinctUsers` is averaged per day, and
    /// every other metric is averaged weighting each day by its distinct users (a plain mean when
    /// a day has no user count).
    static func summarize(rows: [GooglePlayMetricsRow], metrics: [String]) -> [String: Double] {
        var summary: [String: Double] = [:]
        for metric in metrics {
            let pairs = rows.compactMap { row in row.value(of: metric).map { ($0, row.value(of: "distinctUsers")) } }
            guard !pairs.isEmpty else { continue }
            if metric.hasSuffix("Count") {
                summary[metric] = pairs.reduce(0) { $0 + $1.0 }
            } else if metric == "distinctUsers" {
                summary[metric] = pairs.reduce(0) { $0 + $1.0 } / Double(pairs.count)
            } else if pairs.allSatisfy({ ($0.1 ?? 0) > 0 }) {
                let weight = pairs.reduce(0) { $0 + ($1.1 ?? 0) }
                summary[metric] = pairs.reduce(0) { $0 + $1.0 * ($1.1 ?? 0) } / weight
            } else {
                summary[metric] = pairs.reduce(0) { $0 + $1.0 } / Double(pairs.count)
            }
        }
        return summary
    }

    // MARK: - Rendering

    static func render(series: ToolOutput.VitalsSeries, title: String) -> String {
        var lines = [
            "\(title) (\(series.metricSet)), \(series.startDate) to \(series.endDate) inclusive (\(series.timeZone)):"
        ]
        if !series.freshnessKnown {
            lines.append("  Google reported no daily freshness; the range assumes data through yesterday.")
        }
        guard !series.groups.isEmpty else {
            lines.append("  No data in this range. The app may have too few users for Google to report it.")
            return lines.joined(separator: "\n")
        }
        for group in series.groups {
            let name =
                group.dimensions.isEmpty
                ? "all users"
                : series.dimensions.compactMap { dimension in
                    group.dimensions[dimension].map { value in
                        let label = group.labels?[dimension].map { " (\($0))" } ?? ""
                        return "\(dimension)=\(value)\(label)"
                    }
                }.joined(separator: ", ")
            let span = "\(group.days) day\(group.days == 1 ? "" : "s")"
            let figures = metricList(group.summary, order: series.metrics, perDayUsers: true)
            lines.append("- \(name), over \(span): \(figures)")
            for point in group.daily ?? [] {
                lines.append("    \(point.date)  \(metricList(point.metrics, order: series.metrics, perDayUsers: false))")
            }
        }
        if series.totalGroups > series.groups.count {
            lines.append("  … \(series.totalGroups - series.groups.count) smaller groups omitted; raise limit to see more.")
        }
        if series.truncatedRows {
            lines.append("  Google had more rows than were fetched; narrow days or add versionCode.")
        }
        return lines.joined(separator: "\n")
    }

    private static func metricList(_ values: [String: Double], order: [String], perDayUsers: Bool) -> String {
        order.compactMap { name in
            values[name].map { value in
                name == "distinctUsers" && perDayUsers ? "distinctUsers≈\(format(value))/day" : "\(name)=\(format(value))"
            }
        }.joined(separator: "  ")
    }

    /// Whole numbers without a fraction, values of 1 or more to two places, and smaller values
    /// (rates) to six significant places without trailing zeros.
    static func format(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        if abs(value) >= 1 { return String(format: "%.2f", value) }
        var text = String(format: "%.6f", value)
        while text.hasSuffix("0") { text.removeLast() }
        return text
    }

    static func render(errorIssues output: ToolOutput.ErrorIssues) -> String {
        var lines = [
            "Error issues for \(output.packageName), \(output.startTime) to \(output.endTime), by \(output.orderBy)"
                + (output.filter.map { " where \($0)" } ?? "") + ":"
        ]
        if output.issues.isEmpty {
            lines.append("No error issues in this window.")
        }
        for issue in output.issues {
            var header = "- \(issue.type ?? "UNKNOWN")"
            if let cause = issue.cause { header += " \(cause)" }
            if let location = issue.location { header += " at \(location)" }
            var facts: [String] = []
            if let count = issue.errorReportCount { facts.append("\(count) reports") }
            if let users = issue.distinctUsers { facts.append("\(users) users") }
            if let percent = issue.distinctUsersPercent?.doubleValue {
                facts.append("\(format(percent)) of affected users")
            }
            let first = issue.firstAppVersion?.versionCode
            let last = issue.lastAppVersion?.versionCode
            if let first, let last {
                facts.append(first == last ? "versionCode \(first)" : "versionCodes \(first)–\(last)")
            }
            let firstAPI = issue.firstOsVersion?.apiLevel
            let lastAPI = issue.lastOsVersion?.apiLevel
            if let firstAPI, let lastAPI {
                facts.append(firstAPI == lastAPI ? "API \(firstAPI)" : "API \(firstAPI)–\(lastAPI)")
            }
            if let lastSeen = issue.lastErrorReportTime { facts.append("last \(lastSeen)") }
            lines.append(header + (facts.isEmpty ? "" : " — " + facts.joined(separator: ", ")) + "  [id \(issue.issueID ?? "?")]")
            if let uri = issue.issueUri { lines.append("    \(uri)") }
            for annotation in issue.annotations ?? [] {
                let title = [annotation.category, annotation.title].compactMap { $0 }.joined(separator: ": ")
                lines.append("    \(title)\(annotation.body.map { " — \($0)" } ?? "")")
            }
        }
        if let token = output.nextPageToken, !token.isEmpty {
            lines.append("More issues: call again with pageToken \"\(token)\" and the same other arguments.")
        }
        return lines.joined(separator: "\n")
    }

    static func summary(of report: GooglePlayErrorReport) -> ToolOutput.ErrorReportSummary {
        let text = report.reportText
        let omitted = max(0, (text?.count ?? 0) - maxReportTextLength)
        let shown =
            text.map { full in
                omitted > 0
                    ? String(full.prefix(maxReportTextLength))
                        + "\n… [truncated: \(omitted) more characters of this report omitted]"
                    : full
            }
        let device =
            report.deviceModel?.marketingName
            ?? report.deviceModel?.deviceId.flatMap { id in
                [id.buildBrand, id.buildDevice].compactMap { $0 }.joined(separator: "/")
            }
        return ToolOutput.ErrorReportSummary(
            name: report.name, type: report.type, issue: report.issue, eventTime: report.eventTime,
            versionCode: report.appVersion?.versionCode, apiLevel: report.osVersion?.apiLevel, deviceModel: device,
            reportText: shown, reportTextTruncated: omitted > 0, omittedCharacters: omitted)
    }

    static func render(errorReports output: ToolOutput.ErrorReports) -> String {
        var lines = [
            "Error reports for issue \(output.issueId) in \(output.packageName), \(output.startTime) to \(output.endTime):"
        ]
        if output.reports.isEmpty {
            lines.append("No reports for this issue in the window. Try more days, or check the issue id.")
        }
        for report in output.reports {
            var header = "- \(report.type ?? "UNKNOWN")"
            if let time = report.eventTime { header += " \(time)" }
            if let code = report.versionCode { header += " versionCode \(code)" }
            if let api = report.apiLevel { header += ", API \(api)" }
            if let device = report.deviceModel { header += ", \(device)" }
            if let name = report.name { header += "  [\(name)]" }
            lines.append(header)
            for line in (report.reportText ?? "(no report text)").split(separator: "\n", omittingEmptySubsequences: false) {
                lines.append("    \(line)")
            }
        }
        if let token = output.nextPageToken, !token.isEmpty {
            lines.append("More reports: call again with pageToken \"\(token)\" and the same other arguments.")
        }
        return lines.joined(separator: "\n")
    }

    static func render(anomalies output: ToolOutput.Anomalies) -> String {
        var lines = ["Vitals anomalies for \(output.packageName)\(output.filter.map { " where \($0)" } ?? ""):"]
        if output.anomalies.isEmpty {
            lines.append("No anomalies detected.")
        }
        for anomaly in output.anomalies {
            let set = anomaly.metricSet?.split(separator: "/").last.map(String.init) ?? "unknown metric set"
            var line = "- \(set)"
            if let metric = anomaly.metric?.metric {
                line += ": \(metric)"
                if let value = anomaly.metric?.decimalValue?.doubleValue { line += "=\(format(value))" }
            }
            let dimensions = (anomaly.dimensions ?? []).compactMap { value in
                value.dimension.map { "\($0)=\(value.value ?? "")" }
            }
            if !dimensions.isEmpty { line += " (\(dimensions.joined(separator: ", ")))" }
            if let spec = anomaly.timelineSpec {
                line += " from \(describe(spec.startTime)) to \(describe(spec.endTime))"
                if let period = spec.aggregationPeriod { line += " [\(period)]" }
            }
            if let name = anomaly.name { line += "  [\(name)]" }
            lines.append(line)
        }
        if let token = output.nextPageToken, !token.isEmpty {
            lines.append("More anomalies: call again with pageToken \"\(token)\" and the same other arguments.")
        }
        return lines.joined(separator: "\n")
    }

    private static func describe(_ dateTime: GooglePlayDateTime?) -> String {
        guard let dateTime, let date = dateTime.date else { return "?" }
        var text = date.description
        if let hours = dateTime.hours { text += String(format: " %02d:00", hours) }
        if let zone = dateTime.timeZone?.id { text += " \(zone)" }
        return text
    }

    // MARK: - Arguments

    /// Joins the present clauses with `AND`, or `nil` when there are none.
    static func errorFilter(_ clauses: [String?]) -> String? {
        let present = clauses.compactMap { $0 }
        return present.isEmpty ? nil : present.joined(separator: " AND ")
    }

    /// The bare issue id from an id or a full `apps/…/errorIssues/…` name.
    ///
    /// The id is placed unquoted into a filter expression, as Google's examples do, so anything
    /// beyond letters, digits, `_`, and `-` is refused rather than allowed to change the filter.
    static func issueID(from raw: String) throws -> String {
        let id = raw.split(separator: "/").last.map(String.init) ?? raw
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        guard !id.isEmpty, id.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Invalid issueId '\(raw)'. Pass the id shown by play_list_error_issues.")
        }
        return id
    }

    static func validateRange(_ key: String, _ value: Int, _ range: ClosedRange<Int>) throws {
        guard range.contains(value) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "Argument '\(key)' must be between \(range.lowerBound) and \(range.upperBound), got \(value).")
        }
    }

    /// RFC 3339 in UTC, e.g. `2026-01-02T03:00:00Z`.
    static func rfc3339(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

extension GooglePlayCivilDate {
    /// Sorts rows with no date first.
    fileprivate static let distantPast = GooglePlayCivilDate(year: 0, month: 1, day: 1)
}
