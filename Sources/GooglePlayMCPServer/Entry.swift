import Foundation
import GoogleAuthKit
import GooglePlayKit
import GooglePlayMCPSDK
import Logging

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The server's version, reported over MCP and by `--version`.
enum GooglePlayMCPVersion {
    static let current = "0.1.0"
}

/// MCP server exposing the Google Play Developer API — tracks and staged rollouts, uploaded
/// bundles and APKs, and recent user reviews — and the Play Developer Reporting API's Android
/// vitals, plus gated write tools for releasing and controlling a rollout.
///
/// The server performs no analysis of its own; it is driven by an AI agent (the MCP host),
/// which calls these tools to gather state and reason about a release.
///
/// Credentials are read from the environment: `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON` (raw JSON),
/// `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON_PATH`, or `GOOGLE_APPLICATION_CREDENTIALS`.
@main
struct GooglePlayMCP {
    static func main() async throws {
        switch CLIMode(arguments: CommandLine.arguments) {
        case .version:
            print(GooglePlayMCPVersion.current)
            return
        case .help:
            print(Self.usage)
            return
        case .serve:
            break
        }

        var log = Logger(label: "google-play-store-mcp")
        log.logLevel = .info

        let capabilities = PlayTools.enabledCapabilities()

        // One client for the life of the process, so its OAuth2 token is reused across calls.
        let clients = CachedClientProvider(Self.makeClient)

        let server = await makeServer(
            capabilities: capabilities,
            defaultPackageName: PlayTools.defaultPackageName(),
            clientProvider: { try clients.client() }
        )

        let transport = StdioTransport(logger: log)
        try await server.start(transport: transport)
        let switches = PlayTools.Capability.allCases.map { "\($0.rawValue) \(capabilities.contains($0) ? "on" : "off")" }
        log.info("google-play-store-mcp ready on stdio (\(switches.joined(separator: ", ")))")

        // Blocks while the transport runs the stdio read loop, and returns once the client closes
        // it — so the process exits with its host instead of lingering.
        await server.waitUntilCompleted()
    }

    /// Shared registration for the executable and the wire-protocol checks.
    ///
    /// The server answers both protocol eras: self-contained `2026-07-28` requests, and the
    /// `initialize` handshake of earlier revisions. `.strict` holds legacy clients to that
    /// handshake before ordinary requests.
    ///
    /// - Parameter capabilities: The switches that are on; see ``PlayTools/Capability``.
    static func makeServer(
        capabilities: Set<PlayTools.Capability>,
        defaultPackageName: String? = nil,
        clientProvider: @escaping PlayTools.ClientProvider
    ) async -> Server {
        let server = Server(
            name: "google-play-store-mcp",
            version: GooglePlayMCPVersion.current,
            title: "Google Play",
            instructions: Self.instructions(capabilities: capabilities, defaultPackageName: defaultPackageName),
            capabilities: .init(tools: .init(listChanged: false)),
            configuration: .strict
        )

        await server.withMethodHandler(ListTools.self) { _ in
            .init(tools: PlayTools.specs(enabled: capabilities).map(\.tool))
        }

        await server.withMethodHandler(CallTool.self) { params in
            do {
                return try await PlayTools.call(
                    name: params.name,
                    arguments: params.arguments ?? [:],
                    capabilities: capabilities,
                    defaultPackageName: defaultPackageName,
                    clientProvider: clientProvider
                )
            } catch is CancellationError {
                // A cancelled call gets no result; reporting it as a tool error would answer a
                // request the client has already abandoned.
                throw CancellationError()
            } catch let error as GoogleAPIError {
                try Task.checkCancellation()
                return .init(content: [.plainText("Google Play error: \(error.localizedDescription)")], isError: true)
            } catch {
                try Task.checkCancellation()
                return .init(content: [.plainText("Error: \(error.localizedDescription)")], isError: true)
            }
        }

        return server
    }

    /// Builds an authenticated client from the environment.
    ///
    /// Resolved per call rather than at startup so a credential problem is reported as a tool
    /// error the agent can read, instead of the server failing to launch with no visible reason.
    @Sendable
    static func makeClient() throws -> GooglePlayClient {
        guard let credentials = try GoogleServiceAccountCredentials.fromEnvironment() else {
            throw GoogleAPIError.invalidConfiguration(
                reason: """
                    No Google Play credentials found. Set GOOGLE_PLAY_SERVICE_ACCOUNT_JSON (raw JSON), \
                    GOOGLE_PLAY_SERVICE_ACCOUNT_JSON_PATH, or GOOGLE_APPLICATION_CREDENTIALS to a \
                    service account key with Play Developer API access.
                    """
            )
        }
        return GooglePlayClient(credentials: credentials)
    }

    /// Guidance sent to the host in the `initialize` and `server/discover` responses, which most
    /// hosts fold into the agent's context. It carries what the tool descriptions cannot: how the
    /// tools fit together, and the Play API constraints an agent would otherwise learn by failing
    /// a call.
    static func instructions(writesEnabled: Bool, defaultPackageName: String? = nil) -> String {
        instructions(capabilities: PlayTools.capabilities(writesEnabled: writesEnabled), defaultPackageName: defaultPackageName)
    }

    /// The instructions for a server with `capabilities` on.
    static func instructions(capabilities: Set<PlayTools.Capability>, defaultPackageName: String? = nil) -> String {
        let writesEnabled = capabilities.contains(.writes)
        let purchaseWrites =
            writesEnabled && capabilities.contains(.purchaseWrites)
            ? """
            Purchase writes are ENABLED and move real money: play_manage_order, play_manage_product_purchase, \
            play_manage_subscription_purchase, play_manage_subscriber_plan, and play_manage_external_transaction \
            refund, revoke, cancel, defer, acknowledge, consume, or report at once, with no undo. Use them only \
            on an explicit user request that names the order or purchase, one per call; read it first and pass \
            confirm only after the user agrees to that exact action.
            """
            : """
            Purchase, order, and refund writes are disabled; they need both GOOGLE_PLAY_ENABLE_WRITES and \
            GOOGLE_PLAY_ENABLE_PURCHASE_WRITES. If the user asks for a refund or cancellation, say so rather \
            than looking for a workaround.
            """
        let accountAdmin =
            writesEnabled && capabilities.contains(.accountAdmin)
            ? """
            Account administration is ENABLED and decides who can reach the Play Console and ship: \
            play_manage_user (invite, change, remove users), play_manage_user_grant (per-app permissions), and \
            play_manage_app_signing (self-hosted Cloud KMS signing keys only) apply at once, with no undo. Act only \
            when the user explicitly asks and names the person or app; read play_list_users first, pass confirm \
            only after the user agrees to that exact change, and never remove or demote the service account this \
            server runs as.
            """
            : """
            User, permission, and app signing changes are disabled; they need both GOOGLE_PLAY_ENABLE_WRITES and \
            GOOGLE_PLAY_ENABLE_ACCOUNT_ADMIN. If the user asks for one, say so rather than looking for a workaround.
            """
        let writes =
            writesEnabled
            ? """
            Write tools are ENABLED and act on real users. Before any write, read the current state \
            with play_get_track and confirm the package, track, and fraction with the user. \
            userFraction is exclusive (0 < f < 1); reach 100% with play_complete_rollout, not 1.0. \
            Play rejects lowering a rollout fraction; use play_halt_rollout, then play_resume_rollout. \
            Use play_promote_release to move a tested build between tracks without re-uploading. \
            Commits fail by default when the app already has changes in Play review; pass \
            changesInReviewBehavior=cancelInReviewAndSubmit only after the user agrees to cancel that \
            review. Replies from play_reply_to_review are public and immediate; show the exact text first.
            Store listing writes each commit one edit and go to Play review: put every language in one \
            play_update_listings body instead of one call per language, and replace screenshots with \
            play_upload_images replaceExisting rather than deleting first. Deleting every listing or every \
            image of a type needs confirmDeleteAll. play_set_track_testers replaces the whole group list. \
            play_upload_data_safety_labels replaces the whole Data safety declaration.
            Product catalog writes (play_manage_subscription, play_manage_base_plan, \
            play_manage_subscription_offer, play_manage_one_time_product, play_manage_purchase_options, \
            play_manage_one_time_product_offer, play_manage_in_app_product) are not edit-scoped: each \
            takes effect immediately, with no commit and no undo. Read the item first, show the user the \
            change, and pass confirmDelete, confirmCancel, or confirmPriceMigration only after they agree.
            play_upload_deobfuscation_file attaches a mapping or native symbols to an uploaded version. \
            play_upload_internal_sharing_artifact returns a link anyone holding it can install from. \
            play_manage_app_recovery deploy, cancel, and addTargeting reach users' devices at once: pass \
            confirm only after the user agrees. play_download_apk writes an APK to a local path the user names.
            """
            : """
            Write tools are disabled (GOOGLE_PLAY_ENABLE_WRITES is unset), so every tool is read-only. \
            If the user asks to release or change a rollout, tell them to enable writes rather than \
            looking for a workaround.
            """
        // A configured default that is not a package name is never repeated here: every call that
        // relies on it fails instead, naming the variable.
        let package =
            switch defaultPackageName {
            case let name? where ToolArguments.isValidPackageName(name):
                "Every tool takes the app's packageName; when omitted it defaults to \(name)."
            case .some:
                """
                Every tool takes the app's packageName (e.g. com.example.app). GOOGLE_PLAY_PACKAGE_NAME is \
                set but is not a valid package name, so pass packageName on every call.
                """
            case nil:
                "Every tool takes the app's packageName (e.g. com.example.app)."
            }
        return """
            Google Play Developer API tools. \(package)
            Start with play_release_overview: it returns tracks, rollout fractions, bundles, and APKs in one \
            call (pass limit to see only the newest artifacts). Use play_get_track when only one track \
            matters. Each edit-scoped read opens and deletes a throwaway Play edit, so prefer one overview \
            call over several list calls. play_list_track_releases says whether a track's releases are in \
            review, approved, or published without opening an edit.
            Release artifacts: play_list_generated_apks lists the APKs Play built from a bundle with their \
            download ids; play_list_system_apk_variants, play_list_device_tier_configs, \
            play_list_app_recoveries, and play_get_expansion_files cover the rest.
            play_list_reviews only covers roughly the last 7 days; say so when summarizing sentiment. Use its \
            minStars, maxStars, appVersionCode, and unrepliedOnly filters instead of fetching everything.
            Stability comes from the Play Developer Reporting API: before advancing, resuming, or completing \
            a rollout, call play_vitals_overview with the rolling versionCode and compare it with the \
            version it replaces. play_list_error_issues then play_list_error_reports show what is crashing \
            or hanging; play_query_vitals_metric covers the other vitals and breakdowns; \
            play_list_vitals_anomalies lists regressions Google flagged. Vitals lag a day or two.
            Store presence: play_store_listing_overview returns app details, every localized listing, and \
            image counts per language in one call (pass language for one listing uncut); play_list_images \
            gives image ids; play_get_track_audience shows a track's tester Google Groups and countries.
            Product catalog: play_list_subscriptions (base plans, prices, offer counts), \
            play_list_subscription_offers, play_list_one_time_products, and play_list_one_time_product_offers \
            summarize; structuredContent has every price. Read one-time products with \
            play_list_one_time_products first; play_list_in_app_products uses the older inappproducts API, \
            which Google may have switched off for the app. play_convert_region_prices converts one price \
            to every region. Catalog calls are not edit-scoped and open no edit.
            Purchases: play_get_orders (one or several order ids), play_get_product_purchase and \
            play_get_subscription_purchase (by purchase token), play_list_voided_purchases (refunds and \
            chargebacks, at most 30 days back), and play_get_external_transaction. They return customer \
            purchase data: look up only the orders or purchases the user names.
            Account users: play_list_users lists who has access to a developer account (the id after \
            /developers/ in a Play Console URL) with account-wide and per-app permissions; it returns the \
            team's email addresses.
            play_api_get is a raw GET for reads no typed tool covers; prefer the typed tools.
            Data safety is write-only in the Play API; it cannot be read back or verified here.
            \(writes)
            \(purchaseWrites)
            \(accountAdmin)
            """
    }

    static let usage = """
        google-play-store-mcp — MCP server for the Google Play Developer API
        (tracks, staged rollouts, uploaded bundles and APKs, generated and system APKs,
        deobfuscation and expansion files, internal app sharing, app recovery, device tier
        configs, user reviews, store listings and images, app details, track testers and countries, subscriptions, one-time
        products, offers, regional pricing, orders, purchases, voided purchases,
        external transactions, and developer account users and permissions) and the Play
        Developer Reporting API (Android vitals: crash and ANR rates, error clusters).

        USAGE:
          google-play-store-mcp             Start the MCP server on stdio (default).
          google-play-store-mcp --version   Print the version and exit.
          google-play-store-mcp --help      Print this help and exit.

        Credentials are read from the environment, in priority order:
          GOOGLE_PLAY_SERVICE_ACCOUNT_JSON        Raw service account key JSON.
          GOOGLE_PLAY_SERVICE_ACCOUNT_JSON_PATH   Path to the key file.
          GOOGLE_APPLICATION_CREDENTIALS          Path to the key file (Google-wide convention).

        Optional: GOOGLE_PLAY_PACKAGE_NAME sets the package used when a tool call omits
        packageName. An explicit packageName argument always wins.

        Optional: GOOGLE_PLAY_ENABLE_WRITES=1 additionally advertises the write tools
        (upload and release, promote between tracks, update, halt, resume, or complete a
        staged rollout, reply to reviews, upload Data safety labels, change store listings,
        listing images, app details, and track testers).
        Unset, every advertised tool is read-only.

        Optional: GOOGLE_PLAY_ENABLE_PURCHASE_WRITES=1, together with
        GOOGLE_PLAY_ENABLE_WRITES=1, also advertises the purchase write tools (refund
        orders, revoke, cancel, or defer subscriptions, acknowledge or consume purchases,
        change subscribers' plans and offers, report external transactions). Neither
        switch alone enables them.

        Optional: GOOGLE_PLAY_ENABLE_ACCOUNT_ADMIN=1, together with
        GOOGLE_PLAY_ENABLE_WRITES=1, also advertises the account administration tools
        (invite, change, or remove developer account users, change their per-app
        permissions, enroll an app or rotate its key with a self-hosted Cloud KMS
        signing key). Neither switch alone enables them.
        """
}

/// How the process was invoked.
enum CLIMode {
    case serve
    case version
    case help

    init(arguments: [String]) {
        let flags = Set(arguments.dropFirst())
        if !flags.isDisjoint(with: ["--version", "-v"]) {
            self = .version
        } else if !flags.isDisjoint(with: ["--help", "-h"]) {
            self = .help
        } else {
            self = .serve
        }
    }
}
