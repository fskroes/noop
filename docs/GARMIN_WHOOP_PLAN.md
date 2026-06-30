# WHOOP × Garmin intelligence (via Apple Health)

## Context

The project is **NOOP** (`/Users/fskroes/dev/my-noop`, app target "Strand") — a local-first, fully
offline companion that reads WHOOP straps over BLE and computes recovery/strain/sleep on-device.
The user also wears a **Garmin** during workouts and wants the two combined to "enrich my
understanding of me."

Two things are already true and shape this plan:

1. **Garmin already imports** three ways (GDPR export, per-file `.fit`, Apple Health). The user chose
   the **Apple Health bridge** as the ingestion path: Garmin Connect already auto-syncs sleep, HRV,
   RHR, steps, workouts and Body Battery into Apple Health, and NOOP's `HealthKitBridge` (iOS) already
   pulls Apple Health into the store. This is the closest thing to "live Garmin Connect" that respects
   NOOP's offline/no-credentials principle. (A direct Garmin Connect cloud API is **not** a viable
   option — Garmin has no consumer API; only unofficial credential-scraping libs exist, which violate
   the app's "no account, no network in the data path" design.)
2. The multi-source intelligence substrate **already exists**: every store table is partitioned by
   `deviceId`; `FusionResolver` + `MetricArbitrationPolicy` already rank sources per-metric and
   classify agree/minorDelta/conflict; `WorkoutSource` already has cross-source workout matching; and
   the AI coach already builds a text context from the data.

The goal: surface Garmin as its **own** source distinct from WHOOP/Apple Watch, then deliver three
outputs the user picked — a **fused daily dashboard**, **AI-coach context** over both sources, and
**workout strain reconciliation** (Garmin's view of a session vs WHOOP's strain).

## The gap (why this isn't already done)

`HealthKitBridge.sync()` (`StrandiOS/Health/HealthKitBridge.swift`) lumps **everything that isn't
NOOP's own writeback** into a single `"apple-health"` bucket via the `notNoopAuthored` predicate — it
never inspects `HKSource`/`sourceRevision`, so Garmin can't be told apart from an Apple Watch. And it
**never reads `HKWorkout`** (it requests `workoutType()` permission but `sync()` only aggregates
quantities + sleep), so Garmin *workouts* — the whole point — don't arrive on this path. Finally,
`FusionSource` / `MetricArbitrationPolicy` have **no Garmin case**, so even partitioned Garmin data
wouldn't participate in fusion.

## Verification findings (code-checked 2026-06-30)

Every file/symbol the plan cites exists and behaves as described, **except** three integration sites
the plan misses or conflates. These are corrected inline in the steps below; summary:

1. **The agree/conflict chip is NOT driven by `Repository.sourceCandidates`.** It comes from
   `AppModel.buildTodayFusedRecord()` (`Strand/App/AppModel.swift:1137`), whose contributing
   `sources` array is **hardcoded** (`AppModel.swift:1152-1157`: `.whoopImport`, `.noopComputed`,
   `.appleHealth`, `.xiaomiBand`). Garmin must be added *there* for the chip to light up. The
   Repository `sourceCandidates` (L961) / `SourcedDailyMetric` (L419) edits feed the *separate*
   precedence waterfall (`resolvedSeries`, used by Compare/Today/Explore) — also worth doing, but a
   different surface. The plan's step 4 named only the Repository sites; it needs AppModel too.

2. **Garmin workouts won't surface anywhere.** `Repository.workoutRows()`
   (`Strand/Data/Repository.swift:1172-1180`) reads a **hardcoded** deviceId set — `deviceId`,
   `"apple-health"`, `computedDeviceId`, `"lifting"`. No `"garmin"`. Steps 5 (reconciliation) and 6
   (coach labelling) both read through this; without a `store.workouts(deviceId: "garmin", …)` line
   here, Garmin workouts never appear.

3. **The existing dedup will collapse the very pair step 5 wants to compare.** `workoutRows()` calls
   `WorkoutSource.dedupCrossSource` (`Repository.swift:1185`), and `WorkoutSource.classify`
   (`WorkoutSource.swift:23-32`) has **no garmin case** — a `source:"garmin"` row falls through to
   `.apple` (L31), i.e. a "thin import", so an overlapping WHOOP+Garmin session gets merged into one
   row (`preferred()` keeps WHOOP). So: the reconciliation helper (step 5) needs its **own
   non-deduped read** of the strap + `"garmin"` deviceIds, and the coach (step 6) won't see a distinct
   Garmin row for co-recorded sessions unless it reads pre-dedup too.

Smaller, confirmed notes folded into the steps:
- **Compile-forced switches (step 3):** in `MetricArbitrationPolicy`, only `tier()` and
  `sourcePriority()` are exhaustive-with-no-`default` (adding `case garmin` to `FusionSource` *won't
  build* until both get a branch). `reason()` has a `default` (optional polish). In `FusionTypes`,
  `displayName` has **no** default → also compile-forced (good, cheap safety).
- **`WorkoutSource` enum (steps 5/6):** add `case garmin` + a `s.contains("garmin")` branch in
  `classify` *before* the `.apple` fallthrough, and a `displayName`, so workouts can be labelled
  "Garmin" and reconciliation can tell the rows apart.
- **`buildContext()` is intentionally synchronous** (`AICoach.swift:527`, per its own comment). The
  cross-source agreement line (step 6) needs per-source/fused values (async) — put it in the async
  `recentWorkoutsBlock` companion or precompute, don't make `buildContext` async.
- **Store APIs all confirmed:** `WorkoutRow` (note `avgHr`/`maxHr` are `Int?` — round HR stats),
  `upsertWorkouts(_:deviceId:)`, `upsertAppleDaily`, `upsertDailyMetrics`, `upsertMetricSeries`,
  `dailyMetrics`, `AppleHealthAggregator.metricPoints` — signatures match the plan exactly.
- **`"garmin"` deviceId:** `appleDeviceId` is injected (`HealthKitBridge.init`, matches
  `AppModel.appleHealthSource = "apple-health"`). Add a sibling `garminDeviceId = "garmin"` constant
  rather than scattering the literal.
- **Android twins confirmed** at `android/app/src/main/java/com/noop/analytics/{FusionTypes,
  MetricArbitrationPolicy}.kt`; `FusionSource` there is `enum class FusionSource(val id, val
  displayName)` with `XIAOMI_BAND("xiaomi-band","Mi Band")` — add `GARMIN("garmin","Garmin")` + the
  `when` branches.

## Plan

### 1. Split Garmin out of the Apple Health bucket (iOS) — `StrandiOS/Health/HealthKitBridge.swift`
- Add a one-time `HKSourceQuery` (or inspect `sample.sourceRevision.source.bundleIdentifier`) to find
  Garmin sources (bundle id contains `garmin`, e.g. `com.garmin.connect.mobile`).
- Parameterize the existing `collect(...)` and `collectSleep(...)` helpers with a **source predicate +
  target `deviceId`**. Run each metric twice: Garmin-only → `deviceId "garmin"`; everything-else
  (excluding NOOP **and** Garmin) → `"apple-health"` as today. This keeps the change surgical and
  backward-compatible (non-Garmin users see no behaviour change).
- Upsert the Garmin bucket's `DailyMetric` / `AppleDaily` / `metricSeries` rows under `deviceId
  "garmin"` exactly as the apple path does. Reuse `AppleHealthAggregator.metricPoints` unchanged.

### 2. Import HKWorkout (Garmin + others) — `HealthKitBridge.swift`
- Add `collectWorkouts(start:end:)` reading `HKWorkout` samples. Map each to a `WorkoutRow`
  (`WhoopStore.WorkoutRow`): `sport` from `HKWorkoutActivityType` (a small name map), `durationS`,
  `energyKcal` (`totalEnergyBurned`), `distanceM` (`totalDistance`), and `avgHr`/`maxHr` from the
  workout's HR `statistics(for:)`. Route by source: Garmin workouts → `deviceId "garmin"` /
  `source "garmin"`; others → `"apple-health"`. Upsert via `store.upsertWorkouts(...)`.
- `strain` stays `nil` (never fabricate a cardiovascular strain from a thin import — matches the
  `ActivityFileImporter`/`LiftingImporter` rule already in the codebase).

### 3. Register Garmin as a fusion source — `Packages/StrandAnalytics/.../FusionTypes.swift` + `MetricArbitrationPolicy.swift`
- Add `case garmin = "garmin"` to `FusionSource` (rawValue == the `deviceId`, per the enum's existing
  contract) with `displayName "Garmin"`.
- Add a `.garmin` branch to the **compile-forced** switches in `MetricArbitrationPolicy` — `tier`
  (its 5 inner `switch source` blocks) and `sourcePriority` — which have no `default` and won't build
  otherwise; `reason` has a `default` so a branch there is optional polish. **Recommended tiers:**
  treat Garmin as a dedicated worn sensor like `.xiaomiBand` — tier
  0 for `restingHR/heartRate/hrv/spo2/skinTemp` and `sleep` stages, tier 0 for `steps` (it counts
  directly). Pick a `sourcePriority` slot (e.g. just after `appleHealth`). NB the slots are currently
  contiguous 0–6; inserting mid-list means renumbering `healthConnect`…`localCache`, or just append
  Garmin at 7 (only loses same-tier ties to those — harmless in practice). This is the one real
  *tunable* — see Decisions below.
- Adding the case **also forces a `displayName` branch** in `FusionTypes.swift` (that switch has no
  `default`) → return `"Garmin"`.
- Mirror the change in the Kotlin twins (`android/.../analytics/FusionTypes.kt`,
  `MetricArbitrationPolicy.kt`) to keep platforms value-for-value, per the file headers.

### 4. Feed Garmin into the dashboard — `Strand/App/AppModel.swift` (primary) + `Strand/Data/Repository.swift`
- **PRIMARY (the agree/conflict chip):** in `AppModel.buildTodayFusedRecord()` add
  `(.garmin, garminDeviceId)` to the hardcoded `sources` array (`AppModel.swift:1152-1157`). This is
  what assembles `FusionInput`s and runs `FusionResolver.resolve` — i.e. what actually drives the
  "Your Data, Fused" provenance pill + agreement chip. `fusionColumn` already covers
  rhr/hrv/sleep_total_min/steps/skin_temp/spo2, so Garmin's step-1 `DailyMetric` rows flow straight in
  once the source entry is added. **Without this edit the chip never shows Garmin** — the plan's
  original step 4 missed it.
- **SECONDARY (the precedence waterfall — Compare/Today/Explore):** in `sourceCandidates(forKey:)`
  (L961) and the `SourcedDailyMetric` assembly (L419), add the `"garmin"` deviceId so `resolvedSeries`
  also considers it. Different surface from the chip; both are worth doing, but they are *not* the same
  resolver — the original plan conflated them.

### 5. Workout strain reconciliation — store read + new analytics helper + a view section
- **First make Garmin workouts readable.** Add `store.workouts(deviceId: "garmin", …)` to
  `Repository.workoutRows()` (`Strand/Data/Repository.swift:1172-1180`, which today reads only
  strap/`apple-health`/computed/`lifting`). Without this Garmin workouts never reach the coach,
  Compare, or this reconciliation.
- **Watch the existing dedup.** `workoutRows()` runs `WorkoutSource.dedupCrossSource` (L1185), and
  `WorkoutSource.classify` (L23-32) has no garmin case so a `source:"garmin"` row counts as `.apple`
  (a thin import) and an overlapping WHOOP+Garmin pair gets **collapsed** — destroying exactly the pair
  this step compares. So the reconciliation must read its inputs via a **separate, non-deduped** path
  (read strap deviceId + `"garmin"` deviceId raw), not from the deduped `workoutRows()`.
- Add `case garmin` to `WorkoutSource` + a `s.contains("garmin")` branch in `classify` (before the
  `.apple` fallthrough) and a `displayName`, so the rows can be told apart and labelled.
- Reuse `WorkoutSource.sameActivity(_:_:)` to **pair** a WHOOP session with the overlapping Garmin
  workout — but do **not** call `dedupCrossSource` (it collapses them; we want both). Add a small pure
  helper (e.g. `WorkoutReconciliation` in `StrandAnalytics`) that takes the paired rows and emits the
  comparison: WHOOP `strain`/zones vs Garmin `avgHr`/`maxHr`/`energyKcal`/`distanceM`, plus the delta
  and an honest agreement label.
- Surface it as a section on the existing workout/Compare screen (`Strand/Screens/CompareView.swift`
  or the workout detail) — "Garmin saw X, WHOOP scored Y effort for this session."

### 6. AI-coach context over both sources — `Strand/AI/AICoach.swift`
- In `recentWorkoutsBlock()` (L569, reads `repo.workoutRows`) label each workout's source via
  `WorkoutSource.classify(w.source)` (WHOOP vs Garmin). **Caveat:** because `workoutRows` dedups
  (step 5), a co-recorded session shows as one row, not two — so labelling is honest per-row but won't
  list the same bout twice. If the coach should *see both*, read the non-deduped pair like step 5.
- The cross-source agreement line (e.g. `HRV: WHOOP 65ms vs Garmin 61ms (agree)`) needs per-source /
  fused values, which are **async** to read — but `buildContext()` is deliberately synchronous
  (`AICoach.swift:527`, see its own comment). So emit that line from the **async `recentWorkoutsBlock`
  companion** (or a new async block), not by making `buildContext` async. Keep it summary-only
  (no raw egress). Tweak the `systemPrompt` (L196) to note data may come from multiple wearables.

### 7. Docs/tests
- Update the stale `docs/DEVICE_SUPPORT_ROADMAP.md` Garmin line (it says "not built"; the import lanes
  exist) and note the new Apple-Health-source-split + fusion registration.
- Unit tests following existing patterns (`StrandTests/`, package `Tests/`): Garmin tiers in
  `MetricArbitrationPolicy`/`FusionResolver`; the `HKWorkout`→`WorkoutRow` mapping; and the
  reconciliation pairing (same-bout match + delta).

## Key files
- `StrandiOS/Health/HealthKitBridge.swift` — source-split read, HKWorkout import (steps 1–2)
- `Packages/StrandAnalytics/Sources/StrandAnalytics/FusionTypes.swift`, `MetricArbitrationPolicy.swift` — register Garmin (step 3)
- `Strand/Data/Repository.swift` — `sourceCandidates` / `SourcedDailyMetric` (step 4)
- `Strand/Data/WorkoutSource.swift` (reuse `sameActivity`) + new `StrandAnalytics/WorkoutReconciliation.swift` (step 5)
- `Strand/AI/AICoach.swift` — context + prompt (step 6)
- Kotlin twins under `android/.../analytics/` (step 3 parity)

## Considered and rejected
- **garmin-connect-mcp** (AGPL-3.0 TypeScript MCP server; Playwright/Chromium scrape of Garmin
  Connect's unofficial API, stored session cookies). Rejected for the in-app path: it's a Node+Chromium
  server that can't run inside a Swift iOS/macOS app, reintroduces the cloud/credentials/ToS-gray
  posture NOOP avoids, and its AGPL network-use clause clashes with NOOP's license. It's a good fit
  only for a *separate* desktop/agent workflow, which the user declined for now. Apple Health bridge
  stays the ingestion path.

## Decisions / tunables
- **Garmin trust tier in fusion (step 3).** Recommending "dedicated worn sensor" (tier 0 for vitals &
  steps, like Mi Band) because Garmin genuinely measures them — but the value arrives *mediated through
  Apple Health aggregation*, so a more conservative choice is tier 2 (phone aggregate). This only
  affects which source "wins" a tied day; both are defensible and easy to change (one table). Will use
  tier 0 unless told otherwise.
- **macOS parity.** HealthKit is iOS-only. On macOS the equivalent Garmin-via-Health path is the Apple
  Health **export.zip** import (`AppleHealthImporter`/`AppleHealthAggregator`), which today also
  doesn't split by source app. Splitting that importer by `HKSource` is a parallel follow-up; this plan
  targets the iOS live bridge the user chose. Fusion/reconciliation/coach (steps 3–6) are
  platform-agnostic and benefit both.

## Verification
1. Build & run the **iOS** target (see `docs/IOS.md` / `docs/BUILD.md`); a build signed with HealthKit
   entitlement is required (`HealthKitBridge.hasHealthKitEntitlement`).
2. With Garmin Connect installed and feeding Apple Health, enable Apple Health in NOOP and run a sync.
   Confirm a new `"garmin"` source appears with daily metrics + sleep + **workouts**, distinct from
   `"apple-health"`.
3. On a day both WHOOP and Garmin reported HRV/RHR, confirm the dashboard shows Garmin as a contributor
   with the correct agree/minorDelta/conflict chip.
4. Open a workout both devices recorded; confirm the reconciliation section shows Garmin's HR/energy vs
   WHOOP's effort and the delta.
5. With AI-coach data consent on, confirm the context includes Garmin-labelled workouts and the
   cross-source agreement lines.
6. Run the unit suites (`swift test` per package + `StrandTests`).
