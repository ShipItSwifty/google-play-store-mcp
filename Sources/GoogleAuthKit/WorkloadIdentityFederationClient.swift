import Foundation
import Logging

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Exchanges a GitHub Actions OIDC token for a short-lived Google Cloud access token via
/// Workload Identity Federation — no service-account key ever exists on disk or in CI secrets.
///
/// This is the required alternative wherever an organization enforces the
/// `iam.disableServiceAccountKeyCreation` org policy (Google's own "Secure by Default"
/// recommendation), since the JSON-key flow depends on a downloadable key that policy blocks
/// from ever being created.
///
/// ## The three-step exchange
/// Mirrors what `google-github-actions/auth` does under the hood, done natively so a caller
/// depends on nothing beyond the GitHub Actions OIDC provider and standard Google APIs:
/// 1. Fetch a GitHub Actions OIDC ID token, audience-bound to the workload identity provider.
/// 2. Exchange it at Google's STS endpoint for a federated access token scoped to the pool.
/// 3. Use the federated token to impersonate the target service account via the IAM
///    Credentials API, producing an access token with the requested scope (`cloud-platform`
///    by default, `androidpublisher` for the Play Developer API).
///
/// ## Usage
/// ```swift
/// let wif = WorkloadIdentityFederationClient(
///     provider: "projects/123456789/locations/global/workloadIdentityPools/github-actions/providers/github",
///     serviceAccountEmail: "ci@example.iam.gserviceaccount.com")
/// let token = try await wif.cachedOrNewToken()
/// ```
///
/// Requires `permissions: { id-token: write }` on the calling GitHub Actions job — without it,
/// `ACTIONS_ID_TOKEN_REQUEST_URL`/`ACTIONS_ID_TOKEN_REQUEST_TOKEN` are not set and step 1 throws.
/// The calling identity also needs `roles/iam.workloadIdentityUser` on the target service
/// account, scoped to the specific GitHub repository — not just pool membership — or step 3
/// fails with a permission-denied error.
public actor WorkloadIdentityFederationClient: Sendable {

    /// Resource name of the workload identity pool provider, e.g.
    /// `projects/123/locations/global/workloadIdentityPools/github-actions/providers/github`.
    private let provider: String

    /// Email of the service account to impersonate after the federated token is issued.
    private let serviceAccountEmail: String

    /// The OAuth2 scope requested for the impersonated token.
    private let scope: GoogleServiceAccountJWTGenerator.Scope

    /// The raw request/response transport. Matches `URLSession.data(for:)`'s signature exactly,
    /// so production code just wraps a session while tests can inject a closure directly —
    /// deterministic, and independent of any shared URLProtocol-based HTTP mocking (and its
    /// cross-suite session-routing behavior, which is unreliable on Linux for concurrently
    /// running test suites).
    private let transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let logger = Logger(label: "GoogleAuthKit.WorkloadIdentityFederation")

    private var cachedToken: String?
    private var tokenExpiresAt: Date?
    /// The exchange currently running, shared by every caller that arrives while it runs.
    private var refresh: Task<String, any Error>?

    /// Creates a `WorkloadIdentityFederationClient`.
    ///
    /// - Parameters:
    ///   - provider: The workload identity pool provider's full resource name.
    ///   - serviceAccountEmail: The service account to impersonate.
    ///   - scope: The scope of the impersonated token. Defaults to
    ///     ``GoogleServiceAccountJWTGenerator/Scope/cloudPlatform``; pass
    ///     ``GoogleServiceAccountJWTGenerator/Scope/androidPublisher`` to call the Play
    ///     Developer API, which does not accept `cloud-platform` tokens.
    ///   - session: The session the token exchanges are sent through; defaults to `.shared`.
    ///  On Linux (swift-corelibs-foundation) its delegate queue must be serial, as it is for
    ///  `URLSession.shared` and a session from `URLSession(configuration:)`; with a concurrent
    ///  delegate queue, Foundation can terminate the process when a request is cancelled as it
    ///  completes. Apple platforms are not affected.
    public init(
        provider: String,
        serviceAccountEmail: String,
        scope: GoogleServiceAccountJWTGenerator.Scope = .cloudPlatform,
        session: URLSession = .shared
    ) {
        self.provider = provider
        self.serviceAccountEmail = serviceAccountEmail
        self.scope = scope
        self.transport = { request in try await session.cancellationSafeData(for: request) }
    }

    /// Creates a client with an injected transport, bypassing `URLSession` entirely.
    ///
    /// Intended for tests: a plain closure is a fully deterministic test double, with no
    /// dependency on `URLProtocol` registration or session-scoped routing.
    public init(
        provider: String,
        serviceAccountEmail: String,
        scope: GoogleServiceAccountJWTGenerator.Scope = .cloudPlatform,
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) {
        self.provider = provider
        self.serviceAccountEmail = serviceAccountEmail
        self.scope = scope
        self.transport = transport
    }

    /// Returns a valid access token, reusing the cached token if it has more than 60s left.
    ///
    /// Concurrent callers that miss the cache share one exchange instead of each running all
    /// three legs.
    public func cachedOrNewToken() async throws -> String {
        let now = Date()
        if let token = cachedToken, let expiry = tokenExpiresAt, expiry.timeIntervalSince(now) > 60 {
            return token
        }
        if let refresh {
            return try await refresh.value
        }
        let task = Task { try await self.fetchNewToken() }
        refresh = task
        defer { refresh = nil }
        return try await task.value
    }

    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do { return try await transport(request) } catch let error as GoogleAPIError { throw error } catch {
            throw GoogleAPIError.apiError(statusCode: 0, body: "Authentication request failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Private

    private func fetchNewToken() async throws -> String {
        logger.info("Exchanging GitHub Actions OIDC token for Google credentials via \(provider)")
        let githubToken = try await fetchGitHubActionsIDToken()
        let federatedToken = try await exchangeForFederatedToken(githubToken: githubToken)
        let (accessToken, expiresAt) = try await impersonateServiceAccount(federatedToken: federatedToken)
        cachedToken = accessToken
        tokenExpiresAt = expiresAt
        logger.info("Impersonated \(serviceAccountEmail), token expires at \(expiresAt)")
        return accessToken
    }

    /// Step 1: fetch a GitHub Actions OIDC ID token audience-bound to this WIF provider.
    private func fetchGitHubActionsIDToken() async throws -> String {
        let environment = ProcessInfo.processInfo.environment
        guard let requestURLString = environment["ACTIONS_ID_TOKEN_REQUEST_URL"], !requestURLString.isEmpty,
            let requestToken = environment["ACTIONS_ID_TOKEN_REQUEST_TOKEN"], !requestToken.isEmpty
        else {
            throw GoogleAPIError.invalidConfiguration(
                reason: """
                    workload-identity-federation: ACTIONS_ID_TOKEN_REQUEST_URL / ACTIONS_ID_TOKEN_REQUEST_TOKEN \
                    are not set. Add `permissions: { id-token: write }` to the calling GitHub Actions job.
                    """
            )
        }

        guard var components = URLComponents(string: requestURLString) else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "workload-identity-federation: invalid ACTIONS_ID_TOKEN_REQUEST_URL")
        }
        var query = components.queryItems ?? []
        query.append(URLQueryItem(name: "audience", value: audience))
        components.queryItems = query
        guard let url = components.url else {
            throw GoogleAPIError.invalidConfiguration(
                reason: "workload-identity-federation: could not build the GitHub Actions ID token request URL")
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(requestToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw GoogleAPIError.apiError(
                statusCode: status,
                body: "fetching the GitHub Actions OIDC token: \(String(data: data, encoding: .utf8) ?? "")"
            )
        }

        struct TokenEnvelope: Decodable { let value: String }
        do {
            return try JSONDecoder().decode(TokenEnvelope.self, from: data).value
        } catch {
            throw GoogleAPIError.decodingFailed(
                path: "github-actions-oidc-token", type: "TokenEnvelope", underlying: error)
        }
    }

    /// Step 2: exchange the GitHub token at Google's STS endpoint for a federated access token.
    private func exchangeForFederatedToken(githubToken: String) async throws -> String {
        guard let url = URL(string: "https://sts.googleapis.com/v1/token") else {
            throw GoogleAPIError.invalidConfiguration(reason: "workload-identity-federation: invalid STS URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            STSTokenRequest(
                audience: audience,
                grantType: "urn:ietf:params:oauth:grant-type:token-exchange",
                requestedTokenType: "urn:ietf:params:oauth:token-type:access_token",
                scope: "https://www.googleapis.com/auth/cloud-platform",
                subjectTokenType: "urn:ietf:params:oauth:token-type:jwt",
                subjectToken: githubToken
            ))

        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw GoogleAPIError.apiError(statusCode: status, body: String(data: data, encoding: .utf8) ?? "")
        }
        do {
            return try JSONDecoder().decode(GoogleOAuth2TokenResponse.self, from: data).accessToken
        } catch {
            throw GoogleAPIError.decodingFailed(
                path: "sts.googleapis.com/v1/token", type: "GoogleOAuth2TokenResponse", underlying: error)
        }
    }

    /// Step 3: impersonate the target service account via the IAM Credentials API.
    private func impersonateServiceAccount(federatedToken: String) async throws -> (String, Date) {
        let endpoint = """
            https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/\
            \(serviceAccountEmail):generateAccessToken
            """
        guard let url = URL(string: endpoint) else {
            throw GoogleAPIError.invalidConfiguration(reason: "workload-identity-federation: invalid IAM Credentials URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(federatedToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            GenerateAccessTokenRequest(scope: [scope.rawValue]))

        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(data: data, encoding: .utf8) ?? ""
            throw GoogleAPIError.apiError(
                statusCode: status,
                body: """
                    \(body) — check that this GitHub repository is bound to \
                    roles/iam.workloadIdentityUser on \(serviceAccountEmail)
                    """
            )
        }

        let decoded: GenerateAccessTokenResponse
        do {
            decoded = try JSONDecoder().decode(GenerateAccessTokenResponse.self, from: data)
        } catch {
            throw GoogleAPIError.decodingFailed(
                path: "iamcredentials.googleapis.com:generateAccessToken",
                type: "GenerateAccessTokenResponse",
                underlying: error
            )
        }
        guard let expiresAt = ISO8601DateFormatter().date(from: decoded.expireTime) else {
            throw GoogleAPIError.uploadFailed(
                asset: "iamcredentials.googleapis.com:generateAccessToken",
                reason: "could not parse expireTime '\(decoded.expireTime)'")
        }
        return (decoded.accessToken, expiresAt)
    }

    /// Google's STS audience convention for a workload identity pool provider.
    private var audience: String { "//iam.googleapis.com/\(provider)" }

    // MARK: - Request/response bodies

    private struct STSTokenRequest: Encodable {
        let audience: String
        let grantType: String
        let requestedTokenType: String
        let scope: String
        let subjectTokenType: String
        let subjectToken: String

        enum CodingKeys: String, CodingKey {
            case audience
            case grantType = "grant_type"
            case requestedTokenType = "requested_token_type"
            case scope
            case subjectTokenType = "subject_token_type"
            case subjectToken = "subject_token"
        }
    }

    private struct GenerateAccessTokenRequest: Encodable {
        let scope: [String]
    }

    private struct GenerateAccessTokenResponse: Decodable {
        let accessToken: String
        let expireTime: String
    }
}
