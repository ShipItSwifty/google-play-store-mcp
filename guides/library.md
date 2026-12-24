# Libraries

Browse the [DocC API reference](https://shipitswifty.github.io/google-play-store-mcp/), including
the release walkthrough and edit lifecycle. The package requires Swift 6.3 and supports Crypto 4.5.2 through 5.x.

```swift
.package(url: "https://github.com/ShipItSwifty/google-play-store-mcp.git", .upToNextMinor(from: "0.5.2"))
```

```swift
.target(name: "YourTarget", dependencies: [
    .product(name: "GooglePlayKit", package: "google-play-store-mcp"),
    .product(name: "GoogleAuthKit", package: "google-play-store-mcp"),
])
```

## Library API

```swift
import GoogleAuthKit
import GooglePlayKit

let client = try GooglePlayClient(serviceAccountJSONPath: "./service-account.json")

// Reads — what is live, and to how many users?
for track in try await client.listTracks(packageName: "com.example.app") {
    for release in track.releases ?? [] {
        print(track.track, release.status, release.userFraction ?? 1.0)
    }
}

// Tracks, bundles, and APKs together: one edit, three concurrent reads.
let overview = try await client.releaseOverview(packageName: "com.example.app")
print(overview.bundles.map(\.versionCode).max() ?? 0)

// Writes — upload and release in one committed edit.
let uploader = GooglePlayUploadService(client: client, packageName: "com.example.app")
let versionCode = try await uploader.uploadAndRelease(
    aabPath: "./build/app-release.aab",
    track: "production",
    releaseNotes: [GooglePlayReleaseNote(language: "en-US", text: "Bug fixes")],
    status: .inProgress,
    userFraction: 0.1
)

// Rollout control.
// userFraction is exclusive: 0 < f < 1. A full rollout is completeRollout, not 1.0.
try await client.updateRollout(packageName: "com.example.app", track: "production", userFraction: 0.5)
// Halting preserves the fraction, so resuming picks up where the rollout stopped.
try await client.haltRollout(packageName: "com.example.app", track: "production")
try await client.resumeRollout(packageName: "com.example.app", track: "production")
try await client.completeRollout(packageName: "com.example.app", track: "production")

// Promote what is on internal to production, without uploading again.
try await client.promoteRelease(packageName: "com.example.app", fromTrack: "internal", toTrack: "production")

// Fail instead of cancelling changes someone else already sent for review (Play's default).
try await client.haltRollout(
    packageName: "com.example.app",
    track: "production",
    commitOptions: GooglePlayCommitOptions(changesInReviewBehavior: .errorIfInReview)
)

// Reviews: filter while paging, then reply (public and immediate).
let oneStar = try await client.listReviews(packageName: "com.example.app", maxResults: 20) {
    $0.latestUserComment?.starRating == 1
}
if let review = oneStar.first {
    try await client.replyToReview(
        packageName: "com.example.app", reviewId: review.reviewId, replyText: "Thanks, fixed in 4.2.1.")
}

// Android vitals, from the Play Developer Reporting API (its own host and OAuth2 scope).
// Each timeline ends at the latest day Google has computed.
let vitals = try await client.reporting.vitalsOverview(packageName: "com.example.app", days: 7, versionCode: 412)
print(vitals.crashRate.startDate, vitals.crashRate.endDate, vitals.crashRate.rows.count)
let anrIssues = try await client.reporting.searchErrorIssues(
    packageName: "com.example.app", interval: .lastDays(7), filter: "errorIssueType = ANR",
    orderBy: "errorReportCount desc", pageSize: 10)

// Any other read, raw: the path follows the API's version prefix.
let body = try await client.getRaw("/applications/com.example.app/reviews?maxResults=1")
```

## Android vitals

`client.reporting` is a `GooglePlayReportingClient` over the Play Developer Reporting API
(`https://playdeveloperreporting.googleapis.com/v1beta1`). It shares the client's `URLSession`,
retry policy, and error mapping. A client built from credentials mints a second token with the
`playdeveloperreporting` scope on first use; the Play Developer API keeps its `androidpublisher`
token. The API must be enabled in the service account's Cloud project, and the account needs
*View app information* for the app; a `403` or `404` from it carries that guidance in its
`GoogleAPIError`. Metric set queries are `POST …:query` and, like every `POST`, are not retried.

## Edits are transactions

Almost nothing in the Play publishing API can be read outside an *edit*: tracks, bundles and APKs
all live under `/edits/{editId}/…`. An edit only changes the app when it is **committed**, and an
abandoned one shows up in the Play Console as a pending change that blocks a human from starting
their own.

`withReadOnlyEdit(packageName:_:)` therefore creates an edit, runs the read, and attempts to delete
it — never commits. Deletion failure after a successful read is reported; deletion failure after
a failed read does not replace the original error. Every read helper (`listTracks`, `getTrack`, `listBundles`, `listApks`,
`releaseOverview`) goes through it. Every write (`uploadAndRelease`, the rollout helpers,
`promoteRelease`, and the store listing and artifact writes) deletes its edit if a step fails or Google
refuses the commit. When a commit times out or gets a server error it may still have applied, so the
edit is kept and the call throws `GooglePlayCommitUnconfirmedError` (uploads) or
`GooglePlayEditCommitUnconfirmedError` (everything else). Calls that are not edit-scoped (`listReviews`, `replyToReview`) create no edit at all.

This holds when the calling task is cancelled, too: the delete is sent from an unstructured task
the cancellation does not reach, and the call returns only once it has finished or failed. The
caller still sees the original error, the cancellation included.

## Retries

The client retries idempotent requests (`GET`, `PUT`, `DELETE`) up to three times on a dropped
connection, `408`, `429`, and `500`/`502`/`503`/`504`, backing off from 0.5s and honouring
`Retry-After` up to 8s. It never retries a `POST`, so creating, committing, uploading, and
replying are each sent once. Pass `retryPolicy: .none` to any initializer to turn retries off.

A `DELETE` whose retry answers `404` does not throw: the first attempt may have deleted the
resource and only its response was lost. That `404` cannot tell this apart from a resource that
never existed, so wrap the call in `GooglePlayClient.recordingDeleteOutcomes(_:)` when you need to
say which; it returns `.deleted` for a confirmed delete and `.notFoundOnRetry` for this case. A
`404` on the first attempt always throws.

```swift
let (_, outcomes) = try await GooglePlayClient.recordingDeleteOutcomes {
    try await client.deleteSubscription(packageName: "com.example.app", productId: "premium")
}
if outcomes.contains(.notFoundOnRetry) {
    print("Already absent: deleted by an earlier attempt, or never there.")
}
```

## Errors

Every Google failure conforms to `GoogleServiceError`, so a consumer needs a single mapping to its
own error domain. `googleAPIError` is the `GoogleAPIError` at its root, when there is one:

| Thrown | When | `googleAPIError` |
| --- | --- | --- |
| `GoogleAPIError` | A request, response, upload, or configuration failure | itself |
| `GooglePlayCommitUnconfirmedError` | An upload's commit was sent and its outcome is not known | what happened to the commit, when that was an API error |
| `GooglePlayEditCommitUnconfirmedError` | The same, for any other write that commits an edit: rollouts, promotion, store listings, images, testers, artifacts | what happened to the commit, when that was an API error |
| `GooglePlayUnfinishedReleaseError` | `rejectUnfinishedReleases` stopped an upload | `invalidConfiguration` |

Classify on `googleAPIError`, but report the thrown error's own description. Handle
`GooglePlayCommitUnconfirmedError` and `GooglePlayEditCommitUnconfirmedError` before anything that would
retry: the change may already be live. New types and new `GoogleAPIError` cases may be added, so end a `switch` over the enum
with `@unknown default`, and keep a fallback for errors such as `CancellationError`.

```swift
do {
    try await uploader.uploadAndRelease(
        aabPath: "./build/app-release.aab", track: "internal", rejectUnfinishedReleases: true)
} catch let error as GooglePlayCommitUnconfirmedError {
    print("Check track \(error.track) for version code \(error.versionCode) before uploading again.")
} catch let error as GooglePlayUnfinishedReleaseError {
    print("Finish or remove the \(error.releases.count) unfinished release(s) on \(error.track).")
} catch let error as any GoogleServiceError {
    switch error.googleAPIError {
    case .apiError(let status, _): print("Google answered \(status)")
    case .jwtGenerationFailed, .invalidConfiguration: print("Check the credentials and arguments")
    case .uploadFailed, .decodingFailed, .none: print(error.localizedDescription)
    @unknown default: print(error.localizedDescription)
    }
}
```

`GoogleAPIError`'s `apiError` case unwraps Google's `{"error":{"message":…,"status":…}}` envelope,
so a 403 reads as `The caller does not have permission (PERMISSION_DENIED)` rather than raw JSON.
A missing permission is not always a `403`: purchase and order calls answer `401 … insufficient
permissions` when the service account lacks the financial permissions, so do not read every `401`
as a bad credential.

Google answers some list calls on an empty collection with a `2xx` and no body at all, rather than
`{}`. The typed requests decode a blank body as `{}`, so those lists read as empty; a type with
required fields still throws `decodingFailed`. `getRaw` returns the body as sent.

## Testing against it

`GooglePlayClient.init(tokenProvider:session:)` is public: pass a canned token and a mocked
`URLSession` to test Play-calling code without RSA signing, a network round trip, or `@testable`.

```swift
let client = GooglePlayClient(tokenProvider: { "test-token" }, session: mockSession)
```

That token also authorizes `client.reporting`. To give vitals a separately scoped token, use
`GooglePlayClient(tokenProvider:reportingTokenProvider:session:)`.

On Linux, any session you pass (mocked or not) needs a serial delegate queue, as `URLSession.shared`
and a session from `URLSession(configuration:)` have: with a concurrent one, swift-corelibs-foundation
can terminate the process when a request is cancelled as it completes. Apple platforms are not
affected.
