import Foundation
import WhoopStore

// ImportBatch.swift - the complete, neutral set of store-shaped rows one import run wants to persist
// (#3, ADR-0001).
//
// Today each importer builds its store rows inline and hands them to the store itself, interleaving
// parse, map, upsert and trace. `ImportBatch` splits that in two: a pure per-source producer turns a
// parsed export into an ImportBatch (this value), and the single `ImportCommitter` turns an ImportBatch
// into persisted rows. The batch carries every collection the store has an upsert for, plus an `Origin`
// with the parse-stage counts the trace needs, and NOTHING else - no persistence, no trace, no store
// handle.
//
// The one rule the value itself enforces is HONEST DATA: recovery and strain are NOOP's OWN scores, so
// only a `.whoop`-provenance batch may carry them on a daily metric. A wearable/Apple/Xiaomi batch that
// tried to set `recovery`/`strain` is rejected at construction, before it can reach the store - the rule
// is a type invariant, not a convention a future importer might forget.
//
// Phase 1: the type exists and is unit-tested but nothing constructs it yet. No em-dashes.
public struct ImportBatch: Equatable {

    /// Parse-stage provenance the committer's trace assembly reads AFTER the commit. Carries only counts
    /// and the importer version - never a raw cell, a file name, or any user value.
    public struct Origin: Equatable {
        /// The per-importer column->store mapping revision, stamped into the trace `parser=... v=` line.
        public var importerVersion: Int
        /// Rows the parser produced but the batch producer dropped as unusable (a tolerant skip, e.g. a
        /// cycle with no wake day, a non-nap sleep with no onset). The trace `rejects droppedRows=` value.
        public var droppedRows: Int
        /// Tolerant-import spans the pre-parse sanitizer scrubbed (Apple Health only; 0 elsewhere). The
        /// trace `rejects ... skippedSpans=` value.
        public var skippedSpans: Int
        /// Per-category parser output counts (e.g. `["cycles": 30, "workouts": 12]`), kept for diagnostics
        /// and forward-compatibility. The Phase 1 trace derives its stage `rowsIn` from the batch's own
        /// collection sizes (the rows actually handed to the store), not from these.
        public var parsedCounts: [String: Int]

        public init(importerVersion: Int = 1, droppedRows: Int = 0, skippedSpans: Int = 0,
                    parsedCounts: [String: Int] = [:]) {
            self.importerVersion = importerVersion
            self.droppedRows = droppedRows
            self.skippedSpans = skippedSpans
            self.parsedCounts = parsedCounts
        }
    }

    /// Why a batch could not be constructed.
    public enum InitError: Error, Equatable, CustomStringConvertible {
        /// A non-WHOOP batch carried a NOOP score (recovery/strain) on a daily metric - the Honest-Data
        /// rule. `field` is `"recovery"` or `"strain"`; `day` locates the offending row.
        case honestDataViolation(day: String, field: String)

        public var description: String {
            switch self {
            case .honestDataViolation(let day, let field):
                return "ImportBatch: only .whoop provenance may set \(field) (found on daily metric \(day))"
            }
        }
    }

    /// Where every row is written and under what provenance. Also owns the strap loop-guard (see
    /// `ImportSource`), so a batch can never target the strap unless it is WHOOP's own.
    public let source: ImportSource
    /// Wide daily-summary rows -> `dailyMetric`.
    public let dailyMetrics: [DailyMetric]
    /// Sleep sessions (stage breakdown as JSON) -> `sleepSession`.
    public let sleepSessions: [CachedSleepSession]
    /// Long-format scalar points -> `metricSeries`.
    public let metricPoints: [MetricPoint]
    /// Workouts -> `workout`.
    public let workouts: [WorkoutRow]
    /// Journal answers -> `journal`.
    public let journal: [JournalEntry]
    /// Apple-Health daily aggregates -> `appleDaily`.
    public let appleDaily: [AppleDaily]
    /// Parse-stage counts for the post-commit trace.
    public let origin: Origin

    /// Build a batch, enforcing the Honest-Data rule. Throws `honestDataViolation` when a non-WHOOP
    /// provenance carries a non-nil `recovery` or `strain` on any daily metric. Every collection defaults
    /// to empty so a producer only names the collections it fills.
    public init(source: ImportSource,
                dailyMetrics: [DailyMetric] = [],
                sleepSessions: [CachedSleepSession] = [],
                metricPoints: [MetricPoint] = [],
                workouts: [WorkoutRow] = [],
                journal: [JournalEntry] = [],
                appleDaily: [AppleDaily] = [],
                origin: Origin = Origin()) throws {
        if !source.provenance.mayCarryNoopScores {
            for m in dailyMetrics {
                if m.recovery != nil { throw InitError.honestDataViolation(day: m.day, field: "recovery") }
                if m.strain != nil { throw InitError.honestDataViolation(day: m.day, field: "strain") }
            }
        }
        self.source = source
        self.dailyMetrics = dailyMetrics
        self.sleepSessions = sleepSessions
        self.metricPoints = metricPoints
        self.workouts = workouts
        self.journal = journal
        self.appleDaily = appleDaily
        self.origin = origin
    }

    /// Internal, non-throwing initializer that trusts its inputs (no Honest-Data re-validation). For
    /// same-module batch-to-batch transforms - specifically the committer's enrichment - that only ADD
    /// derived metric points to an already-valid batch, so the recovery/strain invariant, which enrichment
    /// never touches, has already been checked at the batch's original construction.
    private init(unchecked source: ImportSource, dailyMetrics: [DailyMetric],
                 sleepSessions: [CachedSleepSession], metricPoints: [MetricPoint],
                 workouts: [WorkoutRow], journal: [JournalEntry], appleDaily: [AppleDaily],
                 origin: Origin) {
        self.source = source
        self.dailyMetrics = dailyMetrics
        self.sleepSessions = sleepSessions
        self.metricPoints = metricPoints
        self.workouts = workouts
        self.journal = journal
        self.appleDaily = appleDaily
        self.origin = origin
    }

    /// A copy of this batch with `extra` metric points appended to `metricPoints`, everything else
    /// unchanged. The committer folds its enrichment output (Derived metrics) in through here so the
    /// commit + trace see a single metric-points collection. Returns `self` when there is nothing to add.
    func appendingMetricPoints(_ extra: [MetricPoint]) -> ImportBatch {
        guard !extra.isEmpty else { return self }
        return ImportBatch(unchecked: source, dailyMetrics: dailyMetrics, sleepSessions: sleepSessions,
                           metricPoints: metricPoints + extra, workouts: workouts, journal: journal,
                           appleDaily: appleDaily, origin: origin)
    }

    /// Distinct local days the batch maps a daily metric for - the trace `dayDelta daysMapped` value.
    /// (A daily metric is keyed by (deviceId, day), so this is the count of distinct days it would own.)
    public var distinctDailyDays: Int { Set(dailyMetrics.map(\.day)).count }

    /// True when the batch would write nothing.
    public var isEmpty: Bool {
        dailyMetrics.isEmpty && sleepSessions.isEmpty && metricPoints.isEmpty
            && workouts.isEmpty && journal.isEmpty && appleDaily.isEmpty
    }
}
