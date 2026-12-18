# google-play-store-mcp

Swift clients for Google service-account authentication, the Google Play Developer API, and the Play
Developer Reporting API (Android vitals), plus an MCP server for Play release state and stability. The libraries run on macOS 26 or later and Linux; the server is read-only by
default.

| Product | Purpose |
|---|---|
| `GoogleAuthKit` | Service-account JWT and OAuth2 exchange, plus Workload Identity Federation for Google APIs. |
| `GooglePlayKit` | Play Developer API client for tracks, rollouts, promotion, artifacts (generated and system APKs and their downloads, deobfuscation and expansion files, externally hosted APKs, internal app sharing), app recovery, device tier configs, reviews and replies, releases, store listings and images, app details, testers, country availability, Data safety, the product catalog (subscriptions, base plans, offers, one-time products, in-app products, regional price conversion), orders, purchases, voided purchases, refunds, and external transactions, and developer account users, permission grants, and self-hosted Cloud KMS app signing, plus a Reporting API client for crash and ANR rates, error clusters and reports, and anomalies. |
| `google-play-store-mcp` | MCP server exposing Play reads, release artifacts and device tooling, store presence, the product catalog, orders and purchases, developer account users, Android vitals, a raw read passthrough, and optional release, artifact, app recovery, store listing, and product catalog writes and APK downloads, plus purchase writes and account administration. `GOOGLE_PLAY_ENABLE_WRITES` is the only setting that turns writes on, and the service account's Play Console permissions limit what Google accepts. |

## Quick start

1. [Create a service account with Play Console access](guides/server-setup.md#service-account-setup).
2. Build and register the server:

   ```bash
   swift build -c release --product google-play-store-mcp
   scripts/install-mcp.sh --service-account-path /path/to/service-account.json
   ```

3. Ask your agent: “What's live on production for `com.example.app`, and how are reviews and crash rates for the new version?”

Write tools appear only when `GOOGLE_PLAY_ENABLE_WRITES=1`, and what they can change is limited by the
permissions the service account holds in Play Console. See the [tool catalog](guides/tools.md#tool-catalog)
for what the server can do and how each tool has been verified.

[API documentation (DocC)](https://shipitswifty.github.io/google-play-store-mcp/) covers both libraries.

## Guides

| Guide | Contents |
|---|---|
| [Libraries](guides/library.md) | SwiftPM installation, API examples, edit lifecycle, errors, and test setup. |
| [Server setup](guides/server-setup.md) | Service account permissions, credentials, client registration, plugin, and troubleshooting. |
| [MCP tools](guides/tools.md) | Tool catalog, live verification status, Play API limits, and example prompts. |
| [Development and releases](guides/development.md) | Build, tests, coverage, smoke test, and release workflow. |
| [Claude directory and MCP 2.0](guides/claude-directory.md) | Plugin submission, supported Claude surfaces, protocol support, and hosted connector work. |
| [Privacy policy](guides/privacy.md) and [Terms of service](guides/terms.md) | What the software does with your data, and the terms of use. |

## License

MIT — see [LICENSE](LICENSE).
