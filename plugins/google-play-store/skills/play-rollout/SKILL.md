---
name: play-rollout
description: Advance, hold, halt, resume, or complete a Google Play staged rollout safely — read the current track, check crash and ANR rates and recent reviews for the rolling version, confirm with the user, then change the fraction, halt, resume, or finish at 100%, and verify the result. Use when the user asks to bump, increase, continue, pause, stop, halt, resume, finish, or fully release a Play rollout, or asks whether a rollout is safe to advance.
---

# Play staged rollout

Changes production state for real users. Every step below exists because skipping it has caused
a bad rollout before. Follow them in order.

## Preconditions

- The write tools (`play_update_rollout`, `play_halt_rollout`, `play_resume_rollout`,
  `play_complete_rollout`) only exist when writes are enabled. If they are missing, stop and tell
  the user to turn on **Enable writes** in this plugin's configuration. A server registered by
  hand instead needs `GOOGLE_PLAY_ENABLE_WRITES=1` in its `env`; the
  [server setup guide](https://github.com/ShipItSwifty/google-play-store-mcp/blob/main/guides/server-setup.md)
  covers both.
  Do not look for another way to change the rollout.
- You need the **packageName** and **track**. The track is almost always `production`, but confirm
  it.

## Steps

1. **Read.** Call `play_get_track` for the track. Find the `inProgress` or `halted` release, its
   version codes, and its current `rollout=` percentage. If there is neither, say so and stop:
   there is nothing to advance, halt, resume, or complete.
2. **Check stability.** Call `play_vitals_overview` with `versionCode` set to the rolling version
   code, and once without it (or with the previous version code) for a baseline. Compare crash
   rate and ANR rate, including the user-perceived variants, and note the dates covered and daily
   distinct users. If the rolling version is clearly worse, call `play_list_error_issues` with its
   `versionCode` for the top crashes and ANRs, and `play_list_vitals_anomalies` with `days: 7`.
   Vitals lag a day or two: a version only hours into its rollout has no data yet, so say so.
   If the call fails with a `403` naming the Play Developer Reporting API, tell the user stability
   could not be checked and why.
3. **Check reviews.** Call `play_list_reviews` with `appVersionCode` set to the rolling version code
   (`maxResults: 200`). Report the count, the average stars, and any new recurring complaint compared with the
   previous version. With fewer than ~10 reviews, say the signal is weak.
4. **Propose.** State the exact change: `production: 10% → 25%`, `halt at 10%`, `resume at 10%`, or
   `complete: 50% → 100%`. Conventional ladders are 1% → 5% → 10% → 20% → 50% → full. Recommend
   holding, or halting, if step 2 or 3 shows a regression.
5. **Confirm.** Get an explicit yes from the user for that exact package, track, and value. Never
   infer approval from an earlier message about a different step.
6. **Act.**
   - Advance: `play_update_rollout` with `userFraction` as a decimal, e.g. `0.25`.
   - Halt: `play_halt_rollout`. The fraction is preserved, so a later resume knows where it stopped.
   - Resume a halted rollout: `play_resume_rollout`, optionally with a new `userFraction`.
   - Finish: `play_complete_rollout`. This releases to every user and replaces the previous
     completed release on the track.
   - If the call fails because changes are already in review, tell the user what is in review and
     ask before retrying with `changesInReviewBehavior: cancelInReviewAndSubmit`: that cancels the
     pending review.
   - If the call says it is not known whether the changes were committed, go to step 7 before anything
     else and do not repeat the call unless the track shows the change did not apply.
7. **Verify.** Call `play_get_track` again and report the new state.

## Rules the API enforces

- `userFraction` is **exclusive**: `0 < f < 1`. `1.0` is rejected. A full rollout is
  `play_complete_rollout`.
- Play **rejects lowering** a fraction. To reduce exposure, halt.
- Every write commits its own edit and cannot be undone through the API.
