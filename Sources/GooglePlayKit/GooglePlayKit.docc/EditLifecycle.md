# Edits are transactions

How Play's edit model shapes every call in GooglePlayKit, and the rules the library keeps.

## Overview

Tracks, bundles, and APKs live under `/applications/{package}/edits/{editId}/…`. To read or change
them you open an edit, work inside it, and then either **commit** it, which applies every change
atomically, or **delete** it, which discards them.

An abandoned edit is not harmless. It shows in the Play Console as a pending change and blocks a
person from starting their own edit until it expires. GooglePlayKit therefore attempts to delete every
throwaway or failed edit. The one it keeps is an edit whose commit may have applied.

### Reads

``GooglePlayClient/withReadOnlyEdit(packageName:_:)`` creates an edit, runs your closure, and
deletes the edit on both the success and failure paths. It never commits. Every read helper goes
through it. A deletion failure after a successful read is thrown to the caller. When the read
itself fails, cleanup is best effort and its error cannot mask the original failure. The delete is
sent even when the calling task has been cancelled, from a task the cancellation does not reach,
and the call returns only once it has finished or failed.

Each edit costs a create and a delete round trip. When you need several edit-scoped reads, do them
inside one edit. ``GooglePlayClient/releaseOverview(packageName:)`` reads tracks, bundles, and APKs
concurrently inside a single edit:

```swift
let overview = try await client.releaseOverview(packageName: "com.example.app")
print(overview.tracks)
```

Reviews, review replies, and Data safety are not edit-scoped and open no edit.

Edit deletion is retried on a transient failure, like every idempotent request. A `404` on a
retried delete does not throw: an earlier attempt may have removed the edit with only its response
lost. The same `404` would answer a delete of something that never existed, so
``GooglePlayClient/recordingDeleteOutcomes(_:)`` reports it as
``GooglePlayDeleteOutcome/notFoundOnRetry`` rather than ``GooglePlayDeleteOutcome/deleted``.

### Writes

``GooglePlayUploadService/uploadAndRelease(aabPath:apkPath:track:releaseName:releaseNotes:status:userFraction:commitOptions:rejectUnfinishedReleases:)``,
the rollout helpers, and ``GooglePlayClient/promoteRelease(packageName:fromTrack:toTrack:versionCodes:status:userFraction:releaseName:releaseNotes:commitOptions:)``
open their own edit, make their change, and commit. If a step fails or Google refuses the commit,
they delete the edit before rethrowing, a cancellation included. Cleanup errors are
discarded so they cannot mask the failure that matters. ``GooglePlayClient/withCommittedEdit(packageName:options:_:)`` gives you
the same guarantee for your own changes.

A commit that times out, loses its connection, or gets a server error may still have applied. These
writes then keep the edit and throw ``GooglePlayEditCommitUnconfirmedError``, or
``GooglePlayCommitUnconfirmedError`` for an upload, instead of reporting a plain failure. Read the
app's current state before trying again.

A commit, by default, cancels changes already in Play review and resubmits them with yours. Pass
``GooglePlayCommitOptions`` to fail instead.

### Staged rollouts

- `userFraction` is only valid on an `inProgress` or `halted` release, and must satisfy
  `0 < userFraction < 1`. A full rollout is a `completed` release, not `1.0`.
- Play rejects *lowering* a fraction. To reduce exposure, halt; resume later from the recorded
  fraction, or complete the rollout to reach every user.
- A track `PUT` replaces the whole `releases` array, so the rollout helpers send every sibling
  release back unchanged. Sending only the modified release would delete the others. A promotion, an
  externally hosted APK, and an upload that is not `completed` send back the releases the new one
  does not supersede.

### Limits of the API

- `applications.dataSafety` is write-only. There is no way to read back a published declaration.
- `reviews.list` only returns about the last seven days of reviews.
