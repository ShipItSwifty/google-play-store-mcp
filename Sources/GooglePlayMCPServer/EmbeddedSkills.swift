let embeddedSkills = [
    "play-release-check": #"""
    ---
    name: play-release-check
    description: Report what is live on Google Play for an Android app — every track, its release status and rollout percentage, the latest uploaded version code, its crash and ANR rates, and how the newest version is being received in recent reviews. Use when the user asks "what's live", "where is the rollout", "is the release healthy", or wants a pre/post-release status check for an Android package.
    ---

    # Play release check

    A read-only status report built from the `google-play-store` MCP tools. Nothing here changes Play
    state.

    ## Inputs

    - **packageName** (required), e.g. `com.example.app`. If the user did not give one, look for
      `applicationId` in `app/build.gradle(.kts)` or `package` in `AndroidManifest.xml` before asking.

    ## Steps

    1. Call `play_release_overview` once with `limit: 10`. It returns tracks and the newest bundles
       and APKs from a single throwaway edit. Do not call `play_list_tracks`, `play_list_bundles`, and
       `play_list_apks` separately. Each of those opens its own edit.
    2. Call `play_list_reviews` with `maxResults: 200`.
    3. Call `play_vitals_overview` with the version code that is rolling out (or the newest live one on
       `production`), then again without `versionCode` for the app-wide baseline. If it returns a
       `403` naming the Play Developer Reporting API, report stability as unavailable with that
       reason and carry on.
    4. If either rate looks worse for the new version, call `play_list_error_issues` with that
       `versionCode` and `limit: 5` for the top crashes and ANRs.
    5. Build the report:
       - **Per track:** status (`completed`, `inProgress`, `halted`, `draft`), version codes, and
         rollout percentage. Flag any `halted` release, and any `inProgress` release on
         `production`.
       - **Artifacts:** the highest uploaded version code, and whether it is assigned to a track yet.
         An uploaded version code on no track usually means an unfinished release.
       - **Stability:** crash rate and ANR rate for the rolling version against the app-wide figure,
         with the user-perceived variants and the dates covered. Name the top error issues, if any,
         with their cause, location, and report count.
       - **Reviews:** group by app version. For the version that is rolling out, give the review count,
         average stars, and the two or three most repeated complaints with a short quote each. Compare
         it with the previous version when both have reviews.

    ## Caveats to state, not hide

    - Reviews only cover roughly the **last 7 days**. A quiet week is not the same as no problems.
    - Review counts during a small staged rollout are low. Say how many reviews a conclusion rests on.
    - Vitals lag a day or two and are measured in Pacific time days. A version that started rolling
      out today has no vitals yet; say so instead of reporting it as stable.
    - Rates are Google's values as returned. With few users on a staged rollout, they are noisy: give
      the daily distinct users next to every rate.
    - Data safety cannot be read through the API. Point to the Play Console if it comes up.

    ## Output shape

    Lead with one sentence: what is live on production and at what percentage. Then a short per-track
    list, then stability, then the review summary. Keep it scannable.

    """#,
    "play-review-triage": #"""
    ---
    name: play-review-triage
    description: Triage recent Google Play reviews for an Android app into themes (crashes, bugs, UX, feature requests, praise), tied to app version and device, with representative quotes and counts, and optionally draft replies for approval. Use when the user asks what users are saying, wants a review digest, is looking for regressions reported in Play Store reviews, or wants to reply to reviews.
    ---

    # Play review triage

    Read-only. Uses `play_list_reviews` from the `google-play-store` MCP server.

    ## Steps

    1. Call `play_list_reviews` with the app's `packageName` and `maxResults: 500`. The tool pages
       through Play's results for you. If the user reads another language or the reviews are
       multilingual, pass `translationLanguage` (e.g. `en-US`). When the user only cares about a slice,
       filter on the server instead: `maxStars: 2` for complaints, `appVersionCode` for one build,
       `unrepliedOnly: true` for reviews still waiting on a reply.
    2. Classify each review into one primary theme:
       - **Crash / won't open**
       - **Bug**: something specific is broken
       - **Performance**: slow, battery, size
       - **UX / confusion**
       - **Feature request**
       - **Account / billing**
       - **Praise**
    3. For each theme, give the count, the average stars, the app versions and devices it shows up on,
       and one or two short verbatim quotes. Order by count × severity. Crashes and bugs on the newest
       version come first.
    4. Call out anything that appears **only on the newest app version**. That is the likeliest
       regression. When the crash theme is large, check it against `play_list_error_issues` for that
       `versionCode` so the summary says whether vitals confirm it.
    5. Note which low-star reviews already have a developer reply (`↳ replied:`) and which do not.
    6. **Replies (only if asked).** Draft a reply per review, under 350 characters, specific to what
       the reviewer reported. Show every draft with its review id and get explicit approval for each
       before calling `play_reply_to_review`. Replies are public immediately and replace any earlier
       reply. The tool exists only when writes are enabled.

    ## Limits to state

    - Google only returns about the **last 7 days** of reviews. This is a recent snapshot, not the
      app's full history.
    - Star averages over a handful of reviews are noise. Give the count next to every average.
    - Reviews show the date they were last edited; a review edited this week may have been written
      earlier.

    """#,
    "play-rollout": #"""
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

    """#,
]
