# Privacy policy

Last updated: December 18, 2026

This policy covers the `google-play-store-mcp` server and the Google Play Store plugin for
Claude Code. They are published by ShipItSwifty and owned by Arjang Consulting LLC.

## Summary

The software runs on your machine. We operate no server, receive no data from it, and include
no telemetry, analytics, or crash reporting. We cannot see your credentials, apps, or reviews.

## What the software does with your data

- **Credentials.** It reads the service account key file you select, or the standard credential
  environment variables, only on your machine. It signs a short-lived token locally and exchanges
  it with Google's token endpoint (normally `https://oauth2.googleapis.com/token`, taken from
  the key). The access token is held in process memory and is not written to disk.
- **Google Play data.** It sends authenticated requests to `https://androidpublisher.googleapis.com`
  (the Play Developer API) and `https://playdeveloperreporting.googleapis.com` (the Play Developer
  Reporting API) and returns the results to the Claude session that called the tool. This can
  include release and track state, uploaded artifact metadata, user reviews (which may contain
  reviewer names and review text), and Android vitals: aggregate crash, ANR, and performance
  rates, error clusters, and individual error reports with stack traces and device models. It can
  also include store presence: listing text, listing image URLs and hashes, the app's public
  contact details, tester Google Group addresses, and track country availability. Product catalog
  reads return subscriptions, base plans, offers, one-time products, and in-app products: their
  ids, titles and descriptions, regional prices, and offer settings. Price conversion sends the
  price you give to Google and returns its regional equivalents. Release artifact reads return
  release names and lifecycle states, version codes, the APKs Play generated from a bundle (module
  and split names, download ids, signing certificate hashes), system APK variants, device tier
  configs (device group and country set names), and app recovery actions (targeting and device
  counts).
- **Purchases and orders.** The purchase tools read orders (state, products, prices, tax,
  developer revenue, the buyer's country, refund history), one-time and subscription purchases
  by purchase token (states, products, expiry, renewal, cancellation reason category), voided
  purchases (refunds, cancellations, and chargebacks of the last 30 days at most), and external
  transactions (amounts and the user's tax region). Google's responses can also hold the buyer's
  postal code and state, a Subscribe with Google profile (email address and names), obfuscated
  account ids, free-text cancellation survey answers, and developer payloads; the tools leave all
  of these out of their results. Results carry the purchase token or order id of what was looked
  up, so the agent can follow up; other purchases' tokens are shortened. Purchase tokens, order
  ids, and external transaction ids are never written to logs, and error messages show only a
  short prefix of them.
- **Developer account users.** `play_list_users` reads who has access to a developer account:
  the email addresses of your team members and service accounts, their access state and expiry,
  and their account-wide and per-app permissions. These addresses are returned to the Claude
  session that asked; they are never written to logs, and error messages show only the first
  character and the domain (`u…@example.com`).
- **Raw reads.** The `play_api_get` tool performs a single read the agent chooses on either API.
  Some of those reads (orders, purchases, voided purchases) return customer purchase data; the
  tool only reads, and only when the agent calls it.
- **Writes.** Write tools are off unless you enable them. When enabled, they can upload a build
  from a local file, publish a release, change or halt a rollout, reply to a review, submit a Data
  safety CSV (inline or read from a local file), change or delete store listings and app details,
  upload listing images from local files or delete them, or replace a track's tester Google Groups.
  They can also create a closed testing track, upload a deobfuscation (mapping or native symbols)
  or expansion file from a local file, register an APK hosted at a URL you give, upload an APK or
  bundle for internal app sharing (Google returns a link anyone holding it can install from),
  create device tier configs and system APK variants, and create, deploy, cancel, or widen app
  recovery actions, which reach users' devices; deploy, cancel, and widening need an explicit
  confirmation argument.
- **Local files written.** With writes enabled, the APK download tool writes a generated or system
  APK to an absolute `.apk` path you name, in a directory that already exists, and refuses to
  replace an existing file unless told to. It writes nothing else; a temporary file beside the
  target is removed if the download fails. The APK's contents are not returned to the Claude
  session, only its path, size, and SHA-256. Google may redirect the download to a file host under
  `googleusercontent.com`; the software follows a redirect only to Google hosts and does not send
  the access token to a different host.
  Product catalog writes create, change, activate, deactivate, or delete subscriptions, base
  plans, offers, one-time products, purchase options, and in-app products, cancel one-time product
  offers, and migrate a base plan's subscribers to current prices. These take effect immediately
  rather than through a Play edit; deletes, cancellations, and price migrations need an explicit
  confirmation argument.
- **Purchase writes.** With writes enabled, the server can also refund orders (optionally
  revoking access), answer chargeback refund reviews, cancel, revoke, or defer subscriptions,
  acknowledge or consume purchases, schedule or cancel subscribers' plan changes, target offers at
  a subscriber, and report or refund external transactions. These take effect immediately and
  cannot be undone. Each call acts on one order or purchase and also needs a per-call
  confirmation argument.
- **Account administration.** With writes enabled, the server can also invite users to a
  developer account by email address (Google sends them an invitation), change or remove their
  account-wide and per-app permissions and access expiry, enroll an app in Play App Signing with a
  self-hosted Cloud KMS key, or rotate that key. For signing it reads the PEM certificate and
  signing lineage files you name from the local disk and sends them to Google. These take effect
  immediately, and each call needs a per-call confirmation argument.
- **Background tasks.** When your client asks for a tool to run as a task, the server keeps that
  tool's result in memory for ten minutes so the client can fetch it. Nothing is written to disk,
  and the records are gone when the process exits.
- **Optional local HTTP mode.** Started with `--http`, the server also accepts requests on
  `127.0.0.1` from any local program that holds the bearer token you set in
  `GOOGLE_PLAY_HTTP_TOKEN`, and returns tool results to that program instead of a Claude session.
  It listens on the loopback interface only, serves no one else, and never writes the token to
  logs.
- **Optional on-device model.** Started with `--ask` on macOS 26 or later, the server gives the
  output of `play_list_tracks`, `play_list_bundles`, and `play_list_apks` for your app to Apple's
  on-device language model, which runs on your Mac, and prints the model's answer. It cannot call
  any other tool, and no write tool is available in that mode.
- **Optional federated sign-in.** If you configure GitHub Actions Workload Identity Federation,
  it also contacts GitHub's OIDC endpoint and Google's STS and IAM Credentials endpoints.
- **Storage.** It creates no database and does not persist Play data or credentials, apart from an
  APK you ask it to download. Standard
  error may contain operational logs; they do not include credentials, review text, or listing text.

## Third parties

- **Google** processes the requests above under your agreement with Google and its
  [privacy policy](https://policies.google.com/privacy).
- **Anthropic.** Tool results are returned to your Claude session. Anthropic's handling of that
  conversation content follows your Claude account's settings and
  [privacy policy](https://www.anthropic.com/legal/privacy).

We do not sell, share, or receive your data.

## Your choices

Remove the key file or disable the plugin to stop all access. Revoke the service account in the
Play Console or Google Cloud to cut off Google's side.

## Changes and contact

Changes are published in this repository with a new date. Questions or requests:
[GitHub issues](https://github.com/ShipItSwifty/google-play-store-mcp/issues).
