# ADR-0001: Import commit seam lives in StrandImport, behind a single minimal verb

- Status: accepted
- Date: 2026-07-16

## Context

Five importer glue files in the app target (`WhoopImporter`, `WearableImporter`,
`XiaomiImporter`, `AppleHealthImport`, `ShortcutHealthImport`) each hand-rolled the same
pipeline: parsed export → store rows → upserts → Import test-mode trace. The
`add(day,key,value)` helper was copy-pasted five times, derived metrics (stress proxy,
HR-zone minutes, restorative sleep) existed only for WHOOP, the strap loop-guard existed
only in ShortcutHealthImport, and the commit choreography was untested everywhere —
the "didn't save" class of bug (#601/#749) lived exactly in this glue.

`docs/ARCHITECTURE.md` documented `StrandImport` as **parse-only**: "returns normalized
model arrays; the app maps them into the store."

## Decision

1. **Relax the parse-only contract.** `Packages/StrandImport` now also owns the commit
   half: an `ImportBatch` value (all store-shaped rows one import wants to persist,
   incl. `appleDaily`) and one `ImportCommitter.commit(batch, to: store) → CommitReport`.
   Parsers stay pure; each importer becomes a pure `ParsedExport → ImportBatch` function.
2. **Minimal interface, deferred flexibility.** We explicitly considered and rejected
   (for now) an options-driven design: `CommitOptions`, a `DerivedMetricRule` protocol,
   a `TracePolicy` protocol, dry-run mode, and a fluent `BatchBuilder`/`Importer.run`
   façade. Each is a single-adapter seam today — indirection, not a real seam. They can
   be added without breaking the one `commit` verb if a second adapter ever appears.
3. **Honest-Data and the loop-guard become types.** `MetricKey` has no raw-string
   initializer (closed measured vocabulary + `init(reference:)` that always emits
   `ref_*`; derived keys constructible only by the committer). `ImportSource`'s throwing
   initializer rejects strap device ids. Only `.whoop` provenance batches may carry
   non-nil `recovery`/`strain` daily-metric fields.
4. **Derived metrics are source-agnostic enrichment** inside the committer (pure
   `ImportBatch → ImportBatch`), applied to every Import Source carrying the raw keys.
   Persisted keys stay unchanged; consumers distinguish derived series via the
   committer's exposed `derivedKeySet`, not a key rename (a `d_*` namespace was
   rejected — it would break golden-snapshot compatibility and force catalog aliases).

## Consequences

- `ARCHITECTURE.md` §8 must be amended: "StrandImport parses to an ImportBatch; its
  ImportCommitter is the single write path into the store."
- The committer is testable in the package test target against in-memory GRDB; golden
  characterization snapshots (taken from the pre-refactor importers) define the contract.
- Wearable/Apple sources gain derived series (stress, restorative…) they never had —
  a deliberate behavior change, landed as its own commit.
- The Android port (`android/.../ingest/`) mirrors this shape in a follow-up once the
  Swift interface settles; the golden fixtures define the cross-platform contract.
- Alternative placement in `WhoopStore` was rejected: it would drag Import-trace
  semantics into the persistence package.
