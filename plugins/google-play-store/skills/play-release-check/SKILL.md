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
