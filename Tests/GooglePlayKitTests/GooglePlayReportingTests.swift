import Foundation
import GoogleAuthKit
import Synchronization
import Testing

@testable import GooglePlayKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Builds a client whose publisher and reporting tokens are distinguishable canned values.
private func makeReportingClient(
    retryPolicy: GooglePlayRetryPolicy = .immediate,
    handler: @escaping MockURLProtocol.Handler
) -> (client: GooglePlayClient, sessionID: String) {
    let (session, sessionID) = makeMockSession(handler: handler)
    let client = GooglePlayClient(
        tokenProvider: { "publisher-token" }, reportingTokenProvider: { "reporting-token" }, session: session,
        retryPolicy: retryPolicy)
    return (client, sessionID)
}

private let crashFreshness = """
    {"name":"apps/com.example.app/crashRateMetricSet","freshnessInfo":{"freshnesses":[
    {"aggregationPeriod":"HOURLY","latestEndTime":{"year":2026,"month":12,"day":2,"hours":7,"timeZone":{"id":"UTC"}}},
    {"aggregationPeriod":"DAILY","latestEndTime":{"year":2026,"month":12,"day":2,"timeZone":{"id":"America/Los_Angeles"}}}]}}
    """

private func decodedBody(_ request: RecordedRequest) throws -> [String: Any] {
    let data = try #require(request.body)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Suite("Play Developer Reporting client", .serialized)
struct GooglePlayReportingTests {

    @Test("a daily timeline ends at the metric set's freshness and sends the documented query body")
    func dailyTimelineRequest() async throws {
        let (client, sessionID) = makeReportingClient { request in
            if request.httpMethod == "GET" { return .json(crashFreshness) }
            return .json(
                #"{"rows":[{"aggregationPeriod":"DAILY","startTime":{"year":2026,"month":12,"day":1},"metrics":[{"metric":"crashRate","decimalValue":{"value":"0.0123"}},{"metric":"distinctUsers","decimalValue":{"value":"1000"}}]}]}"#
            )
        }

        let timeline = try await client.reporting.dailyTimeline(
            .crashRate, packageName: "com.example.app", days: 7, versionCode: 412)

        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.map(\.method) == ["GET", "POST"])
        #expect(requests[0].path == "/v1beta1/apps/com.example.app/crashRateMetricSet")
        #expect(requests[1].path == "/v1beta1/apps/com.example.app/crashRateMetricSet:query")

        let body = try decodedBody(requests[1])
        let spec = try #require(body["timelineSpec"] as? [String: Any])
        #expect(spec["aggregationPeriod"] as? String == "DAILY")
        let start = try #require(spec["startTime"] as? [String: Any])
        let end = try #require(spec["endTime"] as? [String: Any])
        #expect(start["year"] as? Int == 2026 && start["month"] as? Int == 11 && start["day"] as? Int == 25)
        #expect(end["year"] as? Int == 2026 && end["month"] as? Int == 12 && end["day"] as? Int == 2)
        #expect(start["hours"] == nil)
        #expect((end["timeZone"] as? [String: Any])?["id"] as? String == "America/Los_Angeles")
        #expect(body["metrics"] as? [String] == ["crashRate", "userPerceivedCrashRate", "distinctUsers"])
        #expect(body["filter"] as? String == "versionCode = 412")
        #expect(body["dimensions"] == nil)

        #expect(timeline.startDate.description == "2026-11-25")
        #expect(timeline.endDate.description == "2026-12-01")
        #expect(timeline.freshnessKnown)
        #expect(timeline.rows.first?.value(of: "crashRate") == 0.0123)
    }

    @Test("without daily freshness the range ends yesterday and says so")
    func missingFreshness() async throws {
        let (client, _) = makeReportingClient { request in
            request.httpMethod == "GET" ? .json(#"{"name":"apps/com.example.app/anrRateMetricSet"}"#) : .json("{}")
        }
        let timeline = try await client.reporting.dailyTimeline(.anrRate, packageName: "com.example.app", days: 3)
        #expect(!timeline.freshnessKnown)
        #expect(timeline.endDate < GooglePlayCivilDate.today(in: TimeZone(identifier: "America/Los_Angeles") ?? .current))
        #expect(timeline.rows.isEmpty)
    }

    @Test("required dimensions are always sent, and unsupported ones fail before any request")
    func dimensions() async throws {
        let (client, sessionID) = makeReportingClient { request in
            request.httpMethod == "GET" ? .json(crashFreshness) : .json("{}")
        }
        _ = try await client.reporting.dailyTimeline(
            .slowStartRate, packageName: "com.example.app", dimensions: ["versionCode"])
        let query = try #require(MockURLProtocol.requests(for: sessionID).last)
        #expect(try decodedBody(query)["dimensions"] as? [String] == ["startType", "versionCode"])

        let (strict, strictSession) = makeReportingClient { _ in .json("{}") }
        await #expect(throws: GoogleAPIError.self) {
            _ = try await strict.reporting.dailyTimeline(
                .errorCount, packageName: "com.example.app", dimensions: ["countryCode"])
        }
        #expect(MockURLProtocol.requests(for: strictSession).isEmpty)
    }

    @Test("days outside the supported window are rejected before any request")
    func daysValidated() async throws {
        let (client, sessionID) = makeReportingClient { _ in .json("{}") }
        for days in [0, GooglePlayReportingClient.maxDays + 1] {
            await #expect(throws: GoogleAPIError.self) {
                _ = try await client.reporting.dailyTimeline(.crashRate, packageName: "com.example.app", days: days)
            }
        }
        #expect(MockURLProtocol.requests(for: sessionID).isEmpty)
    }

    @Test("queryRows follows page tokens and stops at maxRows")
    func pagination() async throws {
        let (client, sessionID) = makeReportingClient { _ in
            .json(#"{"rows":[{"metrics":[]},{"metrics":[]}],"nextPageToken":"next"}"#)
        }
        let query = GooglePlayVitalsQuery(timelineSpec: nil)
        let result = try await client.reporting.queryRows(.crashRate, packageName: "com.example.app", query: query, maxRows: 3)
        #expect(result.rows.count == 3)
        #expect(result.truncated)
        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.count == 2)
        #expect(try decodedBody(requests[0])["pageSize"] as? Int == 3)
        #expect(try decodedBody(requests[1])["pageToken"] as? String == "next")
        #expect(try decodedBody(requests[1])["pageSize"] as? Int == 1)
    }

    @Test("a repeated page token ends paging instead of looping")
    func repeatedToken() async throws {
        let (client, sessionID) = makeReportingClient { _ in
            .json(#"{"rows":[{"metrics":[]}],"nextPageToken":"same"}"#)
        }
        let result = try await client.reporting.queryRows(
            .crashRate, packageName: "com.example.app", query: GooglePlayVitalsQuery(timelineSpec: nil), maxRows: 100)
        #expect(!result.truncated)
        #expect(MockURLProtocol.requests(for: sessionID).count == 2)
    }

    @Test("a metric set query is a POST and is never retried, while GETs are")
    func postNotRetried() async throws {
        let (client, sessionID) = makeReportingClient { _ in .error(statusCode: 503) }
        await #expect(throws: GoogleAPIError.self) {
            _ = try await client.reporting.queryPage(
                .crashRate, packageName: "com.example.app", query: GooglePlayVitalsQuery(timelineSpec: nil))
        }
        #expect(MockURLProtocol.requests(for: sessionID).count == 1)

        let (getClient, getSession) = makeReportingClient { _ in .error(statusCode: 503) }
        await #expect(throws: GoogleAPIError.self) {
            _ = try await getClient.reporting.metricSetInfo(.crashRate, packageName: "com.example.app")
        }
        #expect(MockURLProtocol.requests(for: getSession).count == 3)
    }

    @Test("a 403 from the Reporting API explains the API and Play Console setup it needs")
    func forbiddenGuidance() async throws {
        let (client, _) = makeReportingClient { _ in
            .error(
                statusCode: 403,
                body: #"{"error":{"code":403,"message":"The caller does not have permission","status":"PERMISSION_DENIED"}}"#)
        }
        do {
            _ = try await client.reporting.metricSetInfo(.crashRate, packageName: "com.example.app")
            Issue.record("Expected a 403")
        } catch let error as GoogleAPIError {
            guard case .apiError(let status, _) = error else {
                Issue.record("Expected apiError, got \(error)")
                return
            }
            #expect(status == 403)
            let message = error.localizedDescription
            #expect(message.contains("The caller does not have permission (PERMISSION_DENIED)"))
            #expect(message.contains("playdeveloperreporting.googleapis.com"))
            #expect(message.contains("View app information (read-only)"))
        }
    }

    @Test("a games-only refusal says the metric set is for games, without the setup advice", arguments: [403, 401])
    func gamesOnlyRefusal(status: Int) async throws {
        let (client, _) = makeReportingClient { _ in
            .error(
                statusCode: status,
                body:
                    #"{"error":{"code":\#(status),"message":"slowRenderingRateMetricSet resource is only accessible to games","status":"PERMISSION_DENIED"}}"#
            )
        }
        do {
            _ = try await client.reporting.metricSetInfo(.slowRenderingRate, packageName: "com.example.app")
            Issue.record("Expected a \(status)")
        } catch let error as GoogleAPIError {
            guard case .apiError(let thrown, _) = error else {
                Issue.record("Expected apiError, got \(error)")
                return
            }
            #expect(thrown == status)
            let message = error.localizedDescription
            #expect(message.contains("slowRenderingRateMetricSet resource is only accessible to games (PERMISSION_DENIED)"))
            #expect(message.contains("only for apps categorised as games"))
            #expect(!message.contains("playdeveloperreporting.googleapis.com"))
            #expect(!message.contains("View app information"))
            #expect(!message.contains("New grants can take"))
        }
    }

    @Test("the games-only match ignores case and the resource name")
    func gamesOnlyMatchIgnoresCase() {
        let error = GooglePlayClient.withReportingGuidance(
            .apiError(statusCode: 403, body: #"{"error":{"message":"anotherMetricSet resource is ONLY ACCESSIBLE TO GAMES"}}"#))
        #expect(error.localizedDescription.contains("anotherMetricSet resource is ONLY ACCESSIBLE TO GAMES"))
        #expect(error.localizedDescription.contains("only for apps categorised as games"))
        #expect(!error.localizedDescription.contains("playdeveloperreporting.googleapis.com"))
    }

    @Test("an ordinary Reporting 403 or 401 still gets the setup advice, unchanged", arguments: [403, 401])
    func ordinaryRefusalKeepsSetupAdvice(status: Int) {
        let body =
            #"{"error":{"code":\#(status),"message":"Google Play Developer Reporting API has not been used in project 123 before or it is disabled.","status":"PERMISSION_DENIED"}}"#
        let error = GooglePlayClient.withReportingGuidance(.apiError(statusCode: status, body: body))
        guard case .apiError(let thrown, let guided) = error else {
            Issue.record("Expected apiError, got \(error)")
            return
        }
        #expect(thrown == status)
        #expect(
            guided == """
                Google Play Developer Reporting API has not been used in project 123 before or it is disabled. \
                (PERMISSION_DENIED) — The Play Developer Reporting API refused the request. Check that the \
                Google Play Developer Reporting API (playdeveloperreporting.googleapis.com) is enabled in the \
                service account's Google Cloud project, and that the service account is invited in Play \
                Console (Users and permissions) with the "View app information (read-only)" permission for \
                this app. Tokens must carry the https://www.googleapis.com/auth/playdeveloperreporting scope. \
                New grants can take hours to apply.
                """)
        #expect(!guided.contains("games"))
    }

    @Test("a 404 from the Reporting API points at the package name")
    func notFoundGuidance() async throws {
        let (client, _) = makeReportingClient { _ in .error(statusCode: 404, body: "") }
        do {
            _ = try await client.reporting.listAnomalies(packageName: "com.example.missing")
            Issue.record("Expected a 404")
        } catch let error as GoogleAPIError {
            #expect(error.localizedDescription.contains("(404)"))
            #expect(error.localizedDescription.contains("Check the package name"))
        }
    }

    @Test("other Reporting API failures and publisher 403s are passed through unchanged")
    func otherErrorsUnchanged() async throws {
        let body = #"{"error":{"code":403,"message":"denied","status":"PERMISSION_DENIED"}}"#
        let (client, _) = makeReportingClient { _ in .error(statusCode: 403, body: body) }
        do {
            let _: GooglePlayTrack = try await client.get("/applications/com.example.app/edits/e1/tracks/beta")
            Issue.record("Expected a 403")
        } catch let error as GoogleAPIError {
            guard case .apiError(403, let passed) = error else {
                Issue.record("Expected apiError 403, got \(error)")
                return
            }
            #expect(passed == body)
        }

        let (badRequest, _) = makeReportingClient { _ in .error(statusCode: 400, body: "bad") }
        do {
            _ = try await badRequest.reporting.listAnomalies(packageName: "com.example.app")
            Issue.record("Expected a 400")
        } catch let error as GoogleAPIError {
            guard case .apiError(400, let passed) = error else {
                Issue.record("Expected apiError 400, got \(error)")
                return
            }
            #expect(passed == "bad")
        }
    }

    @Test("error issue search sends an hour-aligned UTC interval, the filter, ordering, and page size")
    func errorIssueSearchQuery() async throws {
        let (client, sessionID) = makeReportingClient { _ in
            .json(
                #"{"errorIssues":[{"name":"apps/com.example.app/errorIssues/abc123","type":"CRASH","errorReportCount":"42"}],"nextPageToken":"t2"}"#
            )
        }
        let start = Date(timeIntervalSince1970: 1_764_000_000)
        let interval = GooglePlayHourInterval(start: start, end: start.addingTimeInterval(86_400))
        let page = try await client.reporting.searchErrorIssues(
            packageName: "com.example.app", interval: interval, filter: "errorIssueType = CRASH AND versionCode = 412",
            orderBy: "errorReportCount desc", pageSize: 20, pageToken: "a+b")

        let request = try #require(MockURLProtocol.requests(for: sessionID).first)
        #expect(request.method == "GET")
        #expect(request.path == "/v1beta1/apps/com.example.app/errorIssues:search")
        let query = try #require(request.query)
        #expect(query.contains("filter=errorIssueType%20%3D%20CRASH%20AND%20versionCode%20%3D%20412"))
        #expect(query.contains("orderBy=errorReportCount%20desc"))
        #expect(query.contains("pageSize=20"))
        #expect(query.contains("pageToken=a%2Bb"))
        #expect(query.contains("interval.startTime.timeZone.id=UTC"))
        #expect(query.contains("interval.endTime.hours="))
        #expect(page.errorIssues?.first?.issueID == "abc123")
        #expect(page.errorIssues?.first?.errorReportCount == "42")
        #expect(page.nextPageToken == "t2")
    }

    @Test("error report search and anomaly listing hit their documented paths")
    func reportAndAnomalyPaths() async throws {
        let (client, sessionID) = makeReportingClient { request in
            if request.url?.path.hasSuffix("errorReports:search") == true {
                return .json(#"{"errorReports":[{"name":"apps/com.example.app/errorReports/r1","reportText":"trace"}]}"#)
            }
            return .json(
                #"{"anomalies":[{"name":"apps/com.example.app/anomalies/a1","metricSet":"apps/com.example.app/crashRateMetricSet"}]}"#)
        }
        let reports = try await client.reporting.searchErrorReports(
            packageName: "com.example.app", filter: "errorIssueId = abc123", pageSize: 5)
        let anomalies = try await client.reporting.listAnomalies(
            packageName: "com.example.app", filter: #"activeBetween("2026-11-01T00:00:00Z", UNBOUNDED)"#, pageSize: 10)

        let requests = MockURLProtocol.requests(for: sessionID)
        #expect(requests.map(\.path) == ["/v1beta1/apps/com.example.app/errorReports:search", "/v1beta1/apps/com.example.app/anomalies"])
        #expect(requests[0].query == "filter=errorIssueId%20%3D%20abc123&pageSize=5")
        #expect(requests[1].query?.contains("activeBetween(%222026-11-01T00:00:00Z%22,%20UNBOUNDED)") == true)
        #expect(reports.errorReports?.first?.reportText == "trace")
        #expect(anomalies.anomalies?.first?.metricSet == "apps/com.example.app/crashRateMetricSet")
    }

    @Test("the overview fetches crash and ANR timelines")
    func overview() async throws {
        let (client, sessionID) = makeReportingClient { request in
            request.httpMethod == "GET" ? .json(crashFreshness) : .json(#"{"rows":[]}"#)
        }
        let overview = try await client.reporting.vitalsOverview(packageName: "com.example.app", days: 2)
        #expect(overview.crashRate.metricSet == .crashRate)
        #expect(overview.anrRate.metricSet == .anrRate)
        let paths = Set(MockURLProtocol.requests(for: sessionID).map(\.path))
        #expect(paths.contains("/v1beta1/apps/com.example.app/anrRateMetricSet:query"))
        #expect(paths.contains("/v1beta1/apps/com.example.app/crashRateMetricSet:query"))
    }

    @Test("getRaw sends a GET to the chosen API's host and returns the body untouched")
    func rawGet() async throws {
        let hosts = Mutex<[String]>([])
        let (client, _) = makeReportingClient { request in
            hosts.withLock { $0.append(request.url?.host ?? "") }
            return .json(#"{ "raw" : true }"#)
        }
        let publisher = try await client.getRaw("/applications/com.example.app/reviews?maxResults=1")
        let reporting = try await client.getRaw("/apps/com.example.app/anomalies", api: .reporting)
        #expect(String(decoding: publisher, as: UTF8.self) == #"{ "raw" : true }"#)
        #expect(String(decoding: reporting, as: UTF8.self) == #"{ "raw" : true }"#)
        #expect(hosts.withLock { $0 } == ["androidpublisher.googleapis.com", "playdeveloperreporting.googleapis.com"])
    }

    @Test("each API is authorized with its own token")
    func separateTokens() async throws {
        let headers = Mutex<[String: String]>([:])
        let (client, _) = makeReportingClient { request in
            headers.withLock { $0[request.url?.host ?? ""] = request.value(forHTTPHeaderField: "Authorization") }
            return .json("{}")
        }
        _ = try await client.getRaw("/applications/com.example.app/reviews")
        _ = try await client.reporting.listAnomalies(packageName: "com.example.app")
        let seen = headers.withLock { $0 }
        #expect(seen["androidpublisher.googleapis.com"] == "Bearer publisher-token")
        #expect(seen["playdeveloperreporting.googleapis.com"] == "Bearer reporting-token")
    }

    @Test("the single-provider init authorizes vitals with the same token, as before")
    func singleProviderInit() async throws {
        let header = Mutex<String?>(nil)
        let (session, _) = makeMockSession { request in
            header.withLock { $0 = request.value(forHTTPHeaderField: "Authorization") }
            return .json("{}")
        }
        let client = GooglePlayClient(tokenProvider: { "only-token" }, session: session)
        _ = try await client.reporting.listAnomalies(packageName: "com.example.app")
        #expect(header.withLock { $0 } == "Bearer only-token")
    }

    @Test("a credentials client mints a playdeveloperreporting token for vitals and keeps androidpublisher for Play")
    func credentialScopes() async throws {
        let scopes = Mutex<[String]>([])
        let authorizations = Mutex<[String: String]>([:])
        let (session, _) = makeMockSession { request in
            if request.url?.host == "oauth2.googleapis.com" {
                let scope = scopeOfAssertion(in: request) ?? ""
                scopes.withLock { $0.append(scope) }
                let token = scope.hasSuffix("playdeveloperreporting") ? "reporting-access" : "publisher-access"
                return .json(#"{"access_token":"\#(token)","expires_in":3600,"token_type":"Bearer"}"#)
            }
            authorizations.withLock {
                $0[request.url?.host ?? ""] = request.value(forHTTPHeaderField: "Authorization")
            }
            return .json("{}")
        }
        let credentials = GoogleServiceAccountCredentials(
            clientEmail: "ci@example.iam.gserviceaccount.com", privateKey: reportingTestRSAPrivateKeyPEM,
            tokenUri: "https://oauth2.googleapis.com/token", projectId: "example")
        let client = GooglePlayClient(credentials: credentials, session: session, retryPolicy: .immediate)

        _ = try await client.getRaw("/applications/com.example.app/reviews")
        _ = try await client.reporting.listAnomalies(packageName: "com.example.app")
        _ = try await client.reporting.listAnomalies(packageName: "com.example.app")

        #expect(
            scopes.withLock { $0 } == [
                "https://www.googleapis.com/auth/androidpublisher",
                "https://www.googleapis.com/auth/playdeveloperreporting",
            ])
        let seen = authorizations.withLock { $0 }
        #expect(seen["androidpublisher.googleapis.com"] == "Bearer publisher-access")
        #expect(seen["playdeveloperreporting.googleapis.com"] == "Bearer reporting-access")
    }

    @Test("civil dates add days across month and year boundaries")
    func civilDates() {
        let date = GooglePlayCivilDate(year: 2026, month: 1, day: 3)
        #expect(date.adding(days: -7).description == "2025-12-27")
        #expect(GooglePlayCivilDate(year: 2024, month: 2, day: 28).adding(days: 1).description == "2024-02-29")
        #expect(date.dateTime(timeZoneID: "America/Los_Angeles").date == date)
        #expect(GooglePlayDecimal(value: "").doubleValue == 0)
        #expect(GooglePlayDecimal(value: nil).doubleValue == nil)
    }

    @Test("an hour interval ends at the start of the current UTC hour")
    func hourInterval() {
        let now = Date(timeIntervalSince1970: 1_764_003_725)
        let interval = GooglePlayHourInterval.lastDays(2, now: now)
        #expect(interval.end.timeIntervalSince1970 == 1_764_003_600)
        #expect(interval.end.timeIntervalSince(interval.start) == 2 * 86_400)
        let names = interval.queryItems.map(\.name)
        #expect(names.contains("interval.startTime.year") && names.contains("interval.endTime.timeZone.id"))
    }

    @Test("the metric set catalog requires what Google requires")
    func metricSetCatalog() {
        #expect(GooglePlayVitalsMetricSet.slowStartRate.requiredDimensions == ["startType"])
        #expect(GooglePlayVitalsMetricSet.errorCount.requiredDimensions == ["reportType"])
        #expect(GooglePlayVitalsMetricSet.crashRate.resourceName == "crashRateMetricSet")
        #expect(GooglePlayVitalsMetricSet.bitmapMemoryUsage.supportedDimensions.contains("processName"))
        #expect(!GooglePlayVitalsMetricSet.errorCount.supportedDimensions.contains("countryCode"))
        #expect(Set(GooglePlayVitalsMetricSet.allDimensions).count == GooglePlayVitalsMetricSet.allDimensions.count)
        #expect(GooglePlayErrorType.applicationNotResponding.filterValue == "ANR")
    }

    @Test("models built in code encode to the API's field names and decode back")
    func modelRoundTrip() throws {
        let interval = GooglePlayMetricValue.ConfidenceInterval(
            lowerBound: GooglePlayDecimal(value: "0.01"), upperBound: GooglePlayDecimal(value: "0.02"))
        let metric = GooglePlayMetricValue(
            metric: "crashRate", decimalValue: GooglePlayDecimal(value: "0.015"), decimalValueConfidenceInterval: interval)
        let dimension = GooglePlayDimensionValue(dimension: "versionCode", int64Value: "412", valueLabel: "412")
        let spec = GooglePlayTimelineSpec(
            aggregationPeriod: "DAILY", startTime: GooglePlayDateTime(year: 2026, month: 11, day: 1),
            endTime: GooglePlayDateTime(year: 2026, month: 11, day: 8, utcOffset: "0s"))
        var anomaly = GooglePlayVitalsAnomaly(name: "apps/com.example.app/anomalies/a1", metricSet: "m", metric: metric)
        anomaly.dimensions = [dimension]
        anomaly.timelineSpec = spec
        let response = GooglePlayAnomaliesResponse(anomalies: [anomaly], nextPageToken: "n")
        #expect(try JSONDecoder().decode(GooglePlayAnomaliesResponse.self, from: JSONEncoder().encode(response)) == response)

        var issue = GooglePlayErrorIssue(name: "apps/com.example.app/errorIssues/i1", type: "CRASH")
        issue.annotations = [.init(category: "Insight", title: "t", body: "b")]
        issue.firstAppVersion = GooglePlayReportingAppVersion(versionCode: "1")
        issue.firstOsVersion = GooglePlayReportingOsVersion(apiLevel: "34")
        let issues = GooglePlayErrorIssuesResponse(errorIssues: [issue])
        #expect(try JSONDecoder().decode(GooglePlayErrorIssuesResponse.self, from: JSONEncoder().encode(issues)) == issues)

        var report = GooglePlayErrorReport(name: "apps/com.example.app/errorReports/r1", reportText: "trace")
        report.deviceModel = .init(
            marketingName: "Example Phone", deviceId: .init(buildBrand: "example", buildDevice: "phone"))
        let reports = GooglePlayErrorReportsResponse(errorReports: [report])
        #expect(try JSONDecoder().decode(GooglePlayErrorReportsResponse.self, from: JSONEncoder().encode(reports)) == reports)

        let info = GooglePlayVitalsMetricSetInfo(
            name: "apps/com.example.app/crashRateMetricSet",
            freshnessInfo: GooglePlayFreshnessInfo(freshnesses: [
                .init(aggregationPeriod: "DAILY", latestEndTime: GooglePlayDateTime(year: 2026, month: 12, day: 2))
            ]))
        #expect(info.latestEndTime()?.date?.description == "2026-12-02")
        #expect(info.latestEndTime(aggregationPeriod: "HOURLY") == nil)

        let page = GooglePlayVitalsQueryResponse(
            rows: [GooglePlayMetricsRow(aggregationPeriod: "DAILY", dimensions: [dimension], metrics: [metric])])
        let decoded = try JSONDecoder().decode(GooglePlayVitalsQueryResponse.self, from: JSONEncoder().encode(page))
        #expect(decoded.rows?.first?.value(of: "crashRate") == 0.015)
        #expect(decoded.rows?.first?.dimensions?.first?.value == "412")

        let query = GooglePlayVitalsQuery(timelineSpec: spec, userCohort: "APP_TESTERS")
        let json = String(decoding: try JSONEncoder().encode(query), as: UTF8.self)
        #expect(json.contains(#""userCohort":"APP_TESTERS""#))
        #expect(!json.contains("pageToken"))
    }

    @Test("purchase tokens are kept out of logged paths")
    func loggablePath() {
        #expect(
            GooglePlayClient.loggablePath("/androidpublisher/v3/applications/a/purchases/subscriptionsv2/tokens/secret")
                == "/androidpublisher/v3/applications/a/purchases/subscriptionsv2/tokens/…")
        #expect(GooglePlayClient.loggablePath("/v1beta1/apps/a/anomalies") == "/v1beta1/apps/a/anomalies")
    }
}

/// The `scope` claim of the JWT assertion in a token-exchange request body.
private func scopeOfAssertion(in request: URLRequest) -> String? {
    let body: Data?
    if let direct = request.httpBody {
        body = direct
    } else if let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        body = data
    } else {
        body = nil
    }
    guard let body, let form = String(data: body, encoding: .utf8),
        let assertion = form.split(separator: "&").first(where: { $0.hasPrefix("assertion=") })?.dropFirst(10)
    else { return nil }
    let parts = assertion.split(separator: ".")
    guard parts.count == 3 else { return nil }
    var base64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    if base64.count % 4 != 0 { base64 += String(repeating: "=", count: 4 - base64.count % 4) }
    guard let data = Data(base64Encoded: base64),
        let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return payload["scope"] as? String
}

// Test-only RSA key generated solely for these tests. It is not associated with any Google
// service account or other live credential, and exists only to drive the signing path.
private let reportingTestRSAPrivateKeyPEM = """
    -----BEGIN PRIVATE KEY-----
    MIIEvwIBADANBgkqhkiG9w0BAQEFAASCBKkwggSlAgEAAoIBAQDd19chv0wmMdfh
    Bp3FSWdGpx2ap4f22iexPoj0azZxEljSOWCcwNvzm3byQuCcHlXo3Jgkm+nu2+0s
    +qIfQylBkOw1U4YXUlccLfuL6P8454QsOiCkEuLQ0bueLxVpiZI5PJNcpbPZKu5F
    uogs3D9FHTqAPQE+7ufzRNYwZsyn4m19kEavft/vm6/Zyk6n4QN+d7l9OcCKm5a7
    avcb98lj7IL/cUEFlSZgb6AMEolYL3aIsM649ltWIYdKhMZbx+19Ek5rbizX+dJr
    dcYCprFcf+D6t1+hTUHruEetyieNnScfI1bhEKomsnvt5TJqm3n/ahlJbLFEzasS
    q+/S+KuvAgMBAAECggEAMNO3WYmpwIRa7//NTOV1kjLpDKeQAPCOKPBLI4TPdD6m
    Bwsy7P1zy9/tY6/9kM8KeJjI8dHRQM3uG2bEtR3KoFA99RS/oDVyz9R9F5O+TO+E
    A1n94i739h8bbNsPGu35HZjsFEmyVnug+v7txvXpBRTEUgJbWlcp/Tyq6fdOVyrR
    axQOm7BdBn7c/FkObbbH4BncWWYmcF6LFgJxK8A+VdGXvLZqGV0Cv4ihEPOsfki4
    AuMFArkAQajebKW8tKj4aJuE7SelM6zDYT+KWLnsL8RynS0DUJ4INKMOCP5euvgd
    ddaI2orxrvoTxDgXZdA8BFhodXNKgM1CzZd8fX6dQQKBgQD+6E6C0ICSkSQW5F7n
    4g4UUUrOV0rZfhAaSJn7m9Ieep/5BmrcsHejFmxMaroyPwkx4AC2imDT4QzUPiUB
    XQNQyOweD8EEZ847PKQ6ctwYmpANkhhuzo8aBm0/dmNQgdG62+1oGbUEKR7gXeni
    cbTtbxpF+txjdlJhxue+RlEAbwKBgQDey0EdMLZt+UyPWDg2Z+HeBojnt+FmRa77
    aeye/ysI5H2cKuAPfDhapXftMJTg0fpYuIAbWHogkl76/OU1Eq/B60P8inv/7HLG
    b4TNjSRo7u71UnXz7T4eekL9SHV1xkDi80jW4VgTvjRH9Qn4RjcwL6akJSwBGZEh
    uLIm1IoowQKBgQD42/d6QvCjJsvjBYWaQNmaAFtV42cRur8hyet69v9F/lWbmyZM
    2oOSVtvYJwIs99mUNaq8i5BIipgpxZn/IL2R6vaJyruX/3gZ4PQ8k9JIuu0UMqNj
    2ole0RNrN7tx56vID9pRHXfZ3gNk7IrgJj6K50LxOx5ahDOdfcDVxHRkRQKBgQC7
    OLCqOAJF3kaQ+wCZ76gl7PXlS2e1iv9ltPisEB/45BIORxVszeWJfx2Ni9LALpQj
    NEArOqm+b2IzpotykxZxbiP+t91GDkvRJ2vBVEdxir/yFe6bIhWehP2AXQCgDQ7/
    6JOgR1O9m4vRoEBVi6Pa8WAm9jnJXtPQM6Y57UeAwQKBgQDaMv0myNAYTRLinlUw
    1ZlUwl6NqBWygBa9HAVw8sXQLa9Ls1866CsM5TUhRoMCVB1wb5/jikt0QNkoAyV1
    5/s4XxZ+0jubQV5Mb0D8Kqv2uf1C4psaSyxClq4s3WjSi1P833aKevIAq1Gk0z5x
    CLXs+qygZfFfEzGbH4FsyNhcQQ==
    -----END PRIVATE KEY-----
    """
