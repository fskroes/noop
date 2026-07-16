# The Import Seam — ImportBatch / ImportCommitter

Visual map of the import→store seam introduced by
[ADR-0001](./adr/0001-import-commit-seam-in-strandimport.md). Terms
(Import Source, ImportBatch, ImportCommitter, Derived metric, Reference metric)
are defined in the root [`CONTEXT.md`](../CONTEXT.md).

> **Rendered view:** open [`IMPORT_SEAM.html`](./IMPORT_SEAM.html) in a browser
> for a styled, theme-aware page of the diagrams below.

## Before → after

Five importers each hand-rolled the same upsert + trace choreography:

```mermaid
graph LR
    subgraph "Before — five shallow glue files"
        W1[WHOOP CSV importer] --> S1[(WhoopStore)]
        O1[Wearable importer] --> S1
        X1[Xiaomi importer] --> S1
        A1[Apple Health import] --> S1
        H1[Shortcut import] --> S1
    end
```

```mermaid
graph LR
    subgraph "Pure producers (per Import Source)"
        W[WHOOP CSV] --> BW["batch (whoop provenance)"]
        O[Oura / Fitbit / Garmin] --> BO["batch (external)"]
        X[Xiaomi band] --> BX["batch (external)"]
        A[Apple Health export] --> BA["batch (external)"]
        H[Shortcut payload] --> BH["batch (external)"]
    end

    BW & BO & BX & BA & BH --> IB[/"ImportBatch
    dailyMetrics · sleepSessions · metricPoints
    workouts · journal · appleDaily · Origin"/]

    IB --> C{{"ImportCommitter.commit(batch, to: store)"}}

    subgraph "Behind the seam (implementation)"
        C --> E["enrich — pure, source-agnostic
        Derived metrics: stress proxy, HR-zone min, restorative"]
        E --> U["upserts, fixed order
        + WAL checkpoint"]
        U --> T["trace assembly
        parsed vs persisted counts"]
    end

    U --> S[(WhoopStore
    SQLite)]
    T --> R["CommitReport
    written counts · traceLines · derivedKeys"]
```

## What the interface guarantees

```mermaid
flowchart TB
    MK["MetricKey — no raw-string init"] -->|"measured: closed vocabulary"| OK1[core keys]
    MK -->|"init(reference:) always emits ref_*"| OK2[Reference metrics<br/>never recovery/strain]
    MK -->|"derived: committer-internal only"| OK3[Derived metrics<br/>trustworthy mark]
    IS["ImportSource — throwing init"] --> LG["strap loop-guard:
    my-whoop ids rejected before any write"]
    PV["provenance-gated batch"] --> HD["only .whoop provenance may carry
    non-nil recovery/strain (Honest Data)"]
```

- **Fixed upsert order**; trace is built strictly *after* commit from the store's
  own change counts — trace can never disagree with what persisted.
- **Idempotent**: re-committing a batch is safe; a mid-commit failure returns a
  partial report and retry converges.
- **Testing**: golden characterization snapshots (pre-refactor importer output)
  define the contract; the committer is tested against in-memory GRDB through
  this interface only.

Tracking: [#3](https://github.com/fskroes/noop/issues/3).
