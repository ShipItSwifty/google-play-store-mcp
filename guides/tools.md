# MCP tools

## Tool catalog

Read tools are always advertised. Write tools appear only when `GOOGLE_PLAY_ENABLE_WRITES=1` —
an agent exploring release state should not be one malformed argument away from changing a
production rollout. The purchase write tools (refunds, cancellations, revocations, deferrals,
acknowledgements, plan changes, external transactions) also need
`GOOGLE_PLAY_ENABLE_PURCHASE_WRITES=1`; with only one of the two switches on they are neither
advertised nor served. See [Purchases and orders](#purchases-and-orders).

"Kind" is whether it reads or changes Play state. "Live-verified" is how far it has been
exercised against a real Play Console account (see [Verification status](#verification-status)).

On connect, the server also sends the host a short set of **instructions**: start with
`play_release_overview`, the 7-day review window, check vitals before advancing a rollout, which
store presence tool answers what, which product catalog tool answers what, which release artifact
tool answers what, use `play_api_get` only
when no typed tool fits, the Data safety limitation, the purchase read tools (and to look up only the orders or
purchases the user names), and whether writes and purchase writes are enabled (including that
catalog writes are not edit-scoped, and which artifact writes reach users at once). Most hosts fold these into the agent's context, so the agent does not have to learn
them by failing a call.

Every tool returns a readable text summary **and** the same data as MCP `structuredContent`
(a JSON object such as `{"packageName": …, "tracks": [...]}`, using the Play API's own field
names). Models read the compact text; hosts and scripts that support structured output get exact
values without parsing it.

| Tool | Kind | Live-verified | What it answers |
|---|---|---|---|
| `play_release_overview` | read | built from verified reads | Tracks, rollout percentages, bundles, and APKs in one call (one edit); `limit` keeps the newest artifacts |
| `play_list_tracks` | read | yes | What is live on every track, and at what rollout percentage |
| `play_get_track` | read | yes | The same, for one track |
| `play_list_bundles` | read | yes | Which AABs have been uploaded (`limit` for the newest N) |
| `play_list_apks` | read | yes | Which APKs have been uploaded (`limit` for the newest N) |
| `play_list_reviews` | read | yes (filters and new fields mocked only) | Recent reviews with rating, date, device, OS, app version, and review id; filter by `minStars`, `maxStars`, `appVersionCode`, `unrepliedOnly` |
| `play_validate_edit` | read | yes | Would the app's current state pass Play's pre-commit checks |
| `play_store_listing_overview` | read | mocked only | App details, every localized listing, and image counts per language and type, in one edit; `language` narrows to one listing shown uncut |
| `play_list_images` | read | mocked only | One language's images (id, preview URL, sha256), for one image type or all |
| `play_get_track_audience` | read | mocked only | A track's tester Google Groups and country availability, in one edit |
| `play_vitals_overview` | read | mocked only | Crash and ANR rates (plus user-perceived variants and daily users) over the last N days with data, optionally for one `versionCode` |
| `play_query_vitals_metric` | read | mocked only | One vitals metric set (crash, ANR, slow start, slow rendering, wakeups, wakelocks, low-memory kills, bitmap and anon RSS memory, error counts), optionally broken down by a `dimension` |
| `play_list_error_issues` | read | mocked only | Crash and ANR clusters, filtered by `errorType` and `versionCode`, by report count or affected users |
| `play_list_error_reports` | read | mocked only | Individual reports with stack traces for one issue; each trace cut at 6,000 characters |
| `play_list_vitals_anomalies` | read | mocked only | Regressions Google's anomaly detection flagged, optionally within the last N days |
| `play_list_subscriptions` | read | mocked only | Subscriptions with each base plan's state, type, billing period, a few prices, and offer counts; `productIds` reads chosen ones in full |
| `play_list_subscription_offers` | read | mocked only | Subscription offers (state, phases, regions, tags) for one base plan, one subscription, or the whole app; `offerIds` reads chosen ones |
| `play_list_one_time_products` | read | mocked only | One-time products with each purchase option's state, buy or rent, and a few prices; `productIds` reads chosen ones in full |
| `play_list_one_time_product_offers` | read | mocked only | One-time product offers (discounted, pre-order, game reward) for one purchase option or one product; `offerIds` reads chosen ones |
| `play_list_in_app_products` | read | mocked only | Managed products through the older `inappproducts` API, with status, default price, and titles |
| `play_convert_region_prices` | read | mocked only | One price converted to every Play region using Google's exchange rates and pricing rules |
| `play_get_orders` | read | mocked only | One or several orders (up to 100): state, line items, price, tax, developer revenue, buyer country, refund and cancellation history |
| `play_get_product_purchase` | read | mocked only | A one-time product purchase by token: state, acknowledgement, consumption, quantities, test flag (v2, or the older v1 with `api: v1`) |
| `play_get_subscription_purchase` | read | mocked only | A subscription purchase by token: state, items, expiry, auto-renewal, price and plan changes, cancellation, pause, and the `etag` |
| `play_list_voided_purchases` | read | mocked only | Refunded, canceled, and charged-back purchases in a window of at most 30 days, with source and reason; pages with `pageToken` |
| `play_get_external_transaction` | read | mocked only | A transaction reported from an alternative billing system: state, amounts before and after refunds, tax region |
| `play_list_track_releases` | read | mocked only | A track's releases with Google's lifecycle state (draft, in review, approved, published, rejected) and version codes, without opening an edit |
| `play_get_expansion_files` | read | mocked only | An APK's main and patch expansion (`.obb`) files: uploaded size, a reference to another APK's file, or none (one edit) |
| `play_list_generated_apks` | read | mocked only | The split, standalone, universal, asset pack, and recovery APKs Play generated from one bundle version, with their download ids; `kind` and `limit` narrow it |
| `play_list_app_recoveries` | read | mocked only | App recovery actions for one version code: status, targeting, and recovered device counts |
| `play_list_device_tier_configs` | read | mocked only | Device tier configs (device groups, tier levels, country sets), a page at a time, or one by `deviceTierConfigId` |
| `play_list_system_apk_variants` | read | mocked only | System APK variants created for one bundle version (ABIs, density, locales, options), or one by `variantId` |
| `play_api_get` | read | mocked only | Any single `GET` on either API, Google's JSON verbatim, for reads no typed tool covers |
| `play_update_rollout` | write | encoding only | Change the staged-rollout fraction |
| `play_halt_rollout` | write | encoding only | Halt an in-progress rollout, keeping its fraction |
| `play_resume_rollout` | write | mocked only | Resume a halted rollout at its fraction, or a new one |
| `play_complete_rollout` | write | mocked only | Take an in-progress or halted rollout to 100% |
| `play_promote_release` | write | mocked only | Release version codes from one track to another without re-uploading |
| `play_upload_and_release` | write | mocked only | Upload an AAB/APK and release it to a track |
| `play_reply_to_review` | write | mocked only | Publicly reply to a review, or replace the reply |
| `play_upload_data_safety_labels` | write | mocked only | Replace the Data safety declaration with a Safety Labels CSV, from a file (`csvPath`) or inline |
| `play_update_listings` | write | mocked only | Create or patch localized listings, one language or several (`body`) in one commit |
| `play_delete_listings` | write | mocked only | Delete listings by language, or all of them with `confirmDeleteAll` |
| `play_update_app_details` | write | mocked only | Change default language and contact email, phone, or website |
| `play_upload_images` | write | mocked only | Upload PNG/JPEG listing images from local files, optionally replacing the existing ones of that type |
| `play_delete_images` | write | mocked only | Delete images by id, or every image of a type and language with `confirmDeleteAll` |
| `play_set_track_testers` | write | mocked only | Replace a testing track's tester Google Groups |
| `play_manage_subscription` | write | mocked only | Create, update, or delete a subscription (immediate, not edit-scoped) |
| `play_manage_base_plan` | write | mocked only | Activate, deactivate, or delete a base plan, or migrate its legacy subscribers to current prices |
| `play_manage_subscription_offer` | write | mocked only | Create, update, activate, deactivate, or delete a subscription offer |
| `play_manage_one_time_product` | write | mocked only | Create or update a one-time product (`allowMissing` creates), or delete it |
| `play_manage_purchase_options` | write | mocked only | Activate, deactivate, or delete a one-time product's purchase options |
| `play_manage_one_time_product_offer` | write | mocked only | Create or update, activate, deactivate, cancel, or delete one-time product offers |
| `play_manage_in_app_product` | write | mocked only | Insert, patch, replace, or delete a managed product through the older `inappproducts` API |
| `play_create_track` | write | mocked only | Create a closed testing track (`wear:` and `automotive:` names get that form factor) |
| `play_upload_deobfuscation_file` | write | mocked only | Attach a ProGuard/R8 `mapping.txt` or a native symbols `.zip` to an uploaded version |
| `play_manage_expansion_file` | write | mocked only | Upload an APK's main or patch `.obb`, or point it at another APK's file |
| `play_add_externally_hosted_apk` | write | mocked only | Register an APK hosted on your own server (enterprise), optionally releasing it to a track |
| `play_upload_internal_sharing_artifact` | write | mocked only | Upload an `.apk` or `.aab` for internal app sharing and return the install link |
| `play_manage_app_recovery` | write | mocked only | Create a draft app recovery action, or deploy, cancel, or widen one (`confirm`) |
| `play_create_device_tier_config` | write | mocked only | Create a device tier config (configs cannot be edited or deleted afterwards) |
| `play_create_system_apk_variant` | write | mocked only | Create a system APK variant of a bundle version for a device spec |
| `play_download_apk` | write (local file) | mocked only | Download a generated or system APK to a local `.apk` path; returns path, size, and SHA-256, never the bytes |
| `play_manage_order` | purchase write | mocked only | Refund an order (optionally revoking access), or answer a chargeback's refund review |
| `play_manage_product_purchase` | purchase write | mocked only | Acknowledge or consume a one-time product purchase |
| `play_manage_subscription_purchase` | purchase write | mocked only | Cancel, revoke (with refund), defer, or acknowledge a subscription purchase |
| `play_manage_subscriber_plan` | purchase write | mocked only | Schedule or cancel a plan transition, or target or withdraw an offer, for one subscriber |
| `play_manage_external_transaction` | purchase write | mocked only | Report an external transaction, or record its full or partial refund |

### Changes already in review

Every write that commits an edit (all of the above except `play_reply_to_review`,
`play_upload_data_safety_labels`, and the `play_manage_*` product catalog and purchase tools) takes
two optional arguments:

- `changesInReviewBehavior`: Play's own default **cancels changes already in review** and
  resubmits them with yours, which could quietly restart a teammate's store-listing review. These
  tools default to `errorIfInReview` instead, so the call fails and nothing changes. Pass
  `cancelInReviewAndSubmit` only once the user has agreed to cancel that review.
- `changesNotSentForReview`: set `true` when Play rejects a commit asking for it. The change is
  then held until someone sends it for review from the Play Console.

The libraries keep Play's default; see [Libraries](library.md).

### Reliability

Reads, `PUT` updates (tracks, new listings, testers), and deletions are retried up to three times
on a dropped connection, `408`, `429`, and retryable `5xx` responses. Edit creation, commits,
uploads, `PATCH` updates, Data safety submissions, and replies are never retried, since repeating
them is not safe. Vitals metric queries are `POST …:query`
requests; they only read, but no `POST` is retried, so a transient failure there is reported
rather than repeated. The same holds for the product catalog's read-only `POST`s
(`pricing:convertRegionPrices` and the offer `batchGet`s): a transient failure is reported, not
repeated. Every purchase, order, and external transaction write is a `POST` and is never retried.

### Android vitals

The vitals tools call the **Play Developer Reporting API**
(`playdeveloperreporting.googleapis.com`, scope `playdeveloperreporting`), which must be enabled
in the service account's Cloud project; see [Server setup](server-setup.md#service-account-setup).
A `403` from it comes back with that guidance.

- Daily vitals are measured in `America/Los_Angeles` days, the only zone Google supports for them,
  and lag by a day or two. Each timeline tool first reads the metric set's freshness and ends the
  range at the latest computed day, so a call never fails because today is not ready. The result
  states the dates actually covered.
- Values are Google's decimals as returned; Google defines the rates as the share of distinct
  users affected. Range figures weight each day's rate by that day's distinct users, average
  `distinctUsers` per day, and sum counts.
- `slowStartRate` is always split by `startType`, and `errorCount` by `reportType`: Google rejects
  queries on them without those dimensions.
- Error issue and report searches cover hour-aligned UTC windows ending at the current hour
  (`days`, default 7). Google's own default would be the last 24 hours.

### Raw reads

`play_api_get` sends one `GET` to a fixed host: `androidpublisher.googleapis.com` (paths under
`/androidpublisher/v3/`) or, with `api: reporting`, `playdeveloperreporting.googleapis.com` (paths
under `/v1beta1/`). It refuses absolute URLs, `.` and `..` segments, other prefixes, unfilled
placeholders, and media downloads (`alt=media`, `…:download`). `{packageName}` is filled from the
argument; a path with `{editId}` (as `/applications/<package>/edits/{editId}/…`) runs inside a
throwaway edit that is always deleted, never committed. Bodies over 100,000 bytes are cut with a
notice. It returns text only, with no `structuredContent`, so hosts that prefer structured output
still show Google's body. Some reads it can reach return customer purchase data.

### Verification status

**built from verified reads**: `play_release_overview` makes the same `tracks`, `bundles`, and
`apks` requests as the list tools, just concurrently inside one edit. Rerun the live suite to
confirm it against your account.

**yes** — verified against a live Play Console account: authentication, tracks, bundles, APKs,
reviews, and a throwaway edit created and confirmed deleted.

**encoding only** — `play_update_rollout` and `play_halt_rollout` have their request encoding
verified live (a track `PUT` plus Play's pre-commit validation, inside an edit that is deleted
rather than committed), and their refusal path checked against a real track. Advancing or halting
a *real* staged rollout is still unproven — it needs an app with a live rollout to act on.

**mocked only** — `play_upload_and_release` end to end, `play_promote_release`,
`play_resume_rollout`, `play_complete_rollout`, `play_reply_to_review`,
`play_upload_data_safety_labels`, every release artifact and device tooling tool, every store presence tool (listings, images, app details,
testers, country availability), every product catalog tool (subscriptions, base plans, offers,
one-time products, purchase options, in-app products, price conversion), and every purchase,
order, voided purchase, and external transaction tool are proven only against mocked HTTP; the catalog tools' request shapes follow Google's published discovery document. So are every vitals tool and
`play_api_get`: their request shapes follow Google's published Reporting API discovery document,
and the live suite has a read-only vitals check, but none has yet been run against a real
account. The rollout and promotion
tools follow the request shapes in Google's
[track documentation](https://developers.google.com/android-publisher/tracks), but most of them need
an app with a staged rollout or a build to promote before they can be exercised live. Treat them
accordingly.

Run the live suite yourself — see [Live tests](development.md#live-tests).

### Store presence

Each store presence write opens one edit, makes every change in it, and commits once; if any
request fails, the edit is deleted and nothing changes. Store listing changes then go through
Play review like any other commit.

- `play_update_listings` reads the edit's listings first. A language that already has one is
  patched (`edits.listings.patch`), so only the fields given change; a language without one is
  created with `edits.listings.update`. Pass several languages as
  `{"listings":[{"language":"de-DE","title":"…"},…]}` in `body` to localize in one commit.
- `play_upload_images` checks every file before opening the edit: a `.png`, `.jpg`, or `.jpeg`
  whose first bytes match that format, at most 15,728,640 bytes (the `maxSize` in Google's
  discovery document). Play applies its own dimension and per-type count rules on upload.
  `replaceExisting` deletes the current images of that type in the same edit.
- Deleting every listing, or every image of a type, needs `confirmDeleteAll: true`; removing every
  tester group needs `confirmRemoveAll: true`. `play_set_track_testers` replaces the whole list.
- The overview lists images with one request per language and image type (eight types), at most
  eight at a time; pass `includeImages: false` or a `language` to keep it cheap.
- Identifiers placed in request paths (languages, image types and ids, tracks, edit and review
  ids) are percent-encoded as one path segment, and `.`/`..` are refused.

#### Coverage of Google's methods

| Google method | Tool |
|---|---|
| `edits.listings.list` | `play_store_listing_overview`; also read by `play_update_listings` and `play_delete_listings` (`allLanguages`) |
| `edits.listings.get` | `play_store_listing_overview` with `language` |
| `edits.listings.patch` | `play_update_listings`, for a language that has a listing |
| `edits.listings.update` | `play_update_listings`, for a language that has none |
| `edits.listings.delete` | `play_delete_listings` with `languages` |
| `edits.listings.deleteall` | `play_delete_listings` with `allLanguages` and `confirmDeleteAll` |
| `edits.images.list` | `play_list_images`, `play_store_listing_overview` |
| `edits.images.upload` | `play_upload_images` (simple media upload; `aiGeneratedState` supported) |
| `edits.images.delete` | `play_delete_images` with `imageIds` |
| `edits.images.deleteall` | `play_delete_images` with `allImages` and `confirmDeleteAll`; `play_upload_images` with `replaceExisting` |
| `edits.details.get` | `play_store_listing_overview` |
| `edits.details.patch` | `play_update_app_details` |
| `edits.details.update` | Library only (`updateAppDetails`). Not a tool: a full replace can clear fields the call leaves out, and patching every field does the same job safely. |
| `edits.testers.get` | `play_get_track_audience` |
| `edits.testers.update` | `play_set_track_testers` |
| `edits.testers.patch` | Library only (`patchTesters`). `Testers` has one field, so a patch and a replace are the same request; the tool uses the retryable `PUT`. |
| `edits.countryavailability.get` | `play_get_track_audience` |
| `applications.dataSafety` | `play_upload_data_safety_labels` |

### Product catalog

Subscriptions, base plans, offers, one-time products, purchase options, and in-app products are
**not edit-scoped**: there is no edit and no commit. Every catalog write takes effect the moment
Google accepts it and cannot be undone by deleting an edit, so `changesInReviewBehavior` does not
apply and the write tools take no commit arguments. Read first, show the user the change, then
write.

- Text output summarizes: per base plan or purchase option, its state, type, billing period, the
  number of regional prices, and at most three of them (the largest markets first) followed by
  "+N more". A subscription with 170 regional prices stays a few lines. `structuredContent`
  carries every resource as Google returned it, unknown fields included.
- Changes use flat arguments for the ids plus one `body` JSON object (the Google resource). Ids
  missing from `body` are filled in from the arguments; ids that disagree are refused.
  `updateMask` defaults to the top-level fields `body` sets. `regionsVersion` (Google's
  `regionsVersion.version`, for example `2022/02`), `allowMissing`, and `latencyTolerance` are
  typed arguments. An argument the chosen `action` does not use is refused rather than ignored.
- Confirmation is required before deleting a subscription, base plan, subscription offer, one-time
  product, purchase option, one-time product offer, or in-app product (`confirmDelete`), before
  migrating base plan prices (`confirmPriceMigration`), and before cancelling a one-time product
  offer (`confirmCancel`, since it cancels pending pre-orders). The refusal names what would change.
- `play_list_subscriptions` counts offers per base plan by listing the app's offers with `-`
  wildcards, up to five pages of 1,000; a capped or refused count is reported as such, and
  `includeOfferCounts: false` skips it.
- Product, base plan, purchase option, and offer ids are percent-encoded as one path segment;
  `.`, `..`, and `:` (which would start a custom method) are refused.
- `inappproducts` is the older API. Google has stopped supporting it for subscriptions, and
  products converted to the new one-time product model in the Play Console can only be managed
  through `monetization.onetimeproducts`. It remains supported for managed products
  ([June 2023 changes](https://android-developers.googleblog.com/2023/06/changes-to-google-play-developer-api-june-2023.html),
  [one-time products, July 2025](https://android-developers.googleblog.com/2025/07/new-tools-to-help-drive-success-for-one-time-products.html)).
  Its `maxResults` and `startIndex` are deprecated and ignored; the tool pages with `pageToken`.

#### Coverage of Google's methods

| Google method | Tool |
|---|---|
| `monetization.convertRegionPrices` | `play_convert_region_prices` |
| `monetization.subscriptions.list` | `play_list_subscriptions` |
| `monetization.subscriptions.get` | `play_list_subscriptions` with one `productIds` entry |
| `monetization.subscriptions.batchGet` | `play_list_subscriptions` with several `productIds` |
| `monetization.subscriptions.create` | `play_manage_subscription` `create` |
| `monetization.subscriptions.patch` | `play_manage_subscription` `update` |
| `monetization.subscriptions.delete` | `play_manage_subscription` `delete` with `confirmDelete` |
| `monetization.subscriptions.archive` | Not exposed. Deprecated in the discovery document: "subscription archiving is not supported." |
| `monetization.subscriptions.batchUpdate` | Not exposed; `play_manage_subscription` `update` covers each subscription. |
| `monetization.subscriptions.basePlans.activate` | `play_manage_base_plan` `activate` |
| `monetization.subscriptions.basePlans.deactivate` | `play_manage_base_plan` `deactivate` |
| `monetization.subscriptions.basePlans.delete` | `play_manage_base_plan` `delete` with `confirmDelete` |
| `monetization.subscriptions.basePlans.migratePrices` | `play_manage_base_plan` `migratePrices` with `confirmPriceMigration` |
| `monetization.subscriptions.basePlans.batchMigratePrices` | Not exposed; `migratePrices` covers each base plan. |
| `monetization.subscriptions.basePlans.batchUpdateStates` | Not exposed; `activate` and `deactivate` cover each base plan. |
| `monetization.subscriptions.basePlans.offers.list` | `play_list_subscription_offers`; also `play_list_subscriptions` offer counts |
| `monetization.subscriptions.basePlans.offers.get` | `play_list_subscription_offers` with one `offerIds` entry |
| `monetization.subscriptions.basePlans.offers.batchGet` | `play_list_subscription_offers` with several `offerIds` |
| `monetization.subscriptions.basePlans.offers.create` | `play_manage_subscription_offer` `create` |
| `monetization.subscriptions.basePlans.offers.patch` | `play_manage_subscription_offer` `update` |
| `monetization.subscriptions.basePlans.offers.delete` | `play_manage_subscription_offer` `delete` with `confirmDelete` |
| `monetization.subscriptions.basePlans.offers.activate` | `play_manage_subscription_offer` `activate` |
| `monetization.subscriptions.basePlans.offers.deactivate` | `play_manage_subscription_offer` `deactivate` |
| `monetization.subscriptions.basePlans.offers.batchUpdate` | Not exposed; `update` covers each offer. |
| `monetization.subscriptions.basePlans.offers.batchUpdateStates` | Not exposed; `activate` and `deactivate` cover each offer. |
| `monetization.onetimeproducts.list` | `play_list_one_time_products` |
| `monetization.onetimeproducts.get` | `play_list_one_time_products` with one `productIds` entry |
| `monetization.onetimeproducts.batchGet` | `play_list_one_time_products` with several `productIds` |
| `monetization.onetimeproducts.patch` | `play_manage_one_time_product` `update` (`allowMissing` creates) |
| `monetization.onetimeproducts.delete` | `play_manage_one_time_product` `delete` with `confirmDelete` |
| `monetization.onetimeproducts.batchUpdate` | Not exposed; `update` covers each product. |
| `monetization.onetimeproducts.batchDelete` | Not exposed; `delete` covers each product. |
| `monetization.onetimeproducts.purchaseOptions.batchUpdateStates` | `play_manage_purchase_options` `activate` or `deactivate` (one request for every option given) |
| `monetization.onetimeproducts.purchaseOptions.batchDelete` | `play_manage_purchase_options` `delete` with `confirmDelete`; one request per option, since Google requires each request in a batch to name a different product |
| `monetization.onetimeproducts.purchaseOptions.offers.list` | `play_list_one_time_product_offers` |
| `monetization.onetimeproducts.purchaseOptions.offers.batchGet` | `play_list_one_time_product_offers` with `offerIds` (Google has no single-offer get) |
| `monetization.onetimeproducts.purchaseOptions.offers.batchUpdate` | `play_manage_one_time_product_offer` `update` (one offer per call; `allowMissing` creates) |
| `monetization.onetimeproducts.purchaseOptions.offers.activate` | `play_manage_one_time_product_offer` `activate` |
| `monetization.onetimeproducts.purchaseOptions.offers.deactivate` | `play_manage_one_time_product_offer` `deactivate` |
| `monetization.onetimeproducts.purchaseOptions.offers.cancel` | `play_manage_one_time_product_offer` `cancel` with `confirmCancel` |
| `monetization.onetimeproducts.purchaseOptions.offers.batchDelete` | `play_manage_one_time_product_offer` `delete` with `confirmDelete` |
| `monetization.onetimeproducts.purchaseOptions.offers.batchUpdateStates` | Not exposed; `activate`, `deactivate`, and `cancel` cover each offer. |
| `inappproducts.list` | `play_list_in_app_products` |
| `inappproducts.get` | `play_list_in_app_products` with one `skus` entry |
| `inappproducts.batchGet` | `play_list_in_app_products` with several `skus` |
| `inappproducts.insert` | `play_manage_in_app_product` `insert` |
| `inappproducts.patch` | `play_manage_in_app_product` `patch` |
| `inappproducts.update` | `play_manage_in_app_product` `update` (`allowMissing` creates) |
| `inappproducts.delete` | `play_manage_in_app_product` `delete` with `confirmDelete` |
| `inappproducts.batchUpdate` | Not exposed; `update` covers each product. |
| `inappproducts.batchDelete` | Not exposed; `delete` covers each product. |

Purchases, orders, and refunds are not part of the catalog tools; see the next section.

### Release artifacts and device tooling

- **Edit-scoped writes.** `play_create_track`, `play_upload_deobfuscation_file`,
  `play_manage_expansion_file`, and `play_add_externally_hosted_apk` each open one edit, commit it
  once, and delete it if any request fails. They take the commit arguments
  (`changesInReviewBehavior`, default `errorIfInReview`).
- **Not edit-scoped.** Internal app sharing, app recovery, device tier configs, and system APK
  variants take effect when Google accepts the call; there is no commit and no undo.
  `play_manage_app_recovery` `deploy`, `cancel`, and `addTargeting` need `confirm: true`; the
  refusal names the action and, for `addTargeting`, the targeting added. Device tier configs
  cannot be changed or deleted once created.
- **Local files, checked first.** Uploads are checked before an edit is opened: extension
  (`.txt` or `.zip` deobfuscation files, `.obb` expansion files, `.apk` or `.aab` for internal
  sharing), not empty, a ZIP signature where the format is a ZIP, and Google's `maxSize` from the
  discovery document (deobfuscation 2,097,152,000 bytes; expansion 2,147,483,648; internal sharing
  APK 1,073,741,824, bundle 10,737,418,240). The type of a deobfuscation file follows its
  extension unless `deobfuscationFileType` is given. Uploads stream the file to Google's upload
  host and are never retried.
- **Downloads.** `play_download_apk` writes to an absolute `outputPath` ending in `.apk`, in a
  directory that already exists. An existing file is refused unless `overwrite: true`. The body is
  streamed to a temporary file beside the target, hashed as it arrives, and moved into place only
  when complete, so a failed or oversized download (over 4 GiB) leaves nothing behind. The tool
  returns the path, byte count, and SHA-256; the APK's bytes never reach the model. Because it
  writes to the local disk it is not read-only, so it is advertised only with
  `GOOGLE_PLAY_ENABLE_WRITES=1`. The request is the method's documented path on the API host with
  `alt=media`, never retried. A redirect is followed only to an `https` host under
  `googleapis.com` or `googleusercontent.com`; the `Authorization` header is dropped when the
  host changes, and any other redirect is refused and reported.
- **Track names.** `play_create_track` creates only closed testing tracks (the one type the API
  accepts). A `wear:` or `automotive:` prefix selects that form factor; other form factor
  prefixes are refused because `TrackConfig` cannot create them.
- `play_add_externally_hosted_apk` takes Google's `ApksAddExternallyHostedRequest` as `body`
  (`{"externallyHostedApk":{…}}`); `packageName` is filled in when missing and refused when it
  differs, and `externallyHostedUrl` must be `https`. With `track` it also releases the version
  code there (`status`, `userFraction`, and `releaseName` need `track`).
- Track names, download ids, device tier config ids, and app recovery ids are percent-encoded as
  one path segment; `.` and `..` are refused, and so is `:` in download, config, and recovery ids.

#### Coverage of Google's methods

| Google method | Tool |
|---|---|
| `edits.tracks.create` | `play_create_track` |
| `edits.tracks.patch` | Library only (`patchTrack`). The rollout, promotion, and upload tools replace the track with the retryable `PUT` (`edits.tracks.update`), which has the same body. |
| `edits.apks.upload` | `play_upload_and_release` with an `.apk` |
| `edits.apks.addexternallyhosted` | `play_add_externally_hosted_apk` |
| `edits.deobfuscationfiles.upload` | `play_upload_deobfuscation_file` |
| `edits.expansionfiles.get` | `play_get_expansion_files` |
| `edits.expansionfiles.update` | `play_manage_expansion_file` `reference` |
| `edits.expansionfiles.patch` | Library only (`patchExpansionFile`). `ExpansionFile` has two fields and only `referencesVersion` is settable, so a patch and a replace are the same request; the tool uses the retryable `PUT`. |
| `edits.expansionfiles.upload` | `play_manage_expansion_file` `upload` |
| `internalappsharingartifacts.uploadapk` | `play_upload_internal_sharing_artifact` with an `.apk` |
| `internalappsharingartifacts.uploadbundle` | `play_upload_internal_sharing_artifact` with an `.aab` |
| `generatedapks.list` | `play_list_generated_apks` |
| `generatedapks.download` | `play_download_apk` `source: generated` |
| `applications.tracks.releases.list` | `play_list_track_releases` |
| `apprecovery.list` | `play_list_app_recoveries` |
| `apprecovery.create` | `play_manage_app_recovery` `create` |
| `apprecovery.deploy` | `play_manage_app_recovery` `deploy` with `confirm` |
| `apprecovery.cancel` | `play_manage_app_recovery` `cancel` with `confirm` |
| `apprecovery.addTargeting` | `play_manage_app_recovery` `addTargeting` with `confirm` |
| `applications.deviceTierConfigs.list` | `play_list_device_tier_configs` |
| `applications.deviceTierConfigs.get` | `play_list_device_tier_configs` with `deviceTierConfigId` |
| `applications.deviceTierConfigs.create` | `play_create_device_tier_config` |
| `systemapks.variants.list` | `play_list_system_apk_variants` |
| `systemapks.variants.get` | `play_list_system_apk_variants` with `variantId` |
| `systemapks.variants.create` | `play_create_system_apk_variant` |
| `systemapks.variants.download` | `play_download_apk` `source: systemApk` |

### Purchases and orders

Orders, purchases, voided purchases, and external transactions are **not edit-scoped**, and
customers' purchase data and money are involved:

- **Two switches.** The five purchase write tools need `GOOGLE_PLAY_ENABLE_WRITES=1` *and*
  `GOOGLE_PLAY_ENABLE_PURCHASE_WRITES=1`. A call with either off is refused with a message naming
  the variable that is off, before any request. The plugin's settings never set the second one.
- **Confirmation.** Every purchase write also needs `confirm: true` (except a `defer` with
  `validateOnly: true`, which changes nothing). The refusal names the action and the order or
  purchase, with tokens and ids shortened to a prefix. The model sets this argument itself, so it
  guards against slips, not misuse; the switches are the safeguard.
- **One per call, never retried.** Each write addresses one order, purchase, or transaction, and
  is a `POST` sent once.
- **Personal data.** Reads return states, products, times, prices, and the buyer's country. They
  leave out the buyer's postal code and state, the Subscribe with Google profile (email address,
  names, profile id), obfuscated account ids, the cancellation survey's free text, developer
  payloads, and the expired-purchase context; `play_get_subscription_purchase` lists which of
  these were present. Purchase tokens are shortened in text; `structuredContent` carries the
  token of the order or voided purchase it describes (for a follow-up lookup), and only a prefix
  of a linked earlier purchase's token. See [Privacy](privacy.md).
- **Logs and errors.** Purchase tokens, order ids, and external transaction ids are never logged
  (the path segment after `tokens/`, `orders/`, and `externalTransactions/` is replaced, and query
  strings are not logged). An error names one only by a short prefix, including when Google's
  own error message repeats it.
- Tokens, order ids, and transaction ids are percent-encoded as one path segment; empty, `.`,
  `..`, and values containing `:` are refused. External transaction ids must be 1-63 characters
  from `a-zA-Z0-9_-`, as Google requires.
- `play_list_voided_purchases` accepts `startTime`/`endTime` as RFC 3339 or epoch milliseconds;
  Google filters on when it recorded the void and looks back at most 30 days. `type: 1` adds
  voided subscription purchases. It returns 100 per page by default (at most 1,000).
- `play_manage_subscription_purchase` `defer` takes `deferDays` (sent as Google's duration in
  seconds) and requires the subscription's `etag` from `play_get_subscription_purchase`.

#### Coverage of Google's methods

| Google method | Tool |
|---|---|
| `orders.get` | `play_get_orders` with one id |
| `orders.batchget` | `play_get_orders` with several ids (at most 100 per call; Google allows 1,000) |
| `orders.refund` | `play_manage_order` `refund` (`revoke` optional) |
| `orders.reviewrefund` | `play_manage_order` `reviewRefund` with `body` |
| `purchases.productsv2.getproductpurchasev2` | `play_get_product_purchase` (default, `api: v2`) |
| `purchases.products.get` | `play_get_product_purchase` with `api: v1` and `productId`; only it reports promo-code and rewarded purchases (`purchaseType`) |
| `purchases.products.acknowledge` | `play_manage_product_purchase` `acknowledge` |
| `purchases.products.consume` | `play_manage_product_purchase` `consume` |
| `purchases.subscriptionsv2.get` | `play_get_subscription_purchase` |
| `purchases.subscriptionsv2.cancel` | `play_manage_subscription_purchase` `cancel` |
| `purchases.subscriptionsv2.revoke` | `play_manage_subscription_purchase` `revoke` |
| `purchases.subscriptionsv2.defer` | `play_manage_subscription_purchase` `defer` |
| `purchases.subscriptionsv2.activateoffertargeting` | `play_manage_subscriber_plan` `activateOfferTargeting` |
| `purchases.subscriptionsv2.deactivateoffertargeting` | `play_manage_subscriber_plan` `deactivateOfferTargeting` |
| `purchases.subscriptionsv2.scheduleplantransition` | `play_manage_subscriber_plan` `schedulePlanTransition` |
| `purchases.subscriptionsv2.cancelplantransition` | `play_manage_subscriber_plan` `cancelPlanTransition` |
| `purchases.subscriptions.acknowledge` | `play_manage_subscription_purchase` `acknowledge` (the only acknowledgement method for subscriptions) |
| `purchases.subscriptions.cancel` | Library only (`cancelLegacySubscriptionPurchase`). Deprecated in favour of `subscriptionsv2.cancel`, which the tool uses. |
| `purchases.subscriptions.defer` | Library only (`deferLegacySubscriptionPurchase`). Deprecated in favour of `subscriptionsv2.defer`, which the tool uses. |
| `purchases.voidedpurchases.list` | `play_list_voided_purchases` |
| `externaltransactions.getexternaltransaction` | `play_get_external_transaction` |
| `externaltransactions.createexternaltransaction` | `play_manage_external_transaction` `create` |
| `externaltransactions.refundexternaltransaction` | `play_manage_external_transaction` `refund` |

### What the Play API cannot do

`applications.dataSafety` is **write-only**. There is no endpoint that reads back the current
published Data safety declaration, and none that distinguishes a published declaration from an
unpublished draft — verifying what is live has to happen in the Play Console UI. No MCP server
built on this API can answer that question.

Google also only returns reviews from roughly the last week. `play_list_reviews` follows Play's page
tokens for you, up to 500 reviews per call. With a filter it keeps paging past non-matching reviews,
scanning at most 2,000.

Crash and ANR data are not in the Play Developer API; the vitals tools read them from the separate
Play Developer Reporting API. An app or version with little usage may return no vitals rows at all.

## Example prompts

- "What's live on every track for com.example.app?"
- "Is the 4.2.0 rollout healthy enough to go from 10% to 25%?" (read-only unless writes are enabled)
- "Compare crash and ANR rates for version 412 with 411 over the last week, and show the top crash's stack trace."
- "Which device models have the worst ANR rate this month?"
- "Summarize this week's 1- and 2-star reviews by theme and app version."
- "Which version codes are uploaded but not assigned to any track?"
- "Halt the production rollout." (needs `GOOGLE_PLAY_ENABLE_WRITES=1`; the agent should confirm first)
- "Promote what's on internal to production at 5%."
- "Draft replies to this week's unreplied 1-star reviews on version 412, and post the ones I approve."
- "Which languages have no feature graphic, and which short descriptions are over 80 characters?"
- "Translate the en-US short description into de-DE and fr-FR and update both listings in one commit." (needs writes)
- "Is the 4.2 production release still in review?"
- "Upload build/outputs/mapping/release/mapping.txt as the deobfuscation file for version 412." (needs writes)
- "Download the universal APK Play generated for version 412 to /tmp/app-412.apk." (needs writes)
- "Which subscription base plans are still drafts, and which have no offers?"
- "What would 4.99 USD be in every region? Show Japan and Brazil."
- "Deactivate the winter offer on premium_monthly's monthly base plan." (needs writes; applies immediately)
- "What happened to order GPA.1234-5678-9012-34567, and was it refunded?"
- "Which purchases were refunded or charged back in the last week, and why?"
- "Refund order GPA.1234-5678-9012-34567 and revoke access." (needs both write switches; the agent should confirm first)
