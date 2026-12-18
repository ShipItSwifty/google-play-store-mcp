# Google Play Store by ShipItSwifty

Inspect your Android app's Google Play releases (including whether a release is in review, the
APKs Play generated from a bundle, and app recovery actions), recent reviews, store listings, subscriptions
and in-app products, and Android vitals (crash and ANR rates, error clusters with stack traces)
from Claude, and optionally advance, halt, resume, or complete a staged rollout, promote a build
between tracks, upload deobfuscation files, share a build through internal app sharing, download
a generated APK, manage app recovery, reply to reviews, update store listings, images, app details, and testers, or
manage subscriptions, offers, and one-time products. This independent MIT-licensed plugin is maintained by
ShipItSwifty and is not affiliated with or endorsed by Google.

## What it includes

| Skill | Workflow |
|---|---|
| `play-release-check` | Report tracks, rollout percentages, uploaded artifacts, stability, and recent reviews. |
| `play-review-triage` | Group the last week's reviews by theme, app version, and device, and draft replies for approval. |
| `play-rollout` | Read state, check vitals and reviews, confirm the requested change (advance, halt, resume, complete), act, and verify. |

The plugin starts a local `google-play-store-mcp` server over stdio. Its launcher runs the
executable already installed on your `PATH`; it does not download, install, or build software.
Install the server before enabling the plugin.

## Install and configure in Claude Code

On macOS, install the server:

```sh
brew install shipitswifty/tap/google-play-store-mcp
google-play-store-mcp --version
```

For Linux or a source build, follow the repository's
[server setup guide](https://github.com/ShipItSwifty/google-play-store-mcp/blob/main/guides/server-setup.md).
Make sure the executable is on the `PATH` of the process that starts Claude Code.

Install the plugin from Claude Code:

```text
/plugin marketplace add ShipItSwifty/google-play-store-mcp
/plugin install shipitswifty-google-play-store@shipitswifty-google-play
```

If you installed the plugin as `google-play-store`, run
`/plugin marketplace update shipitswifty-google-play` and Claude Code moves the install and its
settings to `shipitswifty-google-play-store`. Permission rules that name its tools need the new
prefix, `mcp__plugin_shipitswifty-google-play-store_google-play-store__`.

When enabling the plugin, select a Google service account JSON key with Play Console access.
The [service account setup instructions](https://github.com/ShipItSwifty/google-play-store-mcp/blob/main/guides/server-setup.md#service-account-setup)
explain the API and app permissions. The vitals tools also need the Google Play Developer
Reporting API enabled in the key's Cloud project. You can also set a default Android package. Writes
are off by default. The **Enable writes** setting turns on every tool that changes Play Store state:
releases and rollouts, store listings, the product catalog and prices, purchases and refunds, and
account users and app signing. Google still refuses any change the service account's Play Console
permissions do not cover, and these actions affect your real app, so enable it only when you need it.
Turn on **Require approval for each write** as well to get a form prompt before every write; a
client that cannot show one is refused the write. The launcher also refuses to start a server that
is too old to ask for approval, so upgrading the plugin alone cannot leave writes unguarded.
The plugin supplies its configured credentials and write setting to the server rather than
using credentials inherited from your shell. Standalone server registration still supports
the environment variables documented in the setup guide.

Try: “What's live on production for `com.example.app`, and what do the recent reviews say?”

## Claude surfaces

Claude Code loads the local server and prompts for configuration. Claude chat loads the skills
but ignores local MCP servers, so this plugin alone cannot access Play data there. Local Cowork
supports local servers, but currently skips servers whose required user configuration has no
default; this plugin requires a service account file. The configured tools currently target
Claude Code. A hosted connector would be needed for Play access in chat.

## Data and actions

The server reads the selected key file locally, signs a JWT, and exchanges it with Google's token
endpoint (normally `https://oauth2.googleapis.com/token`). It sends authenticated requests to
`https://androidpublisher.googleapis.com` (the Play Developer API) and
`https://playdeveloperreporting.googleapis.com` (the Play Developer Reporting API, for vitals) and
returns results to your Claude session. An enabled APK download may be redirected by Google to a
file host under `googleusercontent.com`; the server follows a redirect only to Google hosts and does
not send the access token to a different host. Credentials
contain the token endpoint, so use a trusted Google-issued key. The server keeps the authenticated
client and access token in process memory; it does not create a database or persist review data.
Claude's handling of conversation content follows your Claude account's settings and policies.

Review results can contain reviewer names and review text. Store presence results contain listing
text, image URLs, the app's public contact details, and tester Google Group addresses. Product
catalog results contain product ids, titles and descriptions, prices per region, and offer
settings. Order and purchase results contain order ids, purchase tokens, products, prices, purchase
and refund states, and the buyer's country; the tools leave out email addresses, names, the rest of
the buyer address, and account ids. Vitals results contain aggregate
rates and error reports with stack traces and device models. Release artifact results contain
version codes, release names and states, module and split names, download ids, signing certificate
hashes, device tier and country set names, and app recovery targeting and device counts. The `play_api_get` tool can make any
single read on either API; some of those reads return customer purchase data. Reads of release
state create and delete temporary Play edits without committing them. Enabled write tools can upload a build
from a local file, publish or promote a release, change, halt, resume, or complete a rollout,
post a public reply to a review, submit a Data safety CSV, change or delete store listings and
app details, upload listing images from local files or delete them, replace a track's tester
Google Groups, create a closed testing track, upload a deobfuscation or expansion file from a local
file, register an externally hosted APK, upload an APK or bundle for internal app sharing (anyone with
the returned link can install it), create, deploy, cancel, or widen an app recovery action (which
reaches users' devices; deploy, cancel, and widening need explicit confirmation), create device tier
configs and system APK variants, download a generated or system APK to a local `.apk` path you name
(the APK's contents are not returned to Claude), or create, change, activate, deactivate, or delete subscriptions, base plans,
offers, one-time products, purchase options, and in-app products, and migrate subscribers to new
prices. Product catalog changes are not edit-scoped: they take effect immediately, and deletes,
price migrations, and offer cancellations need explicit confirmation. They can also refund orders,
cancel, revoke, or defer subscriptions, acknowledge or consume purchases, change subscribers' plans
and offers, report external transactions, invite, change, or remove developer account users, change
their per-app permissions, and make self-hosted Cloud KMS app signing changes; these apply at once
and each needs explicit confirmation. What any write can change is limited by the permissions the
service account holds in Play Console. Reading a developer account's users returns your team's
email addresses and permissions. By default a write fails rather
than cancel changes already in Play review. The skills ask for confirmation before changing
Play state.

Reviews cover roughly seven days. Vitals lag by a day or two and are reported in Pacific time
days. Data safety declarations cannot be read back. See the
[tool catalog](https://github.com/ShipItSwifty/google-play-store-mcp/blob/main/guides/tools.md)
for the current tools and limitations.

## License and support

MIT — see [LICENSE](LICENSE). Report problems in
[GitHub issues](https://github.com/ShipItSwifty/google-play-store-mcp/issues).
