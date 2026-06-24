import XCTest
import WhoopProtocol
@testable import WhoopStore

/// Guards + baseline probe for the dashboard read path that `Repository.refresh()` runs.
///
/// `refresh()` was nine sequential `await store.…` reads; the audit-P1 port collapses them into one
/// `dashboardSnapshot` call (one actor hop + one read transaction). Two things matter:
///   1. CORRECTNESS — the batched read must be byte-identical to the nine separate reads
///      (`testBatchedSnapshotMatchesNineSeparateReads`). This is the guard.
///   2. COST — measured honestly with `ContinuousClock` (NOT XCTest `measure{}`, whose
///      `Task`+expectation wrapper for async work has a ~100 ms floor that swamps the signal).
///      `printReadPathTimings` is a manual probe (no assert) documenting the real shape: read cost
///      is linear in row count and dominated by GRDB row decoding, so batching 9→1 is ~flat. The
///      real lever is reading a smaller window on first paint.
///
/// Deterministic seed (no RNG/clock) → reproducible across machines.
final class DashboardReadPathPerfTests: XCTestCase {

    private static let dev = "dev1"
    private static let computed = "dev1#computed"
    private static let apple = "apple"
    private static let seriesKeys = ["sleep_performance", "sleep_consistency", "sleep_need_min", "sleep_debt_min"]

    /// Seed `nDays` of dailies + sleeps across the three device scopes plus the four sleep series.
    /// On-disk (WAL) when `path` is given — the real app shape — else in-memory.
    private func seed(into store: WhoopStore, days nDays: Int) async throws {
        for d in [Self.dev, Self.computed, Self.apple] { try await store.upsertDevice(id: d, mac: nil, name: nil) }
        var dailies: [DailyMetric] = [], sleeps: [CachedSleepSession] = []
        var rows: [String: [MetricPoint]] = [:]
        for k in Self.seriesKeys { rows[k] = [] }
        let dayZero = 1_600_000_000
        for i in 0..<nDays {
            // Unique (year,month,day) across the whole range so no upsert dedup at scale.
            let dayKey = String(format: "20%02d-%02d-%02d", 10 + i / 336, (i / 28) % 12 + 1, i % 28 + 1)
            let startTs = dayZero + i * 86_400
            dailies.append(DailyMetric(day: dayKey, totalSleepMin: 420 + Double(i % 60), efficiency: 0.9,
                deepMin: 90, remMin: 110, lightMin: 200, disturbances: 3, restingHr: 52, avgHrv: 65,
                recovery: 70, strain: 12, exerciseCount: 1))
            sleeps.append(CachedSleepSession(startTs: startTs, endTs: startTs + 27_000, efficiency: 0.9,
                restingHr: 52, avgHrv: 65, stagesJSON: nil))
            rows["sleep_performance"]!.append(MetricPoint(day: dayKey, key: "sleep_performance", value: 85))
            rows["sleep_consistency"]!.append(MetricPoint(day: dayKey, key: "sleep_consistency", value: 80))
            rows["sleep_need_min"]!.append(MetricPoint(day: dayKey, key: "sleep_need_min", value: 480))
            rows["sleep_debt_min"]!.append(MetricPoint(day: dayKey, key: "sleep_debt_min", value: 30))
        }
        for d in [Self.dev, Self.computed, Self.apple] { _ = try await store.upsertDailyMetrics(dailies, deviceId: d) }
        for d in [Self.dev, Self.computed] { _ = try await store.upsertSleepSessions(sleeps, deviceId: d) }
        for k in Self.seriesKeys { _ = try await store.upsertMetricSeries(rows[k]!, deviceId: Self.dev) }
    }

    // MARK: - Correctness guard

    /// The batched `dashboardSnapshot` must return byte-identical results to the nine separate reads.
    func testBatchedSnapshotMatchesNineSeparateReads() async throws {
        let store = try await WhoopStore.inMemory()
        try await seed(into: store, days: 200)
        let fromDay = "2000-01-01", toDay = "2099-12-31"
        let lo = 0, hi = 4_000_000_000

        let snap = try await store.dashboardSnapshot(
            importedDeviceId: Self.dev, computedDeviceId: Self.computed, appleDeviceId: Self.apple,
            fromDay: fromDay, toDay: toDay, fromTs: lo, toTs: hi, sleepLimit: 4000,
            importedSeriesKeys: Self.seriesKeys)

        let imported = try await store.dailyMetrics(deviceId: Self.dev, from: fromDay, to: toDay)
        let computed = try await store.dailyMetrics(deviceId: Self.computed, from: fromDay, to: toDay)
        let apple = try await store.dailyMetrics(deviceId: Self.apple, from: fromDay, to: toDay)
        let impSleep = try await store.sleepSessions(deviceId: Self.dev, from: lo, to: hi, limit: 4000)
        let compSleep = try await store.sleepSessions(deviceId: Self.computed, from: lo, to: hi, limit: 4000)
        XCTAssertFalse(imported.isEmpty)
        XCTAssertEqual(snap.imported, imported)
        XCTAssertEqual(snap.computed, computed)
        XCTAssertEqual(snap.apple, apple)
        XCTAssertEqual(snap.importedSleep, impSleep)
        XCTAssertEqual(snap.computedSleep, compSleep)
        for k in Self.seriesKeys {
            let series = try await store.metricSeries(deviceId: Self.dev, key: k, from: fromDay, to: toDay)
            XCTAssertEqual(snap.importedSeries[k], series)
        }
    }

    // MARK: - Honest cost probe (ContinuousClock; prints, does not assert)

    /// Manual probe: run with `swift test -c release --filter printReadPathTimings` and read the log.
    /// Documents that read cost is linear in rows and batching 9→1 is ~flat (the dominant cost is
    /// row decoding, which both paths pay identically).
    func testPrintReadPathTimings() async throws {
        guard ProcessInfo.processInfo.environment["PERF_PROBE"] == "1" else {
            throw XCTSkip("Set PERF_PROBE=1 to run the read-path timing probe.")
        }
        for days in [120, 730, 4000] {
            let path = NSTemporaryDirectory() + "perf-\(UUID().uuidString).sqlite"
            let store = try await WhoopStore(path: path)
            defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + s) } }
            try await seed(into: store, days: days)
            _ = await timeNine(store, iters: 3)            // warmup
            let nine = await timeNine(store, iters: 20)
            let batched = await timeBatched(store, iters: 20)
            print(String(format: "READPATH days=%d  nine=%.2f ms  batched=%.2f ms  speedup=%.2fx",
                         days, nine, batched, nine / batched))
        }
    }

    private func timeNine(_ store: WhoopStore, iters: Int) async -> Double {
        let fromDay = "2000-01-01", toDay = "2099-12-31"; let lo = 0, hi = 4_000_000_000
        let t = await ContinuousClock().measure {
            for _ in 0..<iters {
                _ = (try? await store.dailyMetrics(deviceId: Self.dev, from: fromDay, to: toDay)) ?? []
                _ = (try? await store.dailyMetrics(deviceId: Self.computed, from: fromDay, to: toDay)) ?? []
                _ = (try? await store.dailyMetrics(deviceId: Self.apple, from: fromDay, to: toDay)) ?? []
                _ = (try? await store.sleepSessions(deviceId: Self.dev, from: lo, to: hi, limit: 4000)) ?? []
                _ = (try? await store.sleepSessions(deviceId: Self.computed, from: lo, to: hi, limit: 4000)) ?? []
                for k in Self.seriesKeys {
                    _ = (try? await store.metricSeries(deviceId: Self.dev, key: k, from: fromDay, to: toDay)) ?? []
                }
            }
        }
        return Double(t.components.attoseconds) / 1e18 / Double(iters) * 1000.0
    }

    private func timeBatched(_ store: WhoopStore, iters: Int) async -> Double {
        let fromDay = "2000-01-01", toDay = "2099-12-31"; let lo = 0, hi = 4_000_000_000
        let t = await ContinuousClock().measure {
            for _ in 0..<iters {
                _ = try? await store.dashboardSnapshot(importedDeviceId: Self.dev, computedDeviceId: Self.computed,
                    appleDeviceId: Self.apple, fromDay: fromDay, toDay: toDay, fromTs: lo, toTs: hi,
                    sleepLimit: 4000, importedSeriesKeys: Self.seriesKeys)
            }
        }
        return Double(t.components.attoseconds) / 1e18 / Double(iters) * 1000.0
    }
}
