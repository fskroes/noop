# NOOP — Domain Glossary

Canonical domain language for NOOP. Terms here are binding: code, docs, and discussion
use these words with these meanings. (Architecture vocabulary — module, interface, seam,
depth — comes from the codebase-design skill, not this file.)

## Import

- **Import Source** — a provenance of user-owned data entering NOOP (WHOOP CSV export,
  Apple Health export, Oura/Fitbit/Garmin wearable export, Xiaomi band export, Shortcut
  health payload). Each source is partitioned in the store by its own device id.
- **ImportBatch** — the complete, neutral set of store-shaped rows one import run wants
  to persist: daily metrics, sleep sessions, metric points, workouts, journal entries.
  Produced by a pure per-source importer; contains no persistence or trace logic.
- **ImportCommitter** — the single write path from an ImportBatch into the on-device
  store. Owns upsert ordering and Import test-mode trace emission for every Import
  Source. There is exactly one committer.
- **Derived metric** — a metric NOOP computes itself from imported raw values (stress
  proxy from rhr+hrv, HR-zone minutes, restorative sleep). Derivation is source-agnostic:
  a pure enrichment over an ImportBatch, applied identically to every Import Source that
  carries the required raw keys. Distinct from a Reference metric, which is never derived
  from and never recomputed.
- **Reference metric** (`ref_*` key) — a brand's own score (e.g. Oura readiness) stored
  for browsing only; never an input to NOOP's own scores. ("HONEST DATA" rule.)
