import Foundation
import GoogleAuthKit
import Logging
import Synchronization

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// JWT-authenticated HTTP client for the Google Play Developer API (v3), and — through
/// ``reporting`` — the Play Developer Reporting API (Android vitals).
///
/// ## Authentication
/// Authenticates using a Google Cloud service account JSON key via the OAuth2 service
/// account JWT flow (RS256). Publishing requests carry a token scoped to `androidpublisher`;
/// Reporting API requests carry a separate token scoped to `playdeveloperreporting`, fetched
/// only when the first vitals request is made. Each token is cached independently.
///
/// ## Usage
/// ```swift
/// let client = try GooglePlayClient(serviceAccountJSONPath: "/path/to/key.json")
///
/// // Reads (see `GooglePlayReadAPI`)
/// let tracks = try await client.listTracks(packageName: "com.example.app")
///
/// // Android vitals (see `GooglePlayReportingClient`)
/// let vitals = try await client.reporting.vitalsOverview(packageName: "com.example.app")
///
/// // Writes
/// let uploader = GooglePlayUploadService(client: client, packageName: "com.example.app")
/// try await uploader.uploadAndRelease(aabPath: "./build/app-release.aab", track: "qa")
/// ```
public struct GooglePlayClient: Sendable {

    /// Base URL for the Google Play Developer API.
    public static let baseURL = "https://androidpublisher.googleapis.com/androidpublisher/v3"

    /// Base URL for media uploads.
    public static let uploadBaseURL = "https://androidpublisher.googleapis.com/upload/androidpublisher/v3"

    /// Base URL for the Google Play Developer Reporting API (Android vitals).
    public static let reportingBaseURL = "https://playdeveloperreporting.googleapis.com/v1beta1"

    /// The Google APIs this client talks to. Each has its own host, version prefix, and OAuth2
    /// scope.
    public enum API: String, Sendable, CaseIterable {
        /// The Google Play Developer API (`androidpublisher`, v3): releases, tracks, reviews.
        case publisher
        /// The Google Play Developer Reporting API (`playdeveloperreporting`, v1beta1): vitals.
        case reporting

        /// The base URL every request path is appended to, ending in the version prefix.
        public var baseURL: String {
            switch self {
            case .publisher: GooglePlayClient.baseURL
            case .reporting: GooglePlayClient.reportingBaseURL
            }
        }

        /// The fixed host requests to this API are sent to.
        public var host: String {
            switch self {
            case .publisher: "androidpublisher.googleapis.com"
            case .reporting: "playdeveloperreporting.googleapis.com"
            }
        }

        /// The path prefix every resource of this API lives under.
        public var versionPrefix: String {
            switch self {
            case .publisher: "/androidpublisher/v3"
            case .reporting: "/v1beta1"
            }
        }
    }

    let session: URLSession
    /// Resolves the bearer token for each request. Backed by the JWT generator in production,
    /// or by a canned closure in tests.
    let tokenProvider: @Sendable () async throws -> String
    /// Resolves the bearer token for Reporting API requests, which need their own scope.
    let reportingTokenProvider: @Sendable () async throws -> String
    /// How transient failures of idempotent requests are retried.
    let retryPolicy: GooglePlayRetryPolicy
    private let logger = Logger(label: "GooglePlayKit.Client")

    // MARK: - Init

    /// Creates a client from parsed service account credentials.
    ///
    /// Two token generators are created: one for the `androidpublisher` scope and one for the
    /// `playdeveloperreporting` scope. Neither signs or fetches anything until its first request.
    ///
    /// - Parameters:
    ///   - credentials: The parsed service account key.
    ///   - session: The session every request, the token requests included, is sent through;
    ///     defaults to `.shared`.
    ///     On Linux (swift-corelibs-foundation) its delegate queue must be serial, as it is for
    ///     `URLSession.shared` and a session from `URLSession(configuration:)`; with a concurrent
    ///     delegate queue, Foundation can terminate the process when a request is cancelled as it
    ///     completes. Apple platforms are not affected.
    ///   - retryPolicy: How transient failures of idempotent requests are retried.
    public init(
        credentials: GoogleServiceAccountCredentials,
        session: URLSession = .shared,
        retryPolicy: GooglePlayRetryPolicy = .default
    ) {
        let generator = GoogleServiceAccountJWTGenerator(
            credentials: credentials,
            scope: .androidPublisher,
            session: session
        )
        let reportingGenerator = GoogleServiceAccountJWTGenerator(
            credentials: credentials,
            scope: .playDeveloperReporting,
            session: session
        )
        self.session = session
        self.tokenProvider = { try await generator.cachedOrNewToken() }
        self.reportingTokenProvider = { try await reportingGenerator.cachedOrNewToken() }
        self.retryPolicy = retryPolicy
    }

    /// Creates a client from the raw bytes of a service account key JSON file.
    ///
    /// - Parameters:
    ///   - serviceAccountJSON: The contents of the key file.
    ///   - session: The session every request, the token requests included, is sent through;
    ///     defaults to `.shared`.
    ///     On Linux (swift-corelibs-foundation) its delegate queue must be serial, as it is for
    ///     `URLSession.shared` and a session from `URLSession(configuration:)`; with a concurrent
    ///     delegate queue, Foundation can terminate the process when a request is cancelled as it
    ///     completes. Apple platforms are not affected.
    ///   - retryPolicy: How transient failures of idempotent requests are retried.
    /// - Throws: `GoogleAPIError` when the key cannot be parsed.
    public init(
        serviceAccountJSON: Data,
        session: URLSession = .shared,
        retryPolicy: GooglePlayRetryPolicy = .default
    ) throws {
        self.init(
            credentials: try GoogleServiceAccountCredentials(json: serviceAccountJSON),
            session: session,
            retryPolicy: retryPolicy)
    }

    /// Creates a client by reading a service account key JSON file from disk.
    ///
    /// - Parameters:
    ///   - serviceAccountJSONPath: The path of the key file.
    ///   - session: The session every request, the token requests included, is sent through;
    ///     defaults to `.shared`.
    ///     On Linux (swift-corelibs-foundation) its delegate queue must be serial, as it is for
    ///     `URLSession.shared` and a session from `URLSession(configuration:)`; with a concurrent
    ///     delegate queue, Foundation can terminate the process when a request is cancelled as it
    ///     completes. Apple platforms are not affected.
    ///   - retryPolicy: How transient failures of idempotent requests are retried.
    /// - Throws: `GoogleAPIError` when the file cannot be read or parsed.
    public init(
        serviceAccountJSONPath: String,
        session: URLSession = .shared,
        retryPolicy: GooglePlayRetryPolicy = .default
    ) throws {
        self.init(
            credentials: try GoogleServiceAccountCredentials(jsonPath: serviceAccountJSONPath),
            session: session,
            retryPolicy: retryPolicy)
    }

    /// Creates a client with an explicit token provider and URL session.
    ///
    /// This is the supported injection seam for tests, and for callers that authenticate some
    /// other way (for example a `WorkloadIdentityFederationClient` created with the
    /// `androidPublisher` scope). A canned token skips RSA signing and the OAuth2 round trip
    /// entirely, so a mocked `URLSession` only has to answer the API calls under test. It is
    /// `public` precisely so downstream packages can test against Play without reaching for
    /// `@testable`.
    ///
    /// The same `tokenProvider` also authorizes Reporting API requests made through
    /// ``reporting``, so a real token must then carry the `playdeveloperreporting` scope as
    /// well. Use ``init(tokenProvider:reportingTokenProvider:session:retryPolicy:)`` to supply a
    /// separately scoped token for vitals.
    ///
    /// - Parameters:
    ///   - tokenProvider: Tokens for both APIs.
    ///   - session: The session every request is sent through.
    ///     On Linux (swift-corelibs-foundation) its delegate queue must be serial, as it is for
    ///     `URLSession.shared` and a session from `URLSession(configuration:)`; with a concurrent
    ///     delegate queue, Foundation can terminate the process when a request is cancelled as it
    ///     completes. Apple platforms are not affected.
    ///   - retryPolicy: How transient failures of idempotent requests are retried.
    public init(
        tokenProvider: @escaping @Sendable () async throws -> String,
        session: URLSession,
        retryPolicy: GooglePlayRetryPolicy = .default
    ) {
        self.session = session
        self.tokenProvider = tokenProvider
        self.reportingTokenProvider = tokenProvider
        self.retryPolicy = retryPolicy
    }

    /// Creates a client with one token provider per API.
    ///
    /// - Parameters:
    ///   - tokenProvider: Tokens for the Play Developer API (`androidpublisher` scope).
    ///   - reportingTokenProvider: Tokens for the Play Developer Reporting API
    ///     (`playdeveloperreporting` scope), used only by ``reporting``.
    ///   - session: The session every request is sent through.
    ///     On Linux (swift-corelibs-foundation) its delegate queue must be serial, as it is for
    ///     `URLSession.shared` and a session from `URLSession(configuration:)`; with a concurrent
    ///     delegate queue, Foundation can terminate the process when a request is cancelled as it
    ///     completes. Apple platforms are not affected.
    ///   - retryPolicy: How transient failures of idempotent requests are retried.
    public init(
        tokenProvider: @escaping @Sendable () async throws -> String,
        reportingTokenProvider: @escaping @Sendable () async throws -> String,
        session: URLSession,
        retryPolicy: GooglePlayRetryPolicy = .default
    ) {
        self.session = session
        self.tokenProvider = tokenProvider
        self.reportingTokenProvider = reportingTokenProvider
        self.retryPolicy = retryPolicy
    }

    // MARK: - HTTP Primitives

    /// Performs a GET request and decodes the response. Retried on a transient failure.
    ///
    /// The typed requests here decode a 2xx response with an empty body as `{}`: Google answers
    /// some list calls on an empty collection that way. A type with required fields still fails
    /// with `GoogleAPIError.decodingFailed`.
    public func get<T: Decodable>(_ path: String) async throws -> T {
        try await perform(try request("GET", path))
    }

    /// Performs a POST request with an encodable body and decodes the response.
    ///
    /// Never retried: a POST such as `edits.insert` or `edits.commit` is not safe to repeat.
    public func post<B: Encodable, T: Decodable>(_ path: String, body: B) async throws -> T {
        try await perform(try request("POST", path, body: body))
    }

    /// Performs a POST request with no body and decodes the response. Never retried.
    public func post<T: Decodable>(_ path: String) async throws -> T {
        try await perform(try request("POST", path))
    }

    /// Performs a PUT request with an encodable body and decodes the response. Retried on a
    /// transient failure, since a PUT replaces the resource and is safe to repeat.
    public func put<B: Encodable, T: Decodable>(_ path: String, body: B) async throws -> T {
        try await perform(try request("PUT", path, body: body))
    }

    /// Performs a PATCH request with an encodable body and decodes the response. Never retried.
    public func patch<B: Encodable, T: Decodable>(_ path: String, body: B) async throws -> T {
        try await perform(try request("PATCH", path, body: body))
    }

    /// Performs a GET request against `api` and returns the raw response body, undecoded.
    /// Retried on a transient failure.
    ///
    /// `path` is appended to the API's ``API/baseURL`` (which already ends in the version
    /// prefix) and may carry a query string. Use it for a read this package has no typed
    /// method for.
    public func getRaw(_ path: String, api: API = .publisher) async throws -> Data {
        try await send(try request("GET", path, api: api), api: api)
    }

    /// Performs a GET request against `api` and decodes the response. Retried on a transient
    /// failure.
    func get<T: Decodable>(_ path: String, api: API) async throws -> T {
        try await perform(try request("GET", path, api: api), api: api)
    }

    /// Performs a POST request against `api` and decodes the response. Never retried, even when
    /// the POST is a read such as a Reporting API `:query`.
    func post<B: Encodable, T: Decodable>(_ path: String, body: B, api: API) async throws -> T {
        try await perform(try request("POST", path, body: body, api: api), api: api)
    }

    /// Performs a POST request with an encodable body, discarding the (empty) response body.
    ///
    /// Some Play endpoints — `applications.dataSafety` among them — answer a success with no
    /// content at all, which a decoding call would misreport as a malformed response.
    public func postExpectingNoContent<B: Encodable>(_ path: String, body: B) async throws {
        _ = try await send(try request("POST", path, body: body))
    }

    /// Performs a POST request with no body, discarding the response body. Never retried.
    ///
    /// For methods that take no request and answer with nothing, such as `orders.refund`.
    func postExpectingNoContent(_ path: String) async throws {
        _ = try await send(try request("POST", path))
    }

    /// Performs a DELETE request, discarding the (empty) response body.
    ///
    /// `edits.delete` returns 204 with no content, so there is nothing to decode. Retried on a
    /// transient failure. A `404` on a retry does not throw, since the first attempt may have
    /// deleted the resource and only its response was lost, but it does not prove that either:
    /// the resource may never have existed. ``recordingDeleteOutcomes(_:)`` tells the two
    /// answers apart for a caller that has to say which. A `404` on the first attempt throws.
    public func delete(_ path: String) async throws {
        try await delete(path, recordsOutcome: true)
    }

    /// Performs a DELETE request and, when `recordsOutcome` is set, reports what it established
    /// to the recorder of an enclosing ``recordingDeleteOutcomes(_:)``.
    func delete(_ path: String, recordsOutcome: Bool) async throws {
        let response = try await send(try request("DELETE", path), notFoundOnRetryIsSuccess: true)
        if recordsOutcome {
            Self.deleteOutcomeRecorder?.record(response.notFoundOnRetry ? .notFoundOnRetry : .deleted)
        }
    }

    /// Runs `operation` and returns, with its value, what each `DELETE` it sent through
    /// ``delete(_:)`` established, in the order they finished.
    ///
    /// Every method that deletes one resource with a `DELETE`, such as
    /// `deleteSubscription(packageName:productId:)` or
    /// `deleteListing(packageName:editId:language:)`, goes through ``delete(_:)``, so wrapping
    /// the call is how a caller learns whether Google confirmed the deletion or only answered
    /// `404` on a retry. Deletes made from child tasks of `operation` are recorded too. The edit
    /// deletions that ``withReadOnlyEdit(packageName:_:)``, ``withCommittedEdit(packageName:options:_:)``,
    /// and ``GooglePlayUploadService`` make on their own are not.
    ///
    /// - Parameter operation: The work whose deletes to record.
    /// - Returns: The value of `operation`, and one outcome per recorded `DELETE`.
    public static func recordingDeleteOutcomes<T>(
        _ operation: () async throws -> T
    ) async throws -> (value: T, outcomes: [GooglePlayDeleteOutcome]) {
        let recorder = DeleteOutcomeRecorder()
        let value = try await $deleteOutcomeRecorder.withValue(recorder) {
            try await operation()
        }
        return (value, recorder.outcomes)
    }

    /// Where ``delete(_:)`` reports its outcome, set by ``recordingDeleteOutcomes(_:)``.
    @TaskLocal static var deleteOutcomeRecorder: DeleteOutcomeRecorder?

    /// Performs a DELETE request and decodes its response, or returns `nil` when the body is
    /// empty. Retried on a transient failure, like every DELETE.
    ///
    /// For deletes that answer with what they removed, such as `edits.images.deleteall`. Unlike
    /// ``delete(_:)``, a `404` on a retry is not treated as success: the response body is the
    /// point of the call, and a retry cannot recover it.
    func deleteReturning<T: Decodable>(_ path: String) async throws -> T? {
        let request = try request("DELETE", path)
        let data = try await send(request)
        guard !Self.isBlank(data) else { return nil }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw GoogleAPIError.decodingFailed(path: Self.loggablePath(of: request), type: "\(T.self)", underlying: error)
        }
    }

    /// Uploads in-memory binary data to the Play media-upload endpoint.
    ///
    /// Prefer ``uploadFile(path:fileURL:contentType:)`` for artifacts on disk: this holds the whole
    /// payload in memory.
    public func uploadBinary(path: String, data: Data, contentType: String) async throws -> Data {
        var request = try await uploadRequest(path: path, contentType: contentType)
        request.setValue("\(data.count)", forHTTPHeaderField: "Content-Length")
        request.httpBody = data

        logger.info("Uploading \(data.count) bytes to \(path)")
        let (responseData, response) = try await responseData(for: request)
        return try Self.validateUpload(response: response, data: responseData, path: path)
    }

    /// Streams a file on disk to the Play media-upload endpoint.
    ///
    /// URLSession reads the file as it sends, so a multi-hundred-megabyte AAB never has to fit in
    /// memory — which matters most inside a long-running MCP server.
    public func uploadFile(path: String, fileURL: URL, contentType: String) async throws -> Data {
        try await uploadFile(path: path, fileURL: fileURL, contentType: contentType, query: "")
    }

    /// Streams a file to the media-upload endpoint, adding `query` (already percent-encoded,
    /// without a leading `&`) after `uploadType=media`. Never retried, like every upload.
    func uploadFile(path: String, fileURL: URL, contentType: String, query: String) async throws -> Data {
        let request = try await uploadRequest(path: path, contentType: contentType, query: query)

        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.intValue
        logger.info("Uploading \(size.map { "\($0) bytes" } ?? "file") from \(fileURL.lastPathComponent) to \(path)")
        let (responseData, response) = try await uploadData(for: request, fileURL: fileURL)
        return try Self.validateUpload(response: response, data: responseData, path: path)
    }

    // MARK: - Private

    /// An authorized `POST` to the media-upload endpoint, with no body attached yet.
    private func uploadRequest(path: String, contentType: String, query: String = "") async throws -> URLRequest {
        let extra = query.isEmpty ? "" : "&\(query)"
        guard let url = URL(string: "\(Self.uploadBaseURL)\(path)?uploadType=media\(extra)") else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: invalid upload URL for path '\(path)'")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(try await bearerToken())", forHTTPHeaderField: "Authorization")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        // 10 minutes: AAB uploads can be large.
        request.timeoutInterval = 600
        return request
    }

    private static func validateUpload(response: URLResponse, data: Data, path: String) throws -> Data {
        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw GoogleAPIError.uploadFailed(
                asset: path,
                reason: "HTTP \(status): \(String(data: data, encoding: .utf8) ?? "")"
            )
        }
        return data
    }

    private func bearerToken(for api: API = .publisher) async throws -> String {
        let provider = api == .reporting ? reportingTokenProvider : tokenProvider
        do { return try await provider() } catch let error as GoogleAPIError { throw error } catch {
            throw GoogleAPIError.apiError(statusCode: 0, body: "Token provider failed: \(error.localizedDescription)")
        }
    }

    private func encode<B: Encodable>(_ body: B) throws -> Data {
        do { return try JSONEncoder().encode(body) } catch {
            throw GoogleAPIError.invalidConfiguration(reason: "Could not encode request: \(error.localizedDescription)")
        }
    }

    private func responseData(for request: URLRequest) async throws -> (Data, URLResponse) {
        do { return try await session.cancellationSafeData(for: request) } catch {
            throw GoogleAPIError.apiError(
                statusCode: 0, body: "Request to \(Self.loggablePath(of: request)) failed: \(error.localizedDescription)")
        }
    }

    private func uploadData(for request: URLRequest, fileURL: URL) async throws -> (Data, URLResponse) {
        do { return try await session.cancellationSafeUpload(for: request, fromFile: fileURL) } catch {
            throw GoogleAPIError.uploadFailed(asset: fileURL.lastPathComponent, reason: error.localizedDescription)
        }
    }

    private func request(_ method: String, _ path: String, api: API = .publisher) throws -> URLRequest {
        guard let url = URL(string: "\(api.baseURL)\(path)") else {
            throw GoogleAPIError.invalidConfiguration(reason: "Google Play: invalid URL for path '\(Self.loggablePath(path))'")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        return request
    }

    private func request<B: Encodable>(
        _ method: String, _ path: String, body: B, api: API = .publisher
    ) throws -> URLRequest {
        var request = try request(method, path, api: api)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try encode(body)
        return request
    }

    private func perform<T: Decodable>(_ request: URLRequest, api: API = .publisher) async throws -> T {
        let data = try await send(request, api: api)
        do {
            return try JSONDecoder().decode(T.self, from: Self.decodableBody(data))
        } catch {
            throw GoogleAPIError.decodingFailed(path: Self.loggablePath(of: request), type: "\(T.self)", underlying: error)
        }
    }

    /// Whether `data` is empty or holds only JSON whitespace (space, tab, line feed, carriage
    /// return).
    static func isBlank(_ data: Data) -> Bool {
        data.allSatisfy { $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }
    }

    /// The bytes to decode from a 2xx response: the body itself, or `{}` when the body is blank.
    ///
    /// Google answers some list calls on an empty collection with a 2xx and no body at all,
    /// rather than `{}`. Decoding that as an empty object lets every list envelope, whose
    /// collection is optional, read as empty. A resource with required fields still fails to
    /// decode, so an empty answer to a single-resource read is reported, not hidden.
    static func decodableBody(_ data: Data) -> Data {
        isBlank(data) ? Data("{}".utf8) : data
    }

    /// Authorizes and sends a request, returning the body of a 2xx response.
    ///
    /// Idempotent methods (`GET`, `PUT`, `DELETE`) are retried under ``retryPolicy`` when Play
    /// answers with a transient status or the connection fails. Everything else is sent once.
    private func send(_ request: URLRequest, api: API = .publisher) async throws -> Data {
        try await send(request, api: api, notFoundOnRetryIsSuccess: false).data
    }

    /// What ``send(_:api:notFoundOnRetryIsSuccess:)`` returns: the body, and whether it was a
    /// `404` that a retry answered rather than a 2xx.
    private struct SentResponse {
        let data: Data
        let notFoundOnRetry: Bool
    }

    /// Authorizes and sends a request with retries, as ``send(_:api:)`` does.
    ///
    /// With `notFoundOnRetryIsSuccess` set, a `404` answered to a retry is returned rather than
    /// thrown, flagged as such: the first attempt may have applied with its response lost.
    private func send(
        _ request: URLRequest,
        api: API = .publisher,
        notFoundOnRetryIsSuccess: Bool
    ) async throws -> SentResponse {
        let method = request.httpMethod ?? "GET"
        let path = Self.loggablePath(of: request)
        let attempts = GooglePlayRetryPolicy.idempotentMethods.contains(method) ? max(1, retryPolicy.maxAttempts) : 1

        var attempt = 1
        while true {
            var authorized = request
            authorized.setValue("Bearer \(try await bearerToken(for: api))", forHTTPHeaderField: "Authorization")

            logger.debug("\(method) \(api.rawValue) \(path) (attempt \(attempt))")
            let outcome: Result<(Data, URLResponse), GoogleAPIError>
            do {
                outcome = .success(try await responseData(for: authorized))
            } catch {
                outcome = .failure(Self.asAPIError(error))
            }

            var retryAfter: String?
            let failure: GoogleAPIError
            switch outcome {
            case .success(let (data, response)):
                let http = response as? HTTPURLResponse
                logger.debug("\(method) \(api.rawValue) \(path) answered \(http?.statusCode ?? 0), \(data.count) bytes")
                if let http, attempt > 1, notFoundOnRetryIsSuccess, http.statusCode == 404 {
                    logger.info(
                        "\(method) \(path) returned 404 on retry; an earlier attempt deleted it, or it did not exist")
                    return SentResponse(data: data, notFoundOnRetry: true)
                }
                do {
                    try Self.validate(response: response, data: data, path: path)
                    return SentResponse(data: data, notFoundOnRetry: false)
                } catch {
                    failure = Self.asAPIError(error)
                    retryAfter = http?.value(forHTTPHeaderField: "Retry-After")
                }
            case .failure(let error):
                failure = error
            }

            guard attempt < attempts, GooglePlayRetryPolicy.isTransient(failure), !Task.isCancelled else {
                logger.error("\(method) \(api.rawValue) \(path) failed with status \(Self.statusCode(of: failure))")
                throw api == .reporting ? Self.withReportingGuidance(failure) : failure
            }
            let delay = retryPolicy.delay(afterAttempt: attempt, retryAfter: retryAfter)
            logger.info("\(method) \(path) failed transiently (attempt \(attempt) of \(attempts)); retrying in \(delay)")
            try? await Task.sleep(for: delay)
            if Task.isCancelled { throw failure }
            attempt += 1
        }
    }

    private static func asAPIError(_ error: any Error) -> GoogleAPIError {
        error as? GoogleAPIError ?? .apiError(statusCode: 0, body: error.localizedDescription)
    }

    private static func statusCode(of error: GoogleAPIError) -> Int {
        if case .apiError(let status, _) = error { return status }
        return 0
    }

    /// The path segments whose next segment identifies a customer's purchase or a person: a
    /// purchase token (`tokens/`), an order id (`orders/`), an external transaction id
    /// (`externalTransactions/`), or a developer account user's email address (`users/`).
    static let redactedPathPrefixes: Set<String> = ["tokens", "orders", "externalTransactions", "users"]

    /// The custom methods kept after a redacted segment, so a log still says which action ran.
    /// Only these are kept: anything else after a `:` could be part of the identifier.
    static let loggableCustomMethods: Set<String> = [
        "refund", "reviewrefund", "acknowledge", "consume", "cancel", "defer", "revoke",
        "activateOfferTargeting", "deactivateOfferTargeting", "schedulePlanTransition", "cancelPlanTransition",
    ]

    /// A request path safe to log or put in an error.
    ///
    /// The segment after `tokens/`, `orders/`, or `externalTransactions/` identifies a customer's
    /// purchase, and the one after `users/` is an email address, so it is replaced by `…`, keeping
    /// only a known custom method such as `:refund`.
    /// A query string, if any, is dropped: it can carry order ids (`orders:batchGet`). Pass the
    /// path percent-encoded, as ``loggablePath(of:)`` does, so an encoded `/` inside an identifier
    /// cannot split it into segments that escape redaction. Each segment is compared to the
    /// prefixes after percent-decoding, as Google routes it, so `%74okens` is `tokens`; the
    /// comparison is case-sensitive, like Google's routes.
    static func loggablePath(_ path: String) -> String {
        let withoutQuery = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        var segments = withoutQuery.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for index in segments.indices.dropLast()
        where redactedPathPrefixes.contains(segments[index].removingPercentEncoding ?? segments[index]) {
            let segment = segments[index + 1]
            var method = ""
            if let colon = segment.lastIndex(of: ":"), loggableCustomMethods.contains(String(segment[segment.index(after: colon)...])) {
                method = String(segment[colon...])
            }
            segments[index + 1] = "…" + method
        }
        return segments.joined(separator: "/")
    }

    /// The loggable form of `request`'s path, read percent-encoded.
    static func loggablePath(of request: URLRequest) -> String {
        let encoded = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath }
        return loggablePath(encoded ?? "")
    }

    /// Adds what an agent or operator can do about a Reporting API refusal to Google's message.
    ///
    /// A `403` from the Reporting API almost always means setup rather than a bug: the API is not
    /// enabled for the service account's Cloud project, the account lacks Play Console access to
    /// the app's quality data, or the token was minted without the reporting scope. The exception
    /// is a resource Google offers only to games, which it refuses for any other app however the
    /// setup is done; that refusal says so instead.
    static func withReportingGuidance(_ error: GoogleAPIError) -> GoogleAPIError {
        guard case .apiError(let status, let body) = error else { return error }
        let message = googleMessage(from: body)
        let gamesOnly = message.lowercased().contains(reportingGamesOnlyMarker)
        let guidance: String
        switch status {
        case 401 where gamesOnly, 403 where gamesOnly:
            guidance = """
                Google offers this metric set only for apps categorised as games in Play Console, so \
                it cannot be read for this app. This is not a setup problem; the other metric sets \
                are unaffected.
                """
        case 401, 403:
            guidance = """
                The Play Developer Reporting API refused the request. Check that the Google Play \
                Developer Reporting API (playdeveloperreporting.googleapis.com) is enabled in the \
                service account's Google Cloud project, and that the service account is invited in \
                Play Console (Users and permissions) with the "View app information (read-only)" \
                permission for this app. Tokens must carry the \
                https://www.googleapis.com/auth/playdeveloperreporting scope. New grants can take \
                hours to apply.
                """
        case 404:
            guidance = """
                The Play Developer Reporting API found no such resource. Check the package name; an \
                app the service account cannot see, or one with no vitals data yet, can also answer 404.
                """
        default:
            return error
        }
        return .apiError(statusCode: status, body: "\(message) — \(guidance)")
    }

    /// The stable part of Google's refusal of a Reporting API resource offered only to games,
    /// such as `slowRenderingRateMetricSet resource is only accessible to games`, lowercased.
    static let reportingGamesOnlyMarker = "only accessible to games"

    /// Google's `error.message` (and `error.status`) from its JSON error envelope, or the raw
    /// body when it is not one.
    static func googleMessage(from body: String) -> String {
        guard let data = body.data(using: .utf8),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let error = root["error"] as? [String: Any],
            let message = error["message"] as? String
        else {
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "(empty response)" : trimmed
        }
        if let status = error["status"] as? String {
            return "\(message) (\(status))"
        }
        return message
    }

    private static func validate(response: URLResponse, data: Data, path: String) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw GoogleAPIError.apiError(statusCode: 0, body: "No HTTP response received for '\(path)'")
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw GoogleAPIError.apiError(
                statusCode: httpResponse.statusCode,
                body: String(data: data, encoding: .utf8) ?? "(empty)"
            )
        }
    }
}

/// What a `DELETE` that did not throw established about the resource it addressed.
///
/// Read it with ``GooglePlayClient/recordingDeleteOutcomes(_:)``.
public enum GooglePlayDeleteOutcome: String, Codable, Sendable, Equatable, CaseIterable {
    /// Google answered the `DELETE` with a 2xx: this request deleted the resource.
    case deleted
    /// An attempt failed transiently and a retry answered `404`. Either the failed attempt deleted
    /// the resource and only its response was lost, or the resource never existed; Google's
    /// answers cannot tell the two apart. Either way nothing is there now.
    case notFoundOnRetry
}

/// Collects the outcomes of the deletes made inside one
/// ``GooglePlayClient/recordingDeleteOutcomes(_:)`` call.
final class DeleteOutcomeRecorder: Sendable {
    private let recorded = Mutex<[GooglePlayDeleteOutcome]>([])

    /// Every outcome recorded so far, in order.
    var outcomes: [GooglePlayDeleteOutcome] {
        recorded.withLock { $0 }
    }

    /// Adds one outcome.
    func record(_ outcome: GooglePlayDeleteOutcome) {
        recorded.withLock { $0.append(outcome) }
    }
}

extension GooglePlayClient {
    /// Sets the `Authorization` header on a request, exposed so callers assembling their own
    /// requests (for an endpoint this package does not wrap yet) do not have to re-derive the
    /// token flow.
    public func authorized(_ request: URLRequest) async throws -> URLRequest {
        var request = request
        request.setValue("Bearer \(try await bearerToken())", forHTTPHeaderField: "Authorization")
        return request
    }
}
