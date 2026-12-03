# MCP tools

## Tool catalog

Read tools are always advertised. Write tools appear only when `GOOGLE_PLAY_ENABLE_WRITES=1` —
an agent exploring release state should not be one malformed argument away from changing a
production rollout.

"Kind" is whether it reads or changes Play state. "Live-verified" is how far it has been
exercised against a real Play Console account (see [Verification status](#verification-status)).

On connect, the server also sends the host a short set of **instructions**: start with
`play_release_overview`, the 7-day review window, check vitals before advancing a rollout, which
store presence tool answers what, use `play_api_get` only when no typed tool fits, the Data safety
limitation, and whether writes are enabled. Most hosts fold these into the agent's context, so the agent does not have to learn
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

### Changes already in review

Every write that commits an edit (all of the above except `play_reply_to_review` and
`play_upload_data_safety_labels`) takes two optional arguments:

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
rather than repeated.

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
`play_upload_data_safety_labels`, and every store presence tool (listings, images, app details,
testers, country availability) are proven only against mocked HTTP. So are every vitals tool and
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
