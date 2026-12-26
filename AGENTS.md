# google-play-store-mcp — Agent Guidance

Single source of truth for AI agents working in this repository (Claude Code, OpenAI Codex, etc.).

## What this is

Three products in one package:

- **`GoogleAuthKit`** — Google service-account credentials, RS256 JWT → OAuth2 exchange, and
  GitHub Actions Workload Identity Federation. Scope-agnostic; also backs Firebase callers.
- **`GooglePlayKit`** — Google Play Developer API v3 client, DTOs, and the release workflow, plus
  `GooglePlayReportingClient` (reached as `client.reporting`) for the Play Developer Reporting API
  (Android vitals). Depends on `GoogleAuthKit`.
- **`google-play-store-mcp`** — MCP server over stdio (or authenticated loopback HTTP with `--http`), read-only unless `GOOGLE_PLAY_ENABLE_WRITES=1`,
  which turns on every write tool; what a write can change is limited by the permissions the
  service account holds in Play Console.

The repo also ships a Claude Code plugin (`.claude-plugin/marketplace.json` →
`plugins/google-play-store/`). It registers the server by name and carries workflow skills
(`skills/*/SKILL.md`) that teach an agent how to combine the tools.

Extracted from [ShipItSwifty](https://github.com/ShipItSwifty/shipitswifty), which consumes
`GoogleAuthKit` + `GooglePlayKit` and maps `GoogleServiceError` onto its own `ShipItError`.

## Read first on a cold start

- `Package.swift`
- `Sources/GooglePlayKit/GooglePlayReadAPI.swift` — the edit lifecycle, and the most subtle code here
- `Sources/GooglePlayMCPServer/Tools/PlayTools.swift` — the tool catalog and the write gate
  (vitals tools in `VitalsTools.swift`, the raw passthrough in `APIGetTool.swift`, product catalog
  tools in `MonetizationTools.swift` and `MonetizationWriteTools.swift`, purchase and order tools in
  `PurchaseTools.swift` and `PurchaseWriteTools.swift`, release artifact and device tooling tools in
  `ArtifactTools.swift` and `ArtifactWriteTools.swift`, developer account users, grants, and app
  signing in `AccountTools.swift` and `AccountWriteTools.swift`)
- `Sources/GooglePlayKit/GooglePlayMonetizationAPI.swift` — the catalog API: not edit-scoped, so
  every write is live the moment Google accepts it
- `Sources/GooglePlayKit/GooglePlayMediaDownload.swift` — the one path that writes to the local disk
  and the one that follows redirects on its own terms (invariant 20)
- `Sources/GooglePlayKit/GooglePlayReportingClient.swift` — the second API, and its freshness handling
- `Tests/GooglePlayKitTests/GooglePlayReadAPITests.swift`

## Hard invariants

1. **Reads never commit an edit.** Every edit-scoped read goes through
   `withReadOnlyEdit(packageName:_:)`, which deletes the edit on both the success and failure path.
   A leaked edit shows in the Play Console as a pending change and blocks a human from starting
   their own, so this is a correctness requirement, not tidiness. The delete goes through
   `discardEdit`, which sends it from an unstructured task and awaits it: a cancelled task cannot
   send a request, and a cancelled tool call is exactly when cleanup matters.
2. **Writes clean up after themselves.** A failed `uploadAndRelease` or `withCommittedEdit`
   deletes its edit before rethrowing, through `discardEdit` like the reads, so a cancellation does
   not leave the edit open; cleanup errors are discarded so they cannot mask the real failure.
   The exception: when a commit was sent and its outcome is unknown (a timeout, a lost connection,
   `408`, or `5xx`), the edit is kept and `uploadAndRelease` throws
   `GooglePlayCommitUnconfirmedError`, `withCommittedEdit` `GooglePlayEditCommitUnconfirmedError`.
   `GooglePlayUploadService.wasRefused` decides which failures are known not to have applied.
   A track `PUT` replaces every release, so a write that adds one reads the track in the same edit
   and sends back what `supersededStatuses(by:)` does not cover (a `completed` upload replaces all).
3. **One error bridge.** Every Google failure conforms to `GoogleServiceError`; downstream consumers
   bridge that protocol. Request, response, upload, and configuration failures throw
   `GoogleAPIError`; never introduce a second error enum. A failure that carries data a case cannot
   is a `struct` conforming to the protocol, with a public initializer and, in `googleAPIError`, the
   API error at its root (`GooglePlayCommitUnconfirmedError`, `GooglePlayEditCommitUnconfirmedError`,
   `GooglePlayUnfinishedReleaseError`).
4. **All public types are `Sendable`**, Swift 6 strict concurrency throughout.
5. **Nothing shells out.** No `Foundation.Process`, no SwiftyShell. This keeps both libraries
   Linux-clean.
6. **`userFraction` rides only with a staged status, and is exclusive.** Play accepts it on
   `.inProgress` *and* `.halted`, and requires `0 < userFraction < 1` — a full rollout is a
   `.completed` release, not `1.0`. `assignToTrack` strips it on `.completed`/`.draft`;
   `haltRollout` preserves it so the pause point survives; `resumeRollout` restarts from it, and
   `completeRollout` drops it.
7. **The server reuses one client per process.** `CachedClientProvider` memoizes the first
   *successful* `makeClient()` so the JWT generator's token cache survives across tool calls.
   Never construct a `GooglePlayClient` inside a tool handler; use the provider it is given.
8. **Batch edit-scoped reads.** Each edit-scoped read costs an edit create and delete. When a tool
   needs several of them, do them inside one `withReadOnlyEdit` (concurrently with `async let`,
   as `releaseOverview` does) rather than calling several `list*` helpers.
9. **Only idempotent requests are retried.** `GooglePlayClient.send` retries `GET`, `PUT`, and
   `DELETE` under `GooglePlayRetryPolicy`. Never make a `POST` retryable: a repeated edit create
   leaks an edit, and a repeated commit or upload can apply a change twice.
10. **Write tools never cancel someone else's review by default.** Play's commit default cancels
    changes already in review. The library keeps Play's default (`GooglePlayCommitOptions.default`)
    for compatibility, but every MCP tool that commits takes `PlayTools.commitArguments` and
    defaults to `errorIfInReview` via `ToolArguments.commitOptions()`.
11. **A supplied argument must parse or fail, and never trap.** Read optional numbers, integers,
    and booleans with `ToolArguments.double`, `optionalInt`, `int`, and `bool`, which throw on a
    malformed or non-finite value. Reading a malformed `userFraction` as absent once meant a staged
    release could ship to every user. Strings (`string`, `require`, `choice`) and `stringList` are
    as strict: a whole number reads as its digits and a lone string as a one-item list, and any
    other wrong type fails the call by name, so a mistyped filter is never silently dropped. Never convert a caller's `Double` with `Int(_:)` (it traps
    outside `Int`'s range; use `Int(exactly:)` or compare first), and do arithmetic on caller amounts
    with the `…ReportingOverflow` operations: a tool call must not be able to crash the process.

12. **Two APIs, two scopes, one client.** The Play Developer API (`androidpublisher.googleapis.com`,
    scope `androidpublisher`) and the Play Developer Reporting API
    (`playdeveloperreporting.googleapis.com`, scope `playdeveloperreporting`) share one
    `GooglePlayClient`: its session, retry policy, and error mapping. Each API has its own token
    provider, so the publishing token's scope never changes. Reach the Reporting API through
    `client.reporting`; never construct a second client for it.
13. **`play_api_get` stays a read.** It sends only `GET`, only to the two fixed hosts, only under
    each API's version prefix, and runs `{editId}` paths inside `withReadOnlyEdit`. It returns
    text with no `structuredContent`, because a host that prefers structured output would
    otherwise hide Google's body. Its guards check every segment and refuse spellings that would
    slip past a text comparison: empty segments and a trailing `/`, `;`, and a percent-encoded
    unreserved character (`%74okens`).

14. **A package name is validated before it reaches a path.** `ToolArguments.packageName()` accepts
    only the shape of an Android application ID (`ToolArguments.isValidPackageName`): two or more
    segments joined by single dots, each starting with an ASCII letter and continuing with ASCII
    letters, digits, or underscores. It applies to an explicit argument and to the configured
    default alike, and `play_api_get` applies it to the segment after `applications/`. Package
    names are interpolated into request paths, so one carrying `/`, `?`, `.`, or `..` would address
    a different resource than the tool names. The one exception is `play_manage_user_grant`, which
    also takes a draft app's all-digit id.
15. **Every other identifier in a path is one encoded segment.** Track names, languages, image
    ids, review ids, and edit ids go through `GooglePlayClient.pathSegment(_:name:)`, which
    percent-encodes everything outside the URL path characters (and `/`) and refuses empty, `.`,
    and `..`. Values Play issues come back unchanged, so requests stay byte-identical.
16. **Bulk deletes need an explicit confirmation.** Deleting every listing or every image of a
    type takes `confirmDeleteAll: true`, and clearing a track's testers `confirmRemoveAll: true`;
    without it the tool fails, naming what would be deleted, before any request.
17. **Product catalog writes are not edit-scoped.** Subscriptions, base plans, offers, one-time
    products, purchase options, and in-app products change the moment Google accepts the request;
    there is no edit to delete and no commit. The `play_manage_*` tools therefore take no
    `commitArguments`, and every delete, a base plan price migration, and a one-time product offer
    cancel need an explicit `confirmDelete`, `confirmPriceMigration`, or `confirmCancel`, refused
    by name before any request. Catalog ids also go through `GooglePlayClient.monetizationSegment`,
    which refuses `:` so an id cannot start a custom method (`…:archive`).
18. **One write switch; the service account's permissions are the limit.** Every tool that changes
    anything (Play state, a customer's purchase, account access, or the local disk) is
    `isReadOnly: false`, and `GOOGLE_PLAY_ENABLE_WRITES` alone decides whether those tools are
    advertised and served (`PlayTools.specs(writesEnabled:)` and `PlayTools.call`); a call to one
    with writes off is refused by name, naming that variable. What a write may actually change is
    decided by the permissions granted to the service account in Play Console, which Google
    enforces on every call. Purchase writes (refunds, subscription cancellation, revocation and
    deferral, acknowledging and consuming purchases, subscriber plan and offer changes, and
    external transactions, in `PurchaseWriteTools.swift`) each also need `confirm: true`, a weaker
    guard the model sets itself, act on one order or purchase, and are a never-retried `POST`.
19. **Purchase identifiers and email addresses stay out of logs and errors.** Purchase tokens,
    order ids, and external transaction ids go through `GooglePlayClient.purchaseSegment`, and
    developer account users' email addresses through `userSegment`; `loggablePath` replaces the
    segment after `tokens/`, `orders/`, `externalTransactions/`, and `users/` (compared after
    percent-decoding, so `%74okens/` counts; keeping only a known custom method) and drops query
    strings, and errors name them only by `abbreviatedIdentifier`
    or `abbreviatedEmail`, even when Google's error body repeats one. Purchase tool payloads leave out the buyer's address
    beyond country, profile and email fields, obfuscated account ids, survey free text, and
    developer payloads.
20. **Downloads write only where the caller says, and never hand bytes to the model.**
    `GooglePlayClient.downloadMedia` (generated and system APKs) writes to an absolute path the
    caller names, in a directory that exists, refusing an existing file unless `overwrite` is set.
    It streams to a temporary file beside the target with a byte limit, hashes as it goes, and
    moves the file into place only when complete; tools return the path, size, and SHA-256. It
    uses its own session delegate so a redirect is followed only to `https` hosts under
    `googleapis.com` or `googleusercontent.com`, with `Authorization` removed when the host
    changes; any other redirect is refused. `play_download_apk` writes to the local disk, so it is
    `isReadOnly: false` and needs `GOOGLE_PLAY_ENABLE_WRITES`, even though Play does not change.
21. **Account administration needs confirmation.** Inviting, changing, and removing developer
    account users, their per-app grants, and app signing enrollment and key rotation
    (`AccountWriteTools.swift`) can lock people out of the account or change who can ship. Each
    call needs `confirm: true`, and its refusal names the email address or app and the exact
    change. `play_list_users` is a read. The app signing tool applies only to self-hosted Cloud KMS
    keys and says so.
22. **Requests go through the cancellation-safe helper.** Send with `cancellationSafeData(for:)` or
    `cancellationSafeUpload(for:fromFile:)` (`GoogleAuthKit/CancellationSafeRequest.swift`), never
    `session.data(for:)`, and never call `task.cancel()` inside an `onCancel`
    (`CancellationSafeRequest.cancel(_:)`): on Linux, swift-corelibs-foundation's async methods
    deadlock when a request is cancelled as it completes, which `async let` and task groups do.
    The helper resumes its continuation from the first completion only (a caller's session with a
    concurrent delegate queue can complete a task twice), and resumes a task before recording it,
    so a cancellation never reaches a task that has not been resumed. Dropping that second
    completion does not make such a session safe on Linux: swift-corelibs-foundation 6.3 traps on
    its own in that case, so every public `session:` parameter documents that its delegate queue
    must be serial there.
23. **A delete reports no more than Google's answers show.** `GooglePlayClient.delete(_:)` treats a
    `404` on a retry as success, since the first attempt may have deleted the resource, but that
    `404` also fits a resource that never existed. Delete tools therefore wrap the call in
    `GooglePlayClient.recordingDeleteOutcomes(_:)` (via `PlayTools.deleteOutcome`) and, for
    `.notFoundOnRetry`, say so in the text (`PlayTools.deletionText`) and in `structuredContent`
    rather than "Deleted …". A new delete tool does the same.
24. **The HTTP listener is loopback, authenticated, and stateless-era only.** `--http`
    (`LocalHTTP.swift`) binds `127.0.0.1` on `GOOGLE_PLAY_HTTP_PORT` (default 8765) and serves
    `POST /mcp` only. `LocalHTTP.rejection(for:)` runs before the SDK sees a request, in this
    order: path (404), method (405), exact `Host` of `127.0.0.1:<port>` and no `Origin` (403),
    one `Authorization: Bearer` header equal to `GOOGLE_PLAY_HTTP_TOKEN` under a constant-time
    comparison (401), and `MCP-Protocol-Version: 2026-07-28` (400). The token must be at least 32
    printable ASCII characters or startup fails. Handshake-era clients get a 400 here: they work
    over stdio only, because the stateless transport keeps no session. The listener sets
    `Connection: close` and `Cache-Control: no-store`, refuses a body over 4 MiB (413,
    `BoundedBody`), closes a connection that has not delivered a full request within
    `requestTimeout` (30 s; the deadline ends when the request is in, so a long tool call is not
    cut short), closes connections past `maximumConnections` (64), and binds with `SO_REUSEADDR`
    so a restart does not wait out `TIME_WAIT`. The HTTP pipeline is configured with `withPipeliningAssistance: false`: the assistance stops
    reading the socket while a response is pending, so a client that hung up mid-call would go
    unnoticed and its tool call would run on; `LocalHTTPTests` closes the socket during a call
    and expects the in-flight Google request to be cancelled. Never bind another address, relax a check to make
    a client work, or log the token. `LocalHTTPTests` covers every refusal status except the 413
    over a socket (a client still sending when the server closes can lose the response, so the
    limit is tested through `BoundedBody`), the timeout, the cap, rebinding, and a real loopback
    round trip.
25. **Write approval is the SDK's multi-round-trip flow, not a private one.**
    `GOOGLE_PLAY_REQUIRE_APPROVAL` (parsed by `PlayTools.approvalRequired` with the spellings the
    write flag takes; any other value stops startup, because reading a typo as off would run
    writes unguarded) makes `WriteApproval.check` answer a write tool call with an
    `inputRequired` form elicitation. It only works for a client that declares form elicitation;
    any other client gets an error result, so a write is never approved silently. The SDK seals
    `requestState` and binds it to the tool name and a digest of the arguments, so an approval
    cannot carry over to different arguments, and `RequestStateProtection.consume`
    (`WriteApproval.consume`) makes each token single-use. The key is per process: a restart
    invalidates pending approvals. `WriteApproval.message` lists every argument of the call and what
    omitting a deciding one means; it never drops one silently, abbreviates purchase identifiers
    (invariant 19), and escapes characters that could forge a line. Add a new tool's deciding
    default to `omissionMeaning` and a new purchase identifier to `purchaseIdentifiers`. Do not read `requestState` or `inputResponses` for anything but
    this check, and do not add a path that skips it for a write spec.
26. **`--ask` answers from a fixed read-only allowlist.** `LocalAssistant.allowedTools` names the
    only tools the on-device model can call, and each must also advertise `readOnlyHint`. It runs
    with writes forced off, over an in-memory transport to the same `makeServer`. Widen the list
    only with tools that return no purchase data, email addresses, or other personal data, since
    that output goes to a model the user did not pick.

## MCP SDK and protocol

- **Use the upstream Swift MCP SDK** from SwiftPM. Import `MCP` in the server and its tests.
- **The server answers both protocol eras.** `GooglePlayMCP.makeServer` is the one registration
  the executable and the wire tests share. `ModernProtocolTests` drives it over an in-memory
  transport: discovery, direct calls without a handshake, version and metadata errors, the
  legacy handshake, and the write gate as a client sees it.
- **A cancelled tool call gets no result.** The `CallTool` handler rethrows `CancellationError`
  instead of turning it into a tool error.
- **Tools bypass the SDK's `addTool` registry on purpose.** `makeServer` installs `ListTools` and
  `CallTool` handlers through `setHandler(for:)`, so the `ToolSpec` catalog stays the one source
  for schemas, the write gate, and dispatch. Do not mix in `addTool`: the SDK warns that a
  low-level handler overrides its registry.
- **Optional protocol features are registered before `start`.** `makeServer` calls `serveSkills`
  (the embedded `plugins/` skills, `EmbeddedSkills.swift`), `serveAppResources` (the read-only
  dashboard in `PlayDashboard.swift`, linked from `play_release_overview` and
  `play_vitals_overview`), and `serveTasks`; the SDK requires all three before the transport
  starts. Tools that can run long declare `execution: .taskOptional` through
  `ToolSpec.supportsTasks`, and `CallTool` runs them with `context.runAsTask`.
- **The SDK is pinned to the 1.x line** (`from: "1.0.0"`), which commits to source compatibility
  within the major version. Check its release notes before raising the pin, and rerun
  `ModernProtocolTests` and `LocalHTTPTests`.
- **The macOS floor is 26 for the whole package, on purpose.** The SDK's graph (swift-nio
  `ByteBuffer`, swift-collections `Deque`) uses `Span`; built for an older macOS, the binary
  links `@rpath/libswiftCompatibilitySpan.dylib`, which only the build machine's toolchain
  provides, so the Homebrew binary would not launch. `scripts/check-macos-binary.sh` fails CI
  and the release when the binary links anything outside `/usr/lib` and `/System`.

## Adding an MCP tool

1. Add a `ToolSpec` to the right list: `PlayTools.releaseSpecs` or `PlayTools.releaseWriteSpecs` in
   `Sources/GooglePlayMCPServer/Tools/PlayTools.swift`, `PlayTools.storeReadSpecs` or
   `PlayTools.storeWriteSpecs` in `StoreListingTools.swift`, `PlayTools.monetizationReadSpecs` in
   `MonetizationTools.swift` or `PlayTools.monetizationWriteSpecs` in `MonetizationWriteTools.swift`,
   `PlayTools.purchaseReadSpecs` in `PurchaseTools.swift` or `PlayTools.purchaseWriteSpecs` in
   `PurchaseWriteTools.swift`, `PlayTools.artifactReadSpecs` in `ArtifactTools.swift` or
   `PlayTools.artifactWriteSpecs` in `ArtifactWriteTools.swift`, `PlayTools.accountReadSpecs` in
   `AccountTools.swift` or `PlayTools.accountWriteSpecs` in `AccountWriteTools.swift`,
   `PlayTools.vitalsSpecs` in `VitalsTools.swift`, or `PlayTools.rawSpecs` in `APIGetTool.swift`. `readSpecs` and `writeSpecs`
   concatenate the lists. The JSON Schema is derived from the
   `arguments` array, so there is no separate schema to update and no dispatch `switch` to extend.
   Declare constraints on the argument (`allowedValues`, `minimum`/`maximum`,
   `exclusiveMinimum`/`exclusiveMaximum`) so hosts can reject a bad call before it reaches Play.
2. Every spec states `isReadOnly:`; there is no default, so a write cannot be advertised as a
   read by omission. Set `isReadOnly: false` for anything that changes Play state or the local
   disk — that both gates it behind `GOOGLE_PLAY_ENABLE_WRITES` (invariant 18) and sets the
   `destructiveHint` the host shows the user. If it
   commits an edit, append `commitArguments` and pass `arguments.commitOptions()` through.
3. Return `try .rendered(text, structured: ToolOutput.X(...))`: readable text plus a `Codable`
   payload (declared in `Tools/ToolOutput.swift`, or `Tools/MonetizationOutput.swift` for the
   catalog) for `structuredContent`. MCP requires it to be
   an object, so wrap lists.
4. Back it with a method on `GooglePlayClient` (in `GooglePlayReadAPI.swift`, or the file for its
   area, such as `GooglePlayMonetizationAPI.swift`) or
   `GooglePlayReportingClient` rather than assembling requests in the tool handler.
   The host-facing `title` is derived from the name (`play_list_apks` → "List APKs"); pass
   `title:` when that reads badly.
5. Add tests in `Tests/GooglePlayMCPServerTests/PlayToolsTests.swift`. The catalog tests
   (uniqueness, gating, required arguments) cover new tools automatically.
6. Update the tool table in `guides/tools.md`, and the method's row under API coverage there
   (`python3 scripts/check-coverage.py` fails unless every method in
   `scripts/play-api-methods.txt` has exactly one row).
7. If the tool changes how an agent should sequence calls, update `GooglePlayMCP.instructions`
   in `Entry.swift` (a test checks that every `play_*` name it mentions exists) and any skill
   under `plugins/google-play-store/skills/` that should use it (`scripts/check-plugin.py` fails
   on a skill that names a tool the catalog lacks; it reads every file in `Tools/`).

## API limitations worth knowing before promising anything

- **Data safety is write-only.** `applications.dataSafety` accepts a Safety Labels CSV and returns
  an empty body. There is no read endpoint, and no published-vs-draft distinction. Verifying a Data
  safety declaration must happen in the Play Console UI.
- **Store listing writes are edit-scoped and reviewed.** Each store write tool commits one edit;
  `play_update_listings` patches languages that already have a listing and creates the rest, so
  several languages go in one call. `edits.details.update` and `edits.testers.patch` are library
  only (see the coverage table in `guides/tools.md`). Testers are Google Groups only; email lists
  are not in the API.
- **Reviews are ~7 days.** `reviews.list` will not return older reviews, however you page it.
- **Most reads need an edit.** See invariant 1.
- **Crash and ANR data come from a second API.** The Play Developer Reporting API (v1beta1) needs
  its own enablement in the Cloud project and the `playdeveloperreporting` scope; a `403` from it
  carries setup guidance. Daily vitals are only available in `America/Los_Angeles` days and lag by
  a day or two, so timeline reads first fetch the metric set's `freshnessInfo` and end there.
  `slowStartRate` and `errorCount` reject queries without `startType` / `reportType`, which the
  client always adds. Metric queries are `POST …:query`: reads, but never retried (invariant 9).
  Error issue and report searches default to the last 24 hours unless given an interval.
- **Product catalog changes are immediate (invariant 17).** `monetization.subscriptions.archive`
  is deprecated and unsupported, so it has no tool. Batch variants (`batchUpdate`,
  `batchUpdateStates`, `batchMigratePrices`, `batchDelete` of products) are not exposed: the
  single-item tools cover them. `purchaseOptions.batchDelete` rejects two requests for the same
  product, so the library sends one request per option. One-time product offers have no
  single-item `get` (only a `POST` `batchGet`), and `onetimeproducts.patch` is the one method on a
  lower-case `onetimeproducts` path. `inappproducts` is the older API: unsupported for
  subscriptions, and products converted to the new one-time product model must use
  `monetization.onetimeproducts`. Purchases, orders, and refunds have their own tools (invariants
  18 and 19).
- **Purchases and orders are not edit-scoped, and most writes cannot be undone.** There is no v1
  `purchases.subscriptions.get` any more; acknowledging a subscription is v1-only
  (`purchases.subscriptions.acknowledge`). The deprecated v1 subscription `cancel` and `defer` are
  library only; the tools use the `subscriptionsv2` methods. `purchases.products.get` (v1) is only
  needed for `purchaseType` (promo-code and rewarded purchases). Voided purchases look back at
  most 30 days. `subscriptionsv2.defer` requires the subscription's current `etag`.
- **Release artifacts.** Generated APKs, system APK variants, device tier configs, app recovery,
  internal app sharing, and `tracks.releases.list` are not edit-scoped; deobfuscation and expansion
  files, externally hosted APKs, and track creation are. `edits.tracks.patch` and
  `edits.expansionfiles.patch` are library only (the tools use the equivalent retryable `PUT`).
  The API creates only closed testing tracks, and only for the default, Wear OS, and Android
  Automotive form factors. Device tier configs cannot be changed or deleted once created. App
  recovery `deploy`, `cancel`, and `addTargeting` reach devices at once and need `confirm: true`.
  The download URL (`…:download?alt=media` on the API host) follows Google's discovery document
  and client libraries but is verified only against mocked HTTP.
- **Account administration is account-wide and immediate.** Users and grants are addressed by
  the developer account id (digits) and the user's email address, not by package; there is no
  `users.get`, so `play_list_users` pages through the account. A user Google marks `partial`
  (the account owner, or someone holding permissions the caller cannot see) cannot be fully
  managed. `appsigning.enrollApp` and `appsigning.rotateAppSigningKey` work only with a
  self-hosted Cloud KMS key; standard Play App Signing enrollment and rotation are Play Console
  only. `appstoreappsreview` and `appstorecatalog` serve third-party app store operators and have
  no tools (the two catalog reads stay reachable through `play_api_get`).
- **Replies are public and immediate.** `reviews.reply` is not edit-scoped and has no draft state;
  Play rejects replies over about 350 characters.

## Commands

```bash
swift build
swift test --enable-code-coverage --no-parallel
scripts/coverage-gate.sh
xcrun swift-format lint --recursive --strict --configuration .swift-format Sources Tests

python3 scripts/check-plugin.py
# The plugin launcher refuses to start a server too old to ask for write approval.
scripts/check-launcher.sh
# Every Google API method mapped once in guides/tools.md (not run in CI).
python3 scripts/check-coverage.py

# DocC, as CI builds it. CI treats documentation warnings as errors, and a doc comment that
# documents one parameter must document all of them. Writes to a temporary directory.
DOCS_DIR="$(mktemp -d)"
swift package --allow-writing-to-directory "$DOCS_DIR" generate-documentation \
  --target GoogleAuthKit --target GooglePlayKit \
  --enable-experimental-combined-documentation --warnings-as-errors --disable-indexing \
  --transform-for-static-hosting --hosting-base-path google-play-store-mcp \
  --output-path "$DOCS_DIR"

# MCP smoke test — both protocol eras against the real binary; lists read tools only.
swift build --product google-play-store-mcp
python3 scripts/smoke-mcp.py "$(swift build --show-bin-path)/google-play-store-mcp"
python3 scripts/smoke-http.py "$(swift build --show-bin-path)/google-play-store-mcp"

# Skill embedding is current, and SemVer library consumers still resolve.
python3 scripts/embed-skills.py --check
scripts/check-library-consumer.sh
```

## Vetting a release against a real account

Everything in the default test run uses mocked HTTP, which proves request shapes and the edit
lifecycle but not that Google accepts them. `Tests/GooglePlayKitTests/LiveIntegrationTests.swift`
closes that gap and is the intended pre-tag check. It is **read-only** — the only writes are the
throwaway edits Play requires for reads, each of which is deleted.

```bash
GOOGLE_PLAY_TEST_PACKAGE_NAME=com.example.app \
GOOGLE_PLAY_SERVICE_ACCOUNT_JSON_PATH=./service-account.json \
  swift test --filter LiveGooglePlayTests
```

Without both variables the suite skips with a message naming what is missing, so CI stays green
without credentials. Run it before merging a release PR. Its vitals test also needs the Play Developer Reporting
API enabled for the key's Cloud project.

Adding `GOOGLE_PLAY_LIVE_WRITE_TESTS=1` enables two more tests that exercise the write encoding
against Play — a track PUT and Play's own pre-commit validation — inside an edit that is then
deleted rather than committed, so the app does not change. Still uncovered live: `uploadAndRelease`
end to end, and a real staged rollout being advanced or halted, both of which need a throwaway app
with an artifact to publish.

## Commits, PR titles and releases

- **Every commit subject and PR title is a Conventional Commit**: `type: summary` or
  `type(scope): summary`, with `!` before the colon for a breaking change. This applies to commits
  pushed straight to `main` too. The `Commit Messages` workflow fails anything else; check locally with
  `scripts/check-commit-messages.sh "fix: summary"`.
- **Types.** `feat` (new behavior, minor version), `fix` and `perf` (patch), `deps` (dependency
  updates, patch; Dependabot uses it) and `revert` are released. `docs`, `chore`, `ci`, `build`,
  `test`, `refactor` and `style` release nothing on their own. Before 1.0.0 a breaking change bumps
  the minor version.
- **Release Please does the releasing.** It keeps a release PR open with the next version; merging
  that PR tags it and publishes the binaries. Do not edit version numbers, push tags or open a
  version PR by hand, and do not update version numbers in docs for a release.
- **Tags and versions are bare SemVer**, never with a `v` prefix.
- **No `CHANGELOG.md`.** Notes are on each GitHub release.
