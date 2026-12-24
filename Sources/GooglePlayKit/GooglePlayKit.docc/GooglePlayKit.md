# ``GooglePlayKit``

A Google Play Developer API v3 client: tracks and staged rollouts, uploaded bundles and APKs,
recent reviews, store listings and images, app details, testers, and the edit → upload → track →
commit release workflow. Through
``GooglePlayClient/reporting``, it also reads Android vitals from the Play Developer Reporting API.

## Overview

```swift
import GooglePlayKit

let client = try GooglePlayClient(serviceAccountJSONPath: "./service-account.json")

// Everything about the current release, from one edit.
let overview = try await client.releaseOverview(packageName: "com.example.app")
for track in overview.tracks {
    for release in track.releases ?? [] {
        print(track.track, release.status, release.userFraction ?? 1)
    }
}
```

Keep one ``GooglePlayClient`` for the life of your process. It owns the OAuth2 token cache, so
reusing it saves a JWT signature and a token exchange on every call.

Almost every Play read and write happens inside an *edit*. Read <doc:EditLifecycle> before
building on the lower-level edit methods.

## Topics

### Essentials

- ``GooglePlayClient``
- <doc:EditLifecycle>
- <doc:Releasing>

### Reading release state

- ``GooglePlayClient/releaseOverview(packageName:)``
- ``GooglePlayClient/listTracks(packageName:)``
- ``GooglePlayClient/getTrack(packageName:track:)``
- ``GooglePlayClient/listBundles(packageName:)``
- ``GooglePlayClient/listApks(packageName:)``
- ``GooglePlayClient/listReviews(packageName:maxResults:translationLanguage:scanLimit:where:)``

### Releasing and rollout control

- ``GooglePlayUploadService``
- ``GooglePlayClient/promoteRelease(packageName:fromTrack:toTrack:versionCodes:status:userFraction:releaseName:releaseNotes:commitOptions:)``
- ``GooglePlayClient/updateRollout(packageName:track:userFraction:commitOptions:)``
- ``GooglePlayClient/haltRollout(packageName:track:commitOptions:)``
- ``GooglePlayClient/resumeRollout(packageName:track:userFraction:commitOptions:)``
- ``GooglePlayClient/completeRollout(packageName:track:commitOptions:)``
- ``GooglePlayCommitOptions``
- ``GooglePlayClient/uploadDataSafetyLabels(packageName:safetyLabelsCSV:)``

### Store presence

- ``GooglePlayClient/storePresence(packageName:language:includeImages:)``
- ``GooglePlayClient/images(packageName:language:imageType:)``
- ``GooglePlayClient/trackAudience(packageName:track:)``
- ``GooglePlayClient/saveListings(packageName:_:commitOptions:)``
- ``GooglePlayClient/removeListings(packageName:languages:commitOptions:)``
- ``GooglePlayClient/removeAllListings(packageName:commitOptions:)``
- ``GooglePlayClient/uploadImages(packageName:language:imageType:files:aiGeneratedState:replaceExisting:commitOptions:)``
- ``GooglePlayClient/removeImages(packageName:language:imageType:imageIds:commitOptions:)``
- ``GooglePlayClient/removeAllImages(packageName:language:imageType:commitOptions:)``
- ``GooglePlayClient/saveAppDetails(packageName:details:commitOptions:)``
- ``GooglePlayClient/replaceTesters(packageName:track:googleGroups:commitOptions:)``
- ``GooglePlayClient/uploadDataSafetyLabels(packageName:csvFileURL:)``
- ``GooglePlayClient/checkedImageFile(at:)``
- ``GooglePlayClient/pathSegment(_:name:)``
- ``GooglePlayCommittedEdit``
- ``GooglePlayListing``
- ``GooglePlayImage``
- ``GooglePlayImageType``
- ``GooglePlayAppDetails``
- ``GooglePlayTesters``
- ``GooglePlayTrackCountryAvailability``

### Android vitals

- ``GooglePlayClient/reporting``
- ``GooglePlayReportingClient``
- ``GooglePlayVitalsMetricSet``
- ``GooglePlayVitalsTimeline``
- ``GooglePlayVitalsOverview``
- ``GooglePlayErrorIssue``
- ``GooglePlayErrorReport``
- ``GooglePlayVitalsAnomaly``
- ``GooglePlayHourInterval``

### Raw reads

- ``GooglePlayClient/getRaw(_:api:)``
- ``GooglePlayClient/API``

### Replying to reviews

- ``GooglePlayClient/replyToReview(packageName:reviewId:replyText:)``
- ``GooglePlayReviewReplyResult``

### Developer account users and grants

- ``GooglePlayClient/listUsers(developerId:pageSize:pageToken:)``
- ``GooglePlayClient/createUser(developerId:email:developerAccountPermissions:expirationTime:)``
- ``GooglePlayClient/updateUser(developerId:email:developerAccountPermissions:expiration:)``
- ``GooglePlayClient/deleteUser(developerId:email:)``
- ``GooglePlayClient/createGrant(developerId:email:packageName:appLevelPermissions:)``
- ``GooglePlayClient/updateGrant(developerId:email:packageName:appLevelPermissions:)``
- ``GooglePlayClient/deleteGrant(developerId:email:packageName:)``
- ``GooglePlayClient/isPlausibleEmail(_:)``
- ``GooglePlayClient/abbreviatedEmail(_:)``
- ``GooglePlayUser``
- ``GooglePlayGrant``
- ``GooglePlayDeveloperAccountPermission``
- ``GooglePlayAppLevelPermission``
- ``GooglePlayUserExpiration``

### App signing with a self-hosted Cloud KMS key

- ``GooglePlayClient/enrollAppSigning(packageName:request:)``
- ``GooglePlayClient/rotateAppSigningKey(packageName:request:)``
- ``GooglePlayClient/validatedKmsKeyVersion(_:)``
- ``GooglePlayClient/pemCertificate(at:)``
- ``GooglePlayClient/signingCertificateLineage(at:)``
- ``GooglePlayEnrollAppRequest``
- ``GooglePlayEnrollAppResponse``
- ``GooglePlayRotateAppSigningKeyRequest``
- ``GooglePlayRotateAppSigningKeyResponse``
- ``GooglePlayKeyRotationReason``
- ``GooglePlayCloudKmsKey``
- ``GooglePlayCloudKmsKeyAndCert``
- ``GooglePlayCertificateHashes``

### Release failures

- ``GooglePlayCommitUnconfirmedError``
- ``GooglePlayEditCommitUnconfirmedError``
- ``GooglePlayUnfinishedReleaseError``

### Reliability

- ``GooglePlayRetryPolicy``
- ``GooglePlayClient/recordingDeleteOutcomes(_:)``
- ``GooglePlayDeleteOutcome``

### Working with edits directly

- ``GooglePlayClient/withReadOnlyEdit(packageName:_:)``
- ``GooglePlayClient/withCommittedEdit(packageName:options:_:)``
- ``GooglePlayClient/createEdit(packageName:)``
- ``GooglePlayClient/validateEdit(packageName:editId:)``
- ``GooglePlayClient/commitEdit(packageName:editId:options:)``
- ``GooglePlayClient/deleteEdit(packageName:editId:)``
- ``GooglePlayClient/setTrack(packageName:editId:track:)``

### Models

- ``GooglePlayReleaseOverview``
- ``GooglePlayTrack``
- ``GooglePlayRelease``
- ``GooglePlayCountryTargeting``
- ``GooglePlayReleaseStatus``
- ``GooglePlayReleaseNote``
- ``GooglePlayBundle``
- ``GooglePlayApk``
- ``GooglePlayReview``
- ``GooglePlayReviewComment``
- ``GooglePlayTimestamp``
- ``GooglePlayDeviceMetadata``
- ``GooglePlayEdit``
