import Foundation
import GRDB

// MARK: - Batched dashboard read (audit P1)
//
// `Repository.refresh()` reloads the whole dashboard and historically issued NINE separate
// `await store.…` calls — three `dailyMetrics`, two `sleepSessions`, four `metricSeries`. Because
// `WhoopStore` is an `actor` over a SERIAL `DatabaseQueue` (see WhoopStore.swift header), those
// nine calls could never run in parallel: each hops onto the actor's single executor and blocks it
// inside its own `dbQueue.read` transaction, one after another. So nine round-trips meant nine
// actor hops AND nine separate read transactions — pure serial overhead, no concurrency to reclaim.
//
// `dashboardSnapshot` collapses all nine reads into ONE actor hop and ONE `dbQueue.read` block, so
// the queries run back-to-back on the same thread within a single read transaction (SQLite acquires
// the read snapshot once instead of nine times). The per-query SQL and row mapping are unchanged —
// each read calls the same `fetch…` primitive the individual accessors do — so the result is
// byte-identical to nine separate calls (pinned by DashboardSnapshotParityTests). This is the real
// shape of audit item P1: the speedup is from removing round-trips, not from parallelism the serial
// queue can't provide.

extension WhoopStore {

    /// Everything `Repository.refresh()` needs to rebuild the dashboard, read in one transaction.
    public struct DashboardSnapshot: Sendable {
        public let imported: [DailyMetric]
        public let computed: [DailyMetric]
        public let apple: [DailyMetric]
        public let importedSleep: [CachedSleepSession]
        public let computedSleep: [CachedSleepSession]
        /// Imported long-format sleep figures, keyed by `metricSeries` key (e.g. "sleep_performance").
        /// A key with no rows maps to `[]`, so the caller never deals with a missing entry.
        public let importedSeries: [String: [MetricPoint]]
    }

    /// Single-transaction load for the dashboard hot path. `importedDeviceId`/`computedDeviceId`/
    /// `appleDeviceId` select the three daily+sleep sources; `importedSeriesKeys` are the long-format
    /// metric keys read for `importedDeviceId` over the same day window. Day ranges use the
    /// lexicographic YYYY-MM-DD compare; sleep ranges use unix-second `startTs`.
    public func dashboardSnapshot(
        importedDeviceId: String,
        computedDeviceId: String,
        appleDeviceId: String,
        fromDay: String,
        toDay: String,
        fromTs: Int,
        toTs: Int,
        sleepLimit: Int,
        importedSeriesKeys: [String]
    ) throws -> DashboardSnapshot {
        try syncRead { db in
            var series: [String: [MetricPoint]] = [:]
            for key in importedSeriesKeys {
                series[key] = try Self.fetchMetricSeries(db, deviceId: importedDeviceId, key: key,
                                                         from: fromDay, to: toDay)
            }
            return DashboardSnapshot(
                imported: try Self.fetchDailyMetrics(db, deviceId: importedDeviceId, from: fromDay, to: toDay),
                computed: try Self.fetchDailyMetrics(db, deviceId: computedDeviceId, from: fromDay, to: toDay),
                apple: try Self.fetchDailyMetrics(db, deviceId: appleDeviceId, from: fromDay, to: toDay),
                importedSleep: try Self.fetchSleepSessions(db, deviceId: importedDeviceId, from: fromTs, to: toTs, limit: sleepLimit),
                computedSleep: try Self.fetchSleepSessions(db, deviceId: computedDeviceId, from: fromTs, to: toTs, limit: sleepLimit),
                importedSeries: series)
        }
    }
}
