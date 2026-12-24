# Set up the MCP server

## Service account setup

The server authenticates as a Google Cloud service account that has been invited into your Play
Console account. You do this once per developer account.

1. **Google Cloud:** in any project, enable the **Google Play Android Developer API**
   (`androidpublisher.googleapis.com`). For the vitals tools (`play_vitals_overview`,
   `play_query_vitals_metric`, `play_list_error_issues`, `play_list_error_reports`,
   `play_list_vitals_anomalies`, and `play_api_get` with `api: reporting`), also enable the
   **Google Play Developer Reporting API** (`playdeveloperreporting.googleapis.com`) in the same
   project.
2. **Google Cloud:** create a service account in that project (it needs no IAM roles), then under
   **Keys → Add key → JSON** download its key file. Treat that file as a secret.
3. **Play Console:** open **Users and permissions → Invite new users**, enter the service account's
   email (`…@….iam.gserviceaccount.com`), and grant it access to the apps you want.
   - Read tools: **View app information and download bulk reports**. The Reporting API's
     reference calls this *View app information (read-only)*; vitals need it for each app.
   - Reviews: **Reply to reviews**. The reviews API is gated on it, even for reading, and
     `play_reply_to_review` needs it to post.
   - Rollout and release tools: **Release to production, exclude devices, and use Play App
     Signing**, or **Release apps to testing tracks** for non-production tracks.
   - Store listing, image, and app detail writes: **Manage store presence**.
   - Product catalog writes (the `play_manage_*` tools): **Manage store presence**, which Play
     Console describes as covering pricing, in-app products, and pricing templates. Catalog reads
     use the read permission above. Google does not document a permission per API method; if a
     catalog call returns `403`, check these first.
   - `play_set_track_testers`: **Manage testing tracks and edit tester lists**.
   - `play_upload_data_safety_labels`: **Manage policy declarations**.
   - Release artifact and device tooling tools: Google does not map these methods to Play Console
     permissions. Presumably the reads (`play_list_track_releases`, `play_list_generated_apks`,
     `play_list_system_apk_variants`, `play_list_device_tier_configs`, `play_list_app_recoveries`,
     `play_get_expansion_files`) need the read permission above, and `play_create_track`, the
     deobfuscation, expansion file, and externally hosted APK uploads, internal app sharing, app
     recovery, device tier configs, system APK variants, and `play_download_apk` need one of the
     release permissions above (internal app sharing is also switched on per app in Play Console
     under **Internal app sharing**). Not confirmed against a live account; if a call returns
     `403`, check the release permissions first.
   - Purchases, orders, voided purchases, and external transactions (the `play_get_*` purchase
     reads and the purchase write tools): Google's getting-started guide says the Play Billing
     APIs need **View financial data, orders, and cancellation survey responses** and **Manage
     orders and subscriptions**. It does not map them to individual methods; reads presumably need
     the first and refunds, cancellations, and the other purchase writes the second. Not confirmed:
     which permission external transactions need, and whether the reads work without the second.
     Without them these calls answer `401 … insufficient permissions`, not `403` (see
     [Troubleshooting](#troubleshooting)).
   - Account administration (`play_list_users`, `play_manage_user`, `play_manage_user_grant`):
     users and grants belong to the developer account, so the service account needs the
     account-wide **Admin (all permissions)** (`CAN_MANAGE_PERMISSIONS_GLOBAL`), which Play
     Console describes as including managing users. Google's API reference does not name a
     permission per method; not confirmed against a live account. Google also reports a user it
     cannot fully manage, such as the account owner, as `partial`.
   - `play_manage_app_signing`: only for apps whose signing key is held in your own Google Cloud
     KMS. Google Play's service account needs Decrypt and Sign on the key version first (see
     Google's [Play App Signing help](https://support.google.com/googleplay/android-developer/answer/9842756)),
     and the service account presumably needs **Release to production, exclude devices, and use
     Play App Signing**. Not confirmed against a live account.
4. Point the server at the key file (see [Credentials](#credentials)).

**The service account's permissions decide what an agent can do.** Google enforces them on every
call, so a tool the account lacks the permission for fails with `403 PERMISSION_DENIED` whatever
this server's settings are. Grant only what you want an agent to be able to do: an account with
the release permissions alone cannot edit a listing or a price, one without **Manage store
presence** cannot change the product catalog, and the purchase and account administration tools
need the permissions listed for them above. `GOOGLE_PLAY_ENABLE_WRITES` turns on every write tool
together: releases, store presence, the product catalog, purchases and orders, and account
administration. Catalog changes (products, subscriptions, offers, prices), purchase writes, and
account changes have no draft step: they apply at once. The switch says whether this server offers
write tools at all; the narrow grant is what limits them.

New permissions can take a while (sometimes hours) to start working. A `403 PERMISSION_DENIED`
right after inviting the account is usually that delay, not a misconfiguration.

The Play API only manages apps that already exist in the Play Console with at least one uploaded
build. It cannot create a new app.

The server requests two OAuth2 scopes from the same key: `androidpublisher` for the Play
Developer API and `playdeveloperreporting` for vitals. The second token is only fetched when a
vitals tool is first called.

> The MCP server reads a JSON key. Library consumers in GitHub Actions can go keyless instead:
> create `WorkloadIdentityFederationClient` with `scope: .androidPublisher` and pass it to
> `GooglePlayClient(tokenProvider:session:)`. For vitals, create a second one with
> `scope: .playDeveloperReporting` and use
> `GooglePlayClient(tokenProvider:reportingTokenProvider:session:)`. See [Libraries](library.md).

## Credentials

Read from the environment, in priority order:

| Variable | Meaning |
|---|---|
| `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON` | Raw service account key JSON |
| `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON_PATH` | Path to the key file |
| `GOOGLE_APPLICATION_CREDENTIALS` | Path to the key file (Google-wide convention) |

Optional:

| Variable | Meaning |
|---|---|
| `GOOGLE_PLAY_PACKAGE_NAME` | Package used when a tool call omits `packageName`, so a single-app setup never has to be asked for it. An explicit argument always wins. A value that is not a package name such as `com.example.app` is never used: a call that relies on it fails, naming the variable. |
| `GOOGLE_PLAY_ENABLE_WRITES` | `1`, `true`, or `yes` advertises every write tool (see [Tools](tools.md)), including refunds and other purchase writes and changes to developer account users, their permissions, and app signing keys. Unset, every advertised tool is read-only. What a write can change is limited by the service account's permissions (see [Service account setup](#service-account-setup)). |
| `GOOGLE_PLAY_REQUIRE_APPROVAL` | `1`, `true`, or `yes` asks for a form response before each enabled write (see [Interactive write approval](#interactive-write-approval)). `0`, `false`, `no`, or unset leaves it off. Any other value stops the server at startup, so a typo can never turn the guard off. |
| `GOOGLE_PLAY_HTTP_TOKEN` | Bearer secret for `--http`: at least 32 printable ASCII characters without spaces. Required with `--http`, ignored otherwise (see [Local Streamable HTTP](#local-streamable-http)). |
| `GOOGLE_PLAY_HTTP_PORT` | Loopback port for `--http`. Defaults to `8765`. |

The service account needs Play Developer API access to the app, granted in the Play Console under
**Users and permissions**. Credentials are resolved on the first tool call, so a credential problem
is reported as a readable tool error instead of the server failing to launch. After the first
successful call the client, and its OAuth2 access token, is reused for the rest of the session, so
later calls skip the JWT signing and token exchange. A failed resolution is not cached, so fixing
the key file takes effect on the next call without a restart.

## Run it

```bash
swift build -c release --product google-play-store-mcp
.build/release/google-play-store-mcp --help
```

## Register with a client

Supported clients: Claude Code, Codex CLI, Cursor, Windsurf.

```bash
scripts/install-mcp.sh --service-account-path /path/to/service-account.json
```

Registration is user-wide, available across projects (Claude Code uses `--scope user`).
The installer prefers `--binary`, then the executable on `PATH` (including Homebrew), then
a release/debug build in this checkout, regardless of the directory you run it from.

With no `--client` flag it detects whichever of those are installed and asks before touching
each one's config (Claude Code and Codex go through their own `mcp add` CLI; Cursor and Windsurf
get a JSON diff, confirmation, and a timestamped backup of the file it edits). Nothing runs
automatically as part of `brew install` — you run this by hand, whenever you want the server
registered. Add `--writes` to enable the write tools, `--package-name com.example.app` to set a
default package, `--dry-run` to preview without writing, or
`--client <name>` to target one client. See `scripts/install-mcp.sh --help` for all options.

To register by hand instead, the config shape is the same for every client except Codex (which
uses TOML in `~/.codex/config.toml` under `[mcp_servers.google-play-store]`):

```json
{
  "mcpServers": {
    "google-play-store": {
      "command": "/path/to/google-play-store-mcp",
      "env": {
        "GOOGLE_PLAY_SERVICE_ACCOUNT_JSON_PATH": "/path/to/service-account.json"
      }
    }
  }
}
```

Add `"GOOGLE_PLAY_ENABLE_WRITES": "1"` to that `env` block to enable the write tools. That
includes refunds and other purchase writes, which move customers' money and cannot be undone, and
user, permission, and app signing changes, which apply at once and can lock people out of the
developer account; grant the service account only the permissions for the writes you want an
agent to make.

| Client | Config file |
|---|---|
| Claude Code | `claude mcp add` (see `claude mcp add --help`) |
| Codex CLI | `codex mcp add` (see `codex mcp add --help`), or `~/.codex/config.toml` |
| Cursor | `~/.cursor/mcp.json` (or `.cursor/mcp.json` for one project) |
| Windsurf | `~/.codeium/windsurf/mcp_config.json` |

## Claude Code plugin and skills

This repo is also a Claude Code plugin marketplace. The `shipitswifty-google-play-store` plugin
registers the MCP server and adds three skills that tell the agent how to combine the tools:

| Skill | Use it for |
|---|---|
| `play-release-check` | "What's live?": tracks, rollout percentages, newest artifact, and how the rolling version is reviewed |
| `play-rollout` | Advancing, halting, resuming, or completing a staged rollout: read, check reviews, confirm, act, verify |
| `play-review-triage` | Grouping the last week of reviews into themes by version and device, and drafting replies for approval |

```text
/plugin marketplace add ShipItSwifty/google-play-store-mcp
/plugin install shipitswifty-google-play-store@shipitswifty-google-play
```

Install `google-play-store-mcp` on your `PATH` before enabling the plugin (on macOS,
`brew install shipitswifty/tap/google-play-store-mcp`). The plugin's bundled launcher starts
that executable. Claude Code prompts for a service account key file, an optional default
package, whether to enable writes (**Enable writes** turns on every write tool, from releases
and rollouts to refunds and account users; the service account's Play Console permissions still
limit what Google accepts), and whether to **Require approval for each write** (see
[Interactive write approval](#interactive-write-approval)). The plugin supplies those values explicitly and clears
the other credential variables, so an inherited shell key cannot override the selected file.
Writes default to disabled and approval to off, even if your shell sets them.

Use one registration for the server; installing the plugin alongside a manual registration can
expose duplicate tools. The plugin's MCP tools currently target Claude Code. Chat ignores local
servers, and Cowork skips this server's required credential configuration without a default.
See [Claude directory and MCP 2.0](claude-directory.md) for submission and hosted connector work.

The skills are plain `SKILL.md` files in
[`plugins/google-play-store/skills`](../plugins/google-play-store/skills). Other agents that read the
same format (for example, Codex under `~/.codex/skills`) can use them as-is.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `No Google Play credentials found` | With the plugin, configure the service account key file in Claude Code. With `install-mcp.sh`, re-run it with `--service-account-path`. |
| Plugin launcher cannot find `google-play-store-mcp` | Install the server and put it on the `PATH` of the process that starts Claude Code. |
| `Could not read a Google service account key` | The file is not a service-account key. An OAuth client secret (`"installed"`/`"web"`) is a common mix-up. |
| `403 … PERMISSION_DENIED` | The service account is not invited in Play Console, lacks the permission for that app, or was invited recently and the grant has not propagated yet. |
| `401 … The current user has insufficient permissions to perform the requested operation.` from a purchase or order tool (`play_get_orders`, `play_get_product_purchase`, `play_get_subscription_purchase`, `play_list_voided_purchases`, `play_get_external_transaction`, or a purchase write tool) | A missing permission, not a bad key: the service account lacks the financial permissions (**View financial data, orders, and cancellation survey responses**, and for writes **Manage orders and subscriptions**). Grant them in Play Console; if other tools work, the key is fine. |
| `403 … Please migrate to the new publishing API.` from `play_list_in_app_products` or `play_manage_in_app_product` | Google has switched the older in-app products API off for the app. Use `play_list_one_time_products` and `play_manage_one_time_product`. |
| `400 … FAILED_PRECONDITION` from `play_convert_region_prices` | Possibly the app cannot convert prices yet, for example because the developer account has no payments profile. |
| `404` on an app | Wrong `packageName`, or the app has never had a build uploaded in the Play Console. |
| `403` from a vitals tool, naming the Play Developer Reporting API | Enable the Google Play Developer Reporting API in the key's Cloud project, and grant the service account **View app information** for the app in Play Console. New grants can take hours. |
| A vitals tool reports no data | Vitals lag a day or two, and an app or version with little usage may have no rows. Try more `days`, or drop `versionCode`. |
| `Tool '…' modifies Play Store state and is disabled` | Writes are off. With the plugin, turn on **Enable writes** in its configuration. Otherwise set `GOOGLE_PLAY_ENABLE_WRITES=1` in the server's `env`, or re-run the installer with `--writes`. |
| `developerId '…' must be the account's numeric id` | Pass the number after `/developers/` in a Play Console URL, not the developer name. |
| `userFraction must be greater than 0 and less than 1` | `1.0` is not a full rollout on Play. Use `play_complete_rollout`. |
| `Argument '…' must be a string, got …` (or `an array of strings`, `a number`, `true or false`) | The host sent the argument as another JSON type. Send it as the tool's schema declares; a whole number for a string or a single string for a list is accepted. |
| A write fails because changes are already in review | The write tools default to `changesInReviewBehavior: errorIfInReview` so they never cancel someone else's submission. Wait for the review, or pass `cancelInReviewAndSubmit` once the user agrees to cancel it. |
| A commit is rejected asking for `changesNotSentForReview` | Pass `changesNotSentForReview: true`; then send the change for review from the Play Console. |
| No reviews returned | Google only serves about the last 7 days. |
| Play Console shows a pending edit you did not make | Should not come from this server: every read deletes its edit, and failed writes delete theirs. The exception is a write that says it is not known whether its changes were committed: it keeps the edit, so check the app's state before repeating it. Otherwise check for another tool holding an edit. Play also expires abandoned edits on its own. |

## Interactive write approval

Set `GOOGLE_PLAY_REQUIRE_APPROVAL=1` alongside `GOOGLE_PLAY_ENABLE_WRITES=1`
to require a form response before each write, including local downloads.
Clients without form elicitation cannot write in this mode. Existing confirmation
arguments still apply. The prompt lists every argument of the call, and says what
leaving out a deciding one means, such as a release `status` that defaults to every
user. Purchase tokens, order ids, and transaction ids are abbreviated, developer
payloads are withheld, and a very long value is cut with a notice, so review the
full arguments in the host as well. Use a trusted host because the host supplies the
answer. Modern approval tokens expire after five minutes and work once.

## Background work

Clients with MCP Tasks can run release and vitals overviews, release uploads,
image uploads, deobfuscation and internal sharing uploads, and APK downloads
in the background. Other clients receive the usual inline result. Poll with
`tasks/get` or request cancellation with `tasks/cancel`. Records are in memory
with a default ten-minute lifetime. After a disconnect or restart, check Play
before repeating a write. Cancellation cannot undo a committed edit.

## Overview dashboard

MCP Apps hosts can display expandable tracks and rollout bars for
`play_release_overview` and daily rates for `play_vitals_overview`.
The bundled view renders the existing tool result locally. It makes no
additional Play requests. Other hosts retain text and structured results.

## Local Streamable HTTP

Run `google-play-store-mcp --http` for a single trusted native client using
MCP 2026-07-28. Set `GOOGLE_PLAY_HTTP_TOKEN` to a random secret of at least
32 printable ASCII characters without spaces. Send that secret as a bearer
token on every POST to `http://127.0.0.1:8765/mcp`. Override the port with
`GOOGLE_PLAY_HTTP_PORT`. Requests must include the MCP version and method
headers and the method-specific name header when required.

The server binds only to IPv4 loopback, rejects browser Origin headers,
limits bodies to 4 MiB, gives a client 30 seconds to send a complete request,
and holds at most 64 connections open. It can be restarted on the same port
straight away. All requests share one Play identity, task store and
write policy. Anyone with the token can use every enabled tool, including
local file operations when writes are enabled. Keep the endpoint local.
Use the default stdio mode for handshake clients.

## Ask the on-device model

On macOS 26 or later with Apple Intelligence enabled and the system model
available, run the following with your usual Play credentials and default package.

```bash
google-play-store-mcp --ask "Which tracks currently have releases?"
```

This starts a one-question Foundation Models session with access to
`play_list_tracks`, `play_list_bundles` and `play_list_apks`. The model runs
locally. Tool calls still contact Google Play and use the service account.
Writes remain disabled even when the environment enables them for server mode.
Use stdio or HTTP for other tools and platforms.
