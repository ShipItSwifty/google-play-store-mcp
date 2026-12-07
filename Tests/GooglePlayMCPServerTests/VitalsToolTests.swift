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

/// The text of a tool result.
private func resultText(_ result: CallTool.Result) throws -> String {
    let content = try #require(result.content.first)
    guard case .text(let value, _, _) = content else {
        throw GoogleAPIError.invalidConfiguration(reason: "expected a text content block")
    }
    return value
}

/// Decodes a result's `structuredContent` into the payload type the tool promised.
private func payload<Output: Decodable>(_ type: Output.Type, of result: CallTool.Result) throws -> Output {
    let value = try #require(result.structuredContent)
    return try JSONDecoder().decode(type, from: JSONEncoder().encode(value))
}

/// Reads a request body, which URLSession may have turned into a stream.
private func requestBody(_ request: URLRequest) -> String? {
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

/// What a stubbed tool call sent.
private final class CallLog: Sendable {
    struct Entry: Sendable {
        let method: String
        let host: String
        let path: String
        let query: String?
        let body: String?
    }

    private let entries = Mutex<[Entry]>([])

    func record(_ request: URLRequest) {
        let entry = Entry(
            method: request.httpMethod ?? "GET", host: request.url?.host ?? "", path: request.url?.path ?? "",
            query: request.url?.query, body: requestBody(request))
        entries.withLock { $0.append(entry) }
    }

    var all: [Entry] { entries.withLock { $0 } }
}

private func call(
    _ name: String,
    _ arguments: [String: Value],
    log: CallLog = CallLog(),
    handler: @escaping @Sendable (URLRequest) -> (status: Int, body: String)
) async throws -> CallTool.Result {
    try await PlayTools.call(
        name: name, arguments: arguments, writesEnabled: false,
        clientProvider: stubClientProvider { request in
            log.record(request)
            return handler(request)
        })
}

private let freshness = """
    {"freshnessInfo":{"freshnesses":[{"aggregationPeriod":"DAILY",\
    "latestEndTime":{"year":2026,"month":12,"day":2,"timeZone":{"id":"America/Los_Angeles"}}}]}}
    """

private func dailyRow(day: Int, metrics: [(String, String)], dimensions: String = "") -> String {
    let values = metrics.map { #"{"metric":"\#($0.0)","decimalValue":{"value":"\#($0.1)"}}"# }.joined(separator: ",")
    let dims = dimensions.isEmpty ? "" : #","dimensions":[\#(dimensions)]"#
    return #"{"aggregationPeriod":"DAILY","startTime":{"year":2026,"month":11,"day":\#(day)},"metrics":[\#(values)]\#(dims)}"#
}

@Suite("Vitals tools", .serialized)
struct VitalsToolTests {

    @Test("play_vitals_overview renders both rates over the range Google has data for")
    func overview() async throws {
        let log = CallLog()
        let result = try await call(
            "play_vitals_overview",
            ["packageName": .string("com.example.app"), "versionCode": .int(412)],
            log: log
        ) { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "GET" { return (200, freshness) }
            if path.contains("crashRate") {
                let rows = [
                    dailyRow(day: 30, metrics: [("crashRate", "0.02"), ("distinctUsers", "3000")]),
                    dailyRow(day: 29, metrics: [("crashRate", "0.01"), ("userPerceivedCrashRate", "0.005"), ("distinctUsers", "1000")]),
                ]
                return (200, #"{"rows":[\#(rows.joined(separator: ","))]}"#)
            }
            return (200, #"{"rows":[\#(dailyRow(day: 30, metrics: [("anrRate", "0.003"), ("distinctUsers", "2000")]))]}"#)
        }

        let text = try resultText(result)
        #expect(text.contains("Android vitals for com.example.app (versionCode 412)"))
        #expect(text.contains("Crash rate (crashRateMetricSet), 2026-11-25 to 2026-12-01 inclusive (America/Los_Angeles)"))
        #expect(text.contains("ANR rate (anrRateMetricSet)"))
        #expect(text.contains("crashRate=0.0175"))
        #expect(text.contains("2026-11-29  crashRate=0.01  userPerceivedCrashRate=0.005  distinctUsers=1000"))

        let output = try payload(ToolOutput.VitalsOverview.self, of: result)
        #expect(output.versionCode == 412)
        #expect(output.days == 7)
        let crash = try #require(output.crashRate.groups.first)
        #expect(crash.summary["crashRate"] == 0.0175)
        #expect(crash.summary["distinctUsers"] == 2000)
        #expect(crash.daily?.map(\.date) == ["2026-11-29", "2026-11-30"])
        #expect(output.anrRate.groups.first?.summary["anrRate"] == 0.003)

        let queries = log.all.filter { $0.method == "POST" }
        #expect(queries.count == 2)
        #expect(queries.allSatisfy { $0.host == "playdeveloperreporting.googleapis.com" })
        #expect(queries.allSatisfy { $0.body?.contains(#""filter":"versionCode = 412""#) == true })
    }

    @Test("play_vitals_overview says when there is no data rather than looking empty")
    func overviewNoData() async throws {
        let result = try await call("play_vitals_overview", ["packageName": .string("com.example.app")]) { request in
            request.httpMethod == "GET" ? (200, freshness) : (200, "{}")
        }
        let text = try resultText(result)
        #expect(text.contains("No data in this range"))
        #expect(try payload(ToolOutput.VitalsOverview.self, of: result).crashRate.totalGroups == 0)
    }

    @Test("out-of-range or malformed days fail before any request", arguments: [Value.int(0), .int(31), .string("week")])
    func daysValidated(days: Value) async throws {
        let log = CallLog()
        await #expect(throws: GoogleAPIError.self) {
            _ = try await call(
                "play_vitals_overview", ["packageName": .string("com.example.app"), "days": days], log: log
            ) { _ in (200, "{}") }
        }
        #expect(log.all.isEmpty)
    }

    @Test("play_query_vitals_metric breaks down by a dimension, largest groups first, capped by limit")
    func breakdown() async throws {
        let log = CallLog()
        let result = try await call(
            "play_query_vitals_metric",
            [
                "packageName": .string("com.example.app"), "metricSet": .string("anrRate"),
                "dimension": .string("deviceModel"), "limit": .int(1), "days": .int(2),
            ],
            log: log
        ) { request in
            if request.httpMethod == "GET" { return (200, freshness) }
            let small = #"{"dimension":"deviceModel","stringValue":"example/small"}"#
            let large = #"{"dimension":"deviceModel","stringValue":"example/large","valueLabel":"Example Large"}"#
            let rows = [
                dailyRow(day: 30, metrics: [("anrRate", "0.5"), ("distinctUsers", "10")], dimensions: small),
                dailyRow(day: 30, metrics: [("anrRate", "0.001"), ("distinctUsers", "5000")], dimensions: large),
            ]
            return (200, #"{"rows":[\#(rows.joined(separator: ","))]}"#)
        }

        let body = try #require(log.all.last?.body)
        #expect(body.contains(#""dimensions":["deviceModel"]"#))
        #expect(log.all.last?.path == "/v1beta1/apps/com.example.app/anrRateMetricSet:query")

        let text = try resultText(result)
        #expect(text.contains("deviceModel=example/large (Example Large)"))
        #expect(!text.contains("example/small"))
        #expect(text.contains("1 smaller groups omitted"))

        let output = try payload(ToolOutput.VitalsMetric.self, of: result)
        #expect(output.series.totalGroups == 2)
        #expect(output.series.groups.map { $0.dimensions["deviceModel"] } == ["example/large"])
        #expect(output.series.groups.first?.daily == nil)
        #expect(output.series.startDate == "2026-11-30")
    }

    @Test("play_query_vitals_metric keeps a required dimension's groups and their daily values")
    func requiredDimension() async throws {
        let result = try await call(
            "play_query_vitals_metric",
            ["packageName": .string("com.example.app"), "metricSet": .string("slowStartRate")]
        ) { request in
            if request.httpMethod == "GET" { return (200, freshness) }
            let cold = #"{"dimension":"startType","stringValue":"COLD"}"#
            return (200, #"{"rows":[\#(dailyRow(day: 30, metrics: [("slowStartRate", "0.04")], dimensions: cold))]}"#)
        }
        let output = try payload(ToolOutput.VitalsMetric.self, of: result)
        #expect(output.series.dimensions == ["startType"])
        #expect(output.series.groups.first?.dimensions == ["startType": "COLD"])
        #expect(output.series.groups.first?.daily?.count == 1)
        #expect(try resultText(result).contains("startType=COLD"))
    }

    @Test(
        "play_query_vitals_metric rejects bad metric sets and unsupported dimensions before any request",
        arguments: [
            ["metricSet": Value.string("batteryRate")],
            ["metricSet": .string("errorCount"), "dimension": .string("countryCode")],
            ["metricSet": .string("crashRate"), "dimension": .string("planet")],
            ["dimension": .string("versionCode")],
        ])
    func queryValidation(arguments: [String: Value]) async throws {
        let log = CallLog()
        var all = arguments
        all["packageName"] = .string("com.example.app")
        await #expect(throws: GoogleAPIError.self) {
            _ = try await call("play_query_vitals_metric", all, log: log) { _ in (200, "{}") }
        }
        #expect(log.all.isEmpty)
    }

    @Test("play_list_error_issues filters by type and version, orders, and pages")
    func errorIssues() async throws {
        let log = CallLog()
        let result = try await call(
            "play_list_error_issues",
            [
                "packageName": .string("com.example.app"), "errorType": .string("anr"), "versionCode": .int(412),
                "orderBy": .string("distinctUsers"), "limit": .int(5),
            ],
            log: log
        ) { _ in
            (
                200,
                #"{"errorIssues":[{"name":"apps/com.example.app/errorIssues/abc123","type":"APPLICATION_NOT_RESPONDING","cause":"Input dispatching timed out","location":"com.example.app.MainActivity","errorReportCount":"42","distinctUsers":"17","firstAppVersion":{"versionCode":"410"},"lastAppVersion":{"versionCode":"412"},"firstOsVersion":{"apiLevel":"29"},"lastOsVersion":{"apiLevel":"34"},"issueUri":"https://play.google.com/console/example","annotations":[{"category":"Insight","title":"Main thread","body":"Blocked on I/O"}]}],"nextPageToken":"p2"}"#
            )
        }

        let request = try #require(log.all.first)
        #expect(request.path == "/v1beta1/apps/com.example.app/errorIssues:search")
        let query = try #require(request.query)
        #expect(query.contains("filter=errorIssueType%20%3D%20ANR%20AND%20versionCode%20%3D%20412"))
        #expect(query.contains("orderBy=distinctUsers%20desc"))
        #expect(query.contains("pageSize=5"))
        #expect(query.contains("interval.startTime.year="))

        let text = try resultText(result)
        #expect(text.contains("APPLICATION_NOT_RESPONDING Input dispatching timed out at com.example.app.MainActivity"))
        #expect(text.contains("42 reports, 17 users, versionCodes 410–412, API 29–34"))
        #expect(text.contains("[id abc123]"))
        #expect(text.contains("Insight: Main thread — Blocked on I/O"))
        #expect(text.contains(#"pageToken "p2""#))

        let output = try payload(ToolOutput.ErrorIssues.self, of: result)
        #expect(output.issues.first?.issueID == "abc123")
        #expect(output.orderBy == "distinctUsers desc")
        #expect(output.nextPageToken == "p2")
    }

    @Test(
        "play_list_error_issues refuses a wrong-typed errorType by name before any request",
        arguments: [Value.bool(true), .double(0.5), .array([.string("crash")]), .object(["type": .string("crash")])])
    func wrongTypedErrorType(value: Value) async throws {
        let log = CallLog()
        let error = await #expect(throws: GoogleAPIError.self) {
            _ = try await call(
                "play_list_error_issues", ["packageName": .string("com.example.app"), "errorType": value], log: log
            ) { _ in (200, "{}") }
        }
        #expect(error?.localizedDescription.contains("Argument 'errorType' must be a string, got ") == true)
        #expect(log.all.isEmpty)
    }

    @Test("play_list_error_issues sends errorType as a filter, and refuses one outside the list before any request")
    func errorTypeFilter() async throws {
        let log = CallLog()
        _ = try await call(
            "play_list_error_issues", ["packageName": .string("com.example.app"), "errorType": .string("crash")], log: log
        ) { _ in (200, "{}") }
        let request = try #require(log.all.first)
        #expect(log.all.count == 1)
        #expect(request.path == "/v1beta1/apps/com.example.app/errorIssues:search")
        #expect(try #require(request.query).contains("filter=errorIssueType%20%3D%20CRASH&"))

        let refusedLog = CallLog()
        let error = await #expect(throws: GoogleAPIError.self) {
            _ = try await call(
                "play_list_error_issues", ["packageName": .string("com.example.app"), "errorType": .string("oom")],
                log: refusedLog
            ) { _ in (200, "{}") }
        }
        #expect(error?.localizedDescription.contains("Invalid errorType 'oom'. Expected one of: anr, crash, nonFatal.") == true)
        #expect(refusedLog.all.isEmpty)
    }

    @Test("play_list_error_issues with no matches says so")
    func noErrorIssues() async throws {
        let result = try await call("play_list_error_issues", ["packageName": .string("com.example.app")]) { _ in
            (200, "{}")
        }
        #expect(try resultText(result).contains("No error issues"))
        #expect(try payload(ToolOutput.ErrorIssues.self, of: result).filter == nil)
    }

    @Test("play_list_error_reports filters by issue and truncates long traces with a marker")
    func errorReports() async throws {
        let log = CallLog()
        let trace = "java.lang.IllegalStateException\n" + String(repeating: "x", count: PlayTools.maxReportTextLength + 500)
        let escaped = trace.replacingOccurrences(of: "\n", with: "\\n")
        let result = try await call(
            "play_list_error_reports",
            ["packageName": .string("com.example.app"), "issueId": .string("apps/com.example.app/errorIssues/abc123")],
            log: log
        ) { _ in
            (
                200,
                #"{"errorReports":[{"name":"apps/com.example.app/errorReports/r1","type":"CRASH","eventTime":"2026-12-01T10:00:00Z","appVersion":{"versionCode":"412"},"osVersion":{"apiLevel":"34"},"deviceModel":{"deviceId":{"buildBrand":"example","buildDevice":"phone"}},"reportText":"\#(escaped)"}]}"#
            )
        }

        let query = try #require(log.all.first?.query)
        #expect(query.contains("filter=errorIssueId%20%3D%20abc123"))
        #expect(query.contains("pageSize=5"))

        let text = try resultText(result)
        #expect(text.contains("CRASH 2026-12-01T10:00:00Z versionCode 412, API 34, example/phone"))
        #expect(text.contains("    java.lang.IllegalStateException"))
        #expect(text.contains("[truncated: 532 more characters of this report omitted]"))

        let report = try #require(try payload(ToolOutput.ErrorReports.self, of: result).reports.first)
        #expect(report.reportTextTruncated)
        #expect(report.omittedCharacters == 532)
        #expect((report.reportText?.count ?? 0) < trace.count)
    }

    @Test("a short report is returned whole", arguments: ["abc-123_X"])
    func shortReport(issueId: String) async throws {
        let result = try await call(
            "play_list_error_reports", ["packageName": .string("com.example.app"), "issueId": .string(issueId)]
        ) { _ in (200, #"{"errorReports":[{"reportText":"short","deviceModel":{"marketingName":"Example Phone"}}]}"#) }
        let report = try #require(try payload(ToolOutput.ErrorReports.self, of: result).reports.first)
        #expect(report.reportText == "short")
        #expect(!report.reportTextTruncated)
        #expect(report.deviceModel == "Example Phone")
    }

    @Test("an issueId that could rewrite the filter is refused", arguments: ["1 OR errorIssueType = CRASH", "a\"b", ""])
    func issueIdValidated(issueId: String) async throws {
        let log = CallLog()
        await #expect(throws: GoogleAPIError.self) {
            _ = try await call(
                "play_list_error_reports", ["packageName": .string("com.example.app"), "issueId": .string(issueId)],
                log: log
            ) { _ in (200, "{}") }
        }
        #expect(log.all.isEmpty)
    }

    @Test("play_list_vitals_anomalies filters to a window and renders the metric and period")
    func anomalies() async throws {
        let log = CallLog()
        let result = try await call(
            "play_list_vitals_anomalies", ["packageName": .string("com.example.app"), "days": .int(14)], log: log
        ) { _ in
            (
                200,
                #"{"anomalies":[{"name":"apps/com.example.app/anomalies/a1","metricSet":"apps/com.example.app/crashRateMetricSet","metric":{"metric":"crashRate","decimalValue":{"value":"0.031"}},"dimensions":[{"dimension":"versionCode","int64Value":"412"}],"timelineSpec":{"aggregationPeriod":"DAILY","startTime":{"year":2026,"month":11,"day":28,"timeZone":{"id":"America/Los_Angeles"}},"endTime":{"year":2026,"month":11,"day":30,"timeZone":{"id":"America/Los_Angeles"}}}}]}"#
            )
        }
        let query = try #require(log.all.first?.query)
        #expect(query.contains("filter=activeBetween("))
        #expect(query.contains("UNBOUNDED"))
        #expect(query.contains("pageSize=20"))

        let text = try resultText(result)
        #expect(
            text.contains(
                "crashRateMetricSet: crashRate=0.031 (versionCode=412) from 2026-11-28 America/Los_Angeles to 2026-11-30 America/Los_Angeles [DAILY]"
            ))
        let output = try payload(ToolOutput.Anomalies.self, of: result)
        #expect(output.anomalies.count == 1)
        #expect(output.filter?.hasPrefix("activeBetween(") == true)
    }

    @Test("with no window and no anomalies, nothing is filtered and the result says so")
    func noAnomalies() async throws {
        let log = CallLog()
        let result = try await call("play_list_vitals_anomalies", ["packageName": .string("com.example.app")], log: log) { _ in
            (200, "{}")
        }
        #expect(log.all.first?.query?.contains("filter") == false)
        #expect(try resultText(result).contains("No anomalies detected"))
    }

    @Test("a 403 reaches the agent with the Reporting API setup it needs")
    func forbidden() async throws {
        do {
            _ = try await call("play_vitals_overview", ["packageName": .string("com.example.app")]) { _ in
                (403, #"{"error":{"code":403,"message":"denied","status":"PERMISSION_DENIED"}}"#)
            }
            Issue.record("Expected a 403")
        } catch let error as GoogleAPIError {
            #expect(error.localizedDescription.contains("Play Developer Reporting API"))
            #expect(error.localizedDescription.contains("View app information (read-only)"))
        }
    }

    @Test("vitals tools are read-only and declare their constraints")
    func catalog() throws {
        let names = [
            "play_vitals_overview", "play_query_vitals_metric", "play_list_error_issues",
            "play_list_error_reports", "play_list_vitals_anomalies", "play_api_get",
        ]
        for name in names {
            let spec = try #require(PlayTools.readSpecs.first { $0.name == name })
            #expect(spec.isReadOnly)
        }
        let query = try #require(PlayTools.readSpecs.first { $0.name == "play_query_vitals_metric" })
        guard case .object(let root) = query.tool.inputSchema, case .object(let properties)? = root["properties"],
            case .object(let metricSet)? = properties["metricSet"], case .object(let days)? = properties["days"]
        else {
            Issue.record("unexpected schema shape")
            return
        }
        #expect(metricSet["enum"] == .array(GooglePlayVitalsMetricSet.allCases.map { .string($0.rawValue) }))
        #expect(days["minimum"] == .int(1))
        #expect(days["maximum"] == .int(PlayTools.maxVitalsDays))
        #expect(root["required"] == .array([.string("metricSet")]))
    }

    @Test("range summaries sum counts, average users, and weight rates by users")
    func summaries() {
        let rows = [
            GooglePlayMetricsRow(metrics: [
                GooglePlayMetricValue(metric: "errorReportCount", decimalValue: GooglePlayDecimal(value: "3")),
                GooglePlayMetricValue(metric: "rate", decimalValue: GooglePlayDecimal(value: "0.2")),
            ]),
            GooglePlayMetricsRow(metrics: [
                GooglePlayMetricValue(metric: "errorReportCount", decimalValue: GooglePlayDecimal(value: "4")),
                GooglePlayMetricValue(metric: "rate", decimalValue: GooglePlayDecimal(value: "0.4")),
            ]),
        ]
        let summary = PlayTools.summarize(rows: rows, metrics: ["errorReportCount", "rate", "absent"])
        #expect(summary["errorReportCount"] == 7)
        #expect(abs((summary["rate"] ?? 0) - 0.3) < 1e-12)
        #expect(summary["absent"] == nil)
        #expect(PlayTools.format(12000) == "12000")
        #expect(PlayTools.format(1234.5678) == "1234.57")
        #expect(PlayTools.format(0.012300) == "0.0123")
    }
}

@Suite("play_api_get", .serialized)
struct APIGetToolTests {

    @Test("returns Google's body verbatim from the fixed publisher host")
    func verbatim() async throws {
        let log = CallLog()
        let body = #"{ "inappproduct" : [ ], "kind" : "androidpublisher#inappproductsListResponse" }"#
        let result = try await call(
            "play_api_get",
            [
                "packageName": .string("com.example.app"),
                "path": .string("/androidpublisher/v3/applications/{packageName}/inappproducts?maxResults=10"),
            ],
            log: log
        ) { _ in (200, body) }

        #expect(try resultText(result) == body)
        #expect(result.structuredContent == nil)
        let request = try #require(log.all.first)
        #expect(request.method == "GET")
        #expect(request.host == "androidpublisher.googleapis.com")
        #expect(request.path == "/androidpublisher/v3/applications/com.example.app/inappproducts")
        #expect(request.query == "maxResults=10")
    }

    @Test("api=reporting goes to the Reporting API host, encoding the query")
    func reporting() async throws {
        let log = CallLog()
        _ = try await call(
            "play_api_get",
            [
                "path": .string("/v1beta1/apps/com.example.app/anomalies?filter=activeBetween(\"2026-11-01T00:00:00Z\",UNBOUNDED)"),
                "api": .string("reporting"),
            ],
            log: log
        ) { _ in (200, "{}") }
        let request = try #require(log.all.first)
        #expect(request.host == "playdeveloperreporting.googleapis.com")
        #expect(request.path == "/v1beta1/apps/com.example.app/anomalies")
        #expect(request.query == "filter=activeBetween(%222026-11-01T00:00:00Z%22,UNBOUNDED)")
    }

    @Test("an {editId} path runs inside a throwaway edit that is deleted, never committed")
    func editScopedSuccess() async throws {
        let log = CallLog()
        let result = try await call(
            "play_api_get",
            ["path": .string("/androidpublisher/v3/applications/com.example.app/edits/{editId}/details")],
            log: log
        ) { request in
            switch request.httpMethod {
            case "POST": return (200, #"{"id":"edit-7"}"#)
            case "DELETE": return (204, "")
            default: return (200, #"{"defaultLanguage":"en-US"}"#)
            }
        }
        #expect(try resultText(result) == #"{"defaultLanguage":"en-US"}"#)
        let calls = log.all.map { "\($0.method) \($0.path)" }
        #expect(
            calls == [
                "POST /androidpublisher/v3/applications/com.example.app/edits",
                "GET /androidpublisher/v3/applications/com.example.app/edits/edit-7/details",
                "DELETE /androidpublisher/v3/applications/com.example.app/edits/edit-7",
            ])
        #expect(!calls.contains { $0.contains(":commit") })
    }

    @Test("the throwaway edit is deleted when the read fails")
    func editScopedFailure() async throws {
        let log = CallLog()
        await #expect(throws: GoogleAPIError.self) {
            _ = try await call(
                "play_api_get",
                ["path": .string("/androidpublisher/v3/applications/com.example.app/edits/{editId}/listings/xx-XX")],
                log: log
            ) { request in
                switch request.httpMethod {
                case "POST": return (200, #"{"id":"edit-8"}"#)
                case "DELETE": return (204, "")
                default: return (404, #"{"error":{"code":404,"message":"not found"}}"#)
                }
            }
        }
        let calls = log.all.map { "\($0.method) \($0.path)" }
        #expect(calls.last == "DELETE /androidpublisher/v3/applications/com.example.app/edits/edit-8")
        #expect(!calls.contains { $0.contains(":commit") })
    }

    @Test(
        "paths that leave the API or download media are refused before any request",
        arguments: [
            ("https://androidpublisher.googleapis.com/androidpublisher/v3/applications/com.example.app/reviews", "publisher"),
            ("//evil.example.test/androidpublisher/v3/x", "publisher"),
            ("http:/androidpublisher/v3/applications", "publisher"),
            ("androidpublisher/v3/applications/com.example.app/reviews", "publisher"),
            ("/androidpublisher/v3/applications/../../oauth2/token", "publisher"),
            ("/androidpublisher/v3/applications/%2e%2e/x", "publisher"),
            ("/androidpublisher/v2/applications/com.example.app/reviews", "publisher"),
            ("/v1beta1/apps/com.example.app/anomalies", "publisher"),
            ("/androidpublisher/v3/applications/com.example.app/reviews", "reporting"),
            ("/upload/androidpublisher/v3/applications/com.example.app/edits", "publisher"),
            ("/androidpublisher/v3/applications/com.example.app/generatedApks/412/downloads/d1:download", "publisher"),
            ("/androidpublisher/v3/applications/com.example.app/reviews?alt=media", "publisher"),
            ("/androidpublisher/v3/applications/com.example.app/reviews?ALT=proto", "publisher"),
            ("/androidpublisher/v3/applications/com.example.app/reviews?$alt=media", "publisher"),
            ("/androidpublisher/v3/applications/com.example%3Fapp/edits/{editId}/tracks", "publisher"),
            ("/androidpublisher/v3/applications/com.example%23app/edits/{editId}/tracks", "publisher"),
            ("/androidpublisher/v3/applications/com.example.app/inappproducts/{sku}", "publisher"),
            ("/androidpublisher/v3/applications/com.example.app/{editId}/tracks", "publisher"),
            ("/v1beta1/apps/com.example.app/edits/{editId}", "reporting"),
            ("/androidpublisher/v3/applications/com.example.app/reviews#frag", "publisher"),
            ("/androidpublisher/v3/applications/com.example.app/re views", "publisher"),
            ("   ", "publisher"),
        ])
    func guardrails(path: String, api: String) async throws {
        let log = CallLog()
        await #expect(throws: GoogleAPIError.self) {
            _ = try await call(
                "play_api_get", ["path": .string(path), "api": .string(api), "packageName": .string("com.example.app")],
                log: log
            ) { _ in (200, "{}") }
        }
        #expect(log.all.isEmpty)
    }

    @Test(
        "a package name that would change the request path is refused by every tool before any request",
        arguments: ["com.example/../other", "com.example.app?x=1", "com.example.app/edits", "com example", "com.exämple.app"])
    func invalidPackageName(packageName: String) async throws {
        for (tool, arguments) in [
            ("play_list_tracks", [String: Value]()),
            ("play_vitals_overview", [:]),
            ("play_api_get", ["path": .string("/androidpublisher/v3/applications/{packageName}/reviews")]),
        ] {
            let log = CallLog()
            var withPackage = arguments
            withPackage["packageName"] = .string(packageName)
            await #expect(throws: GoogleAPIError.self) {
                _ = try await call(tool, withPackage, log: log) { _ in (200, "{}") }
            }
            #expect(log.all.isEmpty)
        }
    }

    @Test("a reporting path sent to the publisher API is refused with a hint to switch")
    func wrongAPIHint() async throws {
        do {
            _ = try await call("play_api_get", ["path": .string("/v1beta1/apps/com.example.app/anomalies")]) { _ in (200, "{}") }
            Issue.record("Expected a refusal")
        } catch let error as GoogleAPIError {
            #expect(error.localizedDescription.contains("api=reporting"))
        }
    }

    @Test("an unknown api value is refused")
    func unknownAPI() async throws {
        await #expect(throws: GoogleAPIError.self) {
            _ = try await call(
                "play_api_get", ["path": .string("/v1beta1/apps/x/anomalies"), "api": .string("firebase")]
            ) { _ in (200, "{}") }
        }
    }

    @Test("a large response is cut at the cap with a notice")
    func sizeCap() async throws {
        let big = "[" + String(repeating: "1,", count: PlayTools.maxRawResponseBytes) + "1]"
        let result = try await call(
            "play_api_get", ["path": .string("/androidpublisher/v3/applications/com.example.app/reviews")]
        ) { _ in (200, big) }
        let text = try resultText(result)
        #expect(text.hasPrefix("[1,1,"))
        #expect(text.contains("[truncated: the response was \(big.utf8.count) bytes"))
        #expect(text.utf8.count < big.utf8.count)
    }

    @Test("a binary body is refused rather than dumped into the conversation")
    func binaryRefused() throws {
        #expect(throws: GoogleAPIError.self) {
            _ = try PlayTools.cappedBody(Data([0xFF, 0xFE, 0x00, 0xD8]))
        }
        #expect(try PlayTools.cappedBody(Data("ok".utf8)) == "ok")
    }

    @Test("{packageName} needs a package name, and a malformed one is refused")
    func packagePlaceholder() async throws {
        await #expect(throws: GoogleAPIError.self) {
            _ = try await call(
                "play_api_get", ["path": .string("/androidpublisher/v3/applications/{packageName}/reviews")]
            ) { _ in (200, "{}") }
        }
        await #expect(throws: GoogleAPIError.self) {
            _ = try await call(
                "play_api_get",
                [
                    "path": .string("/androidpublisher/v3/applications/{packageName}/reviews"),
                    "packageName": .string("com.example/../x"),
                ]
            ) { _ in (200, "{}") }
        }
    }

    @Test("the parsed request keeps the placeholder until an edit id is known")
    func parsedRequest() throws {
        let request = try RawGetRequest(
            path: "/androidpublisher/v3/applications/com.example.app/edits/{editId}/tracks?fields=tracks", api: .publisher,
            packageName: nil)
        #expect(request.editPackageName == "com.example.app")
        #expect(request.relativePath(editId: "e1") == "/applications/com.example.app/edits/e1/tracks?fields=tracks")
        let plain = try RawGetRequest(path: "/v1beta1/apps:search", api: .reporting, packageName: nil)
        #expect(plain.editPackageName == nil)
        #expect(plain.relativePath(editId: nil) == "/apps:search")
    }
}
