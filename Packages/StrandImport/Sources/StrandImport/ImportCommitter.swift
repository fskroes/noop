import Foundation
import WhoopStore

// ImportCommitter.swift - the single write path from an ImportBatch into the on-device store (#3,
// ADR-0001). There is exactly one committer; every Import Source commits through this one verb.
//
// This is the "didn't save" glue (#601 / #749) made testable and uniform. The five importers each
// hand-rolled the upsert-then-count choreography, subtly divergently; the committer does it ONCE, in a
// fixed order, capturing the store's own reported change counts so a later trace can never disagree with
// what actually persisted. Upserts are idempotent (ON CONFLICT ... DO UPDATE, keyed by natural key), so
// re-committing a batch converges rather than duplicating, and a mid-commit failure returns a PARTIAL
// report (the stages that did land) so a retry can safely resume.
//
// The commit does three things in order: source-agnostic ENRICHMENT (Phase 3 - fold the Derived metrics in
// as committer-internal keys, see `ImportEnrichment`), the fixed-order upserts + change-count capture, and
// the WAL checkpoint; trace assembly (commit 10) runs strictly after, from the persisted counts. No em-dashes.
public struct ImportCommitter {

    public init() {}

    /// The stages of a commit, in the fixed order they run. Named so a partial-failure report can say
    /// exactly where a commit stopped.
    public enum Stage: String, Equatable, Sendable, CaseIterable {
        case dailyMetrics
        case sleepSessions
        case metricPoints
        case journal
        case workouts
        case appleDaily
        case checkpoint
    }

    /// Commit `batch` into `store`, writing every collection under the batch's source partition in the
    /// fixed `Stage` order, then checkpointing the WAL. Returns a `CommitReport` of the rows the store
    /// reported writing per stage. Throws `CommitError` carrying a PARTIAL report if any stage fails - the
    /// earlier stages have already persisted (each upsert is its own transaction, matching today's
    /// behaviour), so the partial counts are real and a retry converges via the idempotent upserts.
    ///
    /// When `trace` is true, the report's `traceLines` are built AFTER the commit from the batch's
    /// parse-stage counts and the store's own persisted counts, using the shared `ImportTrace` formatters
    /// (so a shared report reads identically to the pre-refactor importers' Import test-mode output). When
    /// false (the default) no trace is assembled and the import path pays nothing, exactly as today's
    /// TestCentre-gated emit does.
    @discardableResult
    public func commit(_ batch: ImportBatch, to store: WhoopStore, trace: Bool = false) async throws -> CommitReport {
        // Source-agnostic enrichment (Phase 3): fold the Derived metrics (stress proxy, restorative sleep,
        // HR-zone minutes) in as committer-internal keys BEFORE the metric-points stage, so any source
        // carrying the raw keys gets them and the trace's rowsIn reflects what actually persists. Empty for a
        // source that carries none, so the batch (and every existing snapshot) is unchanged.
        let derivedPoints = ImportEnrichment.derive(from: batch)
        let enriched = batch.appendingMetricPoints(derivedPoints)
        let derivedKeys = Set(derivedPoints.map(\.key))

        let deviceId = enriched.source.deviceId
        var written = CommitReport.Written()

        // Wrap a stage failure into a CommitError carrying the counts accumulated so far (a PARTIAL report).
        func partial(_ s: Stage, _ error: Error) -> CommitError {
            CommitError(stage: s, report: CommitReport(written: written, derivedKeys: derivedKeys,
                                                       isPartial: true), underlying: error)
        }

        // Each stage: run the upsert and record the store's reported change count, or fail with a partial
        // report. The order is fixed (dailyMetrics -> ... -> appleDaily) so two runs of the same batch
        // always touch the store the same way.
        func stage(_ s: Stage, _ keyPath: WritableKeyPath<CommitReport.Written, Int>,
                   _ op: () async throws -> Int) async throws {
            do {
                written[keyPath: keyPath] = try await op()
            } catch {
                throw partial(s, error)
            }
        }

        try await stage(.dailyMetrics, \.dailyMetrics) {
            try await store.upsertDailyMetrics(enriched.dailyMetrics, deviceId: deviceId)
        }
        try await stage(.sleepSessions, \.sleepSessions) {
            try await store.upsertSleepSessions(enriched.sleepSessions, deviceId: deviceId)
        }
        try await stage(.metricPoints, \.metricPoints) {
            try await store.upsertMetricSeries(enriched.metricPoints, deviceId: deviceId)
        }
        try await stage(.journal, \.journal) {
            try await store.upsertJournal(enriched.journal, deviceId: deviceId)
        }
        try await stage(.workouts, \.workouts) {
            try await store.upsertWorkouts(enriched.workouts, deviceId: deviceId)
        }
        try await stage(.appleDaily, \.appleDaily) {
            try await store.upsertAppleDaily(enriched.appleDaily, deviceId: deviceId)
        }

        // Checkpoint the WAL so a subsequent file-level backup carries all committed data (the pre-refactor
        // Shortcut path did this by hand; it now belongs to the one committer). A no-op on an in-memory
        // (non-WAL) store. BEST-EFFORT (`try?`), matching every pre-refactor call site (the inline Shortcut
        // checkpoint and AppModel's post-import checkpoints were all `try?`): the data has already
        // persisted, and the WAL is durable and will checkpoint later, so a truncate hiccup must NOT fail an
        // otherwise-successful import. `.checkpoint` therefore never surfaces in a CommitError; it stays a
        // Stage case only to name the final step in the fixed pipeline order.
        try? await store.checkpointWAL()

        return CommitReport(written: written,
                            traceLines: trace ? makeTraceLines(for: enriched, written: written) : [],
                            derivedKeys: derivedKeys,
                            isPartial: false)
    }

    /// The full Derived-metric key vocabulary the enrichment can mint (every `MetricKey.Derived`). Exposed
    /// so cross-source consensus views can EXCLUDE derived series: a derived value is NOOP's own computation
    /// from one source's raw inputs, not an independent measurement, so two sources' derived values agreeing
    /// is not cross-source confirmation. A committed report's `derivedKeys` is the subset actually minted
    /// for that batch; this is the closed set of everything that step could ever produce.
    public static let derivedKeySet: Set<String> = MetricKey.derivedRawValues

    /// Build the Import test-mode trace for a completed commit, strictly AFTER the fact, from the batch's
    /// parse-stage counts and the store's own persisted counts. Every line goes through the shared
    /// `ImportTrace` formatters, so the line GRAMMAR is byte-identical to today's output:
    ///
    ///   - a `parser=<kind> v=<n>` identity line (source kind + importer version);
    ///   - one `stage=<name> rowsIn rowsOut` line per NON-EMPTY collection, in commit order, where
    ///     `rowsIn` is the rows handed to the store and `rowsOut` is the rows it reported writing (so a
    ///     gap isolates the store-write "didn't save" delta, #601 / #749);
    ///   - a `rejects droppedRows skippedSpans` line from the batch's Origin;
    ///   - a `dayDelta` line for the daily stage (distinct days mapped vs persisted), the day-owner-
    ///     collision tell.
    ///
    /// Because the counts come from the store's post-commit change counts, the trace can never claim a row
    /// landed that didn't.
    ///
    /// The category token is the committer's own stable stage key (`dailyMetrics`, `sleepSessions`, ...),
    /// which is deliberately source-AGNOSTIC. Each pre-refactor importer uses its OWN category labels today
    /// (WHOOP: `cycles`/`sleeps`; Xiaomi: `days`/`sleeps`; Apple: `dailyMetric`/`appleDaily`), so there is
    /// no single "today's" label to match from one committer. Reconciling those per-source labels (either
    /// by threading a producer-supplied category name through, or by re-pinning the trace fixtures) is a
    /// Phase 2 wiring decision, made when each importer migrates onto this verb; the GRAMMAR is fixed now.
    /// `internal` (not part of the minimal public seam); pinned by string fixtures.
    func makeTraceLines(for batch: ImportBatch, written: CommitReport.Written) -> [String] {
        var lines = [ImportTrace.parserVersionLine(sourceKind: batch.source.sourceKind,
                                                   importerVersion: batch.origin.importerVersion)]
        let stages: [(Stage, Int, Int)] = [
            (.dailyMetrics, batch.dailyMetrics.count, written.dailyMetrics),
            (.sleepSessions, batch.sleepSessions.count, written.sleepSessions),
            (.metricPoints, batch.metricPoints.count, written.metricPoints),
            (.journal, batch.journal.count, written.journal),
            (.workouts, batch.workouts.count, written.workouts),
            (.appleDaily, batch.appleDaily.count, written.appleDaily),
        ]
        for (stage, rowsIn, rowsOut) in stages where rowsIn > 0 {
            lines.append(ImportTrace.stageLine(category: stage.rawValue, rowsIn: rowsIn, rowsOut: rowsOut))
        }
        lines.append(ImportTrace.rejectLine(droppedRows: batch.origin.droppedRows,
                                            skippedSpans: batch.origin.skippedSpans))
        if !batch.dailyMetrics.isEmpty {
            lines.append(ImportTrace.dayDeltaLine(category: Stage.dailyMetrics.rawValue,
                                                  daysMapped: batch.distinctDailyDays,
                                                  daysPersisted: written.dailyMetrics))
        }
        return lines
    }
}

/// The outcome of a commit: how many rows the store reported writing per stage, the trace lines (when a
/// trace was requested), and the derived-metric keys the enrichment minted for this batch.
public struct CommitReport: Equatable {

    /// Rows the store reported changed, per stage (the summed `db.changesCount` from each upsert).
    public struct Written: Equatable {
        public var dailyMetrics: Int = 0
        public var sleepSessions: Int = 0
        public var metricPoints: Int = 0
        public var journal: Int = 0
        public var workouts: Int = 0
        public var appleDaily: Int = 0

        public init() {}

        /// Total rows written across every stage.
        public var total: Int {
            dailyMetrics + sleepSessions + metricPoints + journal + workouts + appleDaily
        }
    }

    public var written: Written
    /// The Import test-mode trace lines built after commit from parsed-vs-persisted counts. Empty until
    /// commit 10 fills it (and only ever populated when a trace was requested).
    public var traceLines: [String]
    /// The derived-metric keys the enrichment step minted for THIS batch (a subset of
    /// `ImportCommitter.derivedKeySet`; empty for a source that carries none of the raw inputs). Consumers
    /// use it to exclude derived series from cross-source consensus views.
    public var derivedKeys: Set<String>
    /// True when a mid-commit failure stopped the run early (the counts are what DID persist).
    public var isPartial: Bool

    public init(written: Written = Written(), traceLines: [String] = [],
                derivedKeys: Set<String> = [], isPartial: Bool = false) {
        self.written = written
        self.traceLines = traceLines
        self.derivedKeys = derivedKeys
        self.isPartial = isPartial
    }
}

/// A commit that failed partway. `report` is the PARTIAL report (its `isPartial` is true) with the counts
/// for the stages that DID persist; `stage` is where it stopped; `underlying` is the store error.
public struct CommitError: Error, CustomStringConvertible {
    public let stage: ImportCommitter.Stage
    public let report: CommitReport
    public let underlying: Error

    public init(stage: ImportCommitter.Stage, report: CommitReport, underlying: Error) {
        self.stage = stage
        self.report = report
        self.underlying = underlying
    }

    public var description: String {
        "ImportCommitter failed at stage \(stage.rawValue): \(underlying) (partial report: \(report.written.total) rows written)"
    }
}
