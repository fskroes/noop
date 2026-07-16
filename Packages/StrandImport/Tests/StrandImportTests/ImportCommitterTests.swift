import XCTest
import GRDB
import WhoopStore
@testable import StrandImport

/// Pins `ImportCommitter.commit` (#3, ADR-0001, Phase 1 commit 9): the fixed upsert order + change-count
/// capture, idempotent re-commit, the loop-guard's "nothing is written" guarantee, and the PARTIAL report
/// on a mid-commit failure. Drives a REAL in-memory GRDB store through the committer interface only (a fake
/// store would hide exactly the upsert-collision behaviour this glue historically got wrong). No em-dashes.
final class ImportCommitterTests: XCTestCase {

    // MARK: - Helpers

    private func rowCount(_ store: WhoopStore, _ table: String) throws -> Int {
        try store.registryWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \"\(table)\"") ?? 0
        }
    }

    private func daily(_ day: String, rhr: Int) -> DailyMetric {
        DailyMetric(day: day, totalSleepMin: 420, efficiency: 92, deepMin: 90, remMin: 110,
                    lightMin: 210, disturbances: nil, restingHr: rhr, avgHrv: 65,
                    recovery: nil, strain: nil, exerciseCount: nil)
    }

    /// A non-trivial batch touching all six collections, for an Oura-provenance source (no recovery/strain).
    private func fullBatch(rhr: Int = 49) throws -> ImportBatch {
        try ImportBatch(
            source: try ImportSource(provenance: .oura, deviceId: "oura-import"),
            dailyMetrics: [daily("2026-06-01", rhr: rhr), daily("2026-06-02", rhr: rhr + 1)],
            sleepSessions: [CachedSleepSession(startTs: 1_000, endTs: 2_000, efficiency: 92,
                                               restingHr: 48, avgHrv: 65, stagesJSON: nil)],
            metricPoints: [MetricPoint(day: "2026-06-01", key: "rhr", value: Double(rhr)),
                           MetricPoint(day: "2026-06-01", key: "steps", value: 8421)],
            workouts: [WorkoutRow(startTs: 10, endTs: 20, sport: "Running", source: "oura-import",
                                  durationS: 10, energyKcal: nil, avgHr: nil, maxHr: nil, strain: nil,
                                  distanceM: nil, zonesJSON: nil, notes: nil)],
            journal: [JournalEntry(day: "2026-06-01", question: "Alcohol?", answeredYes: false, notes: nil)],
            appleDaily: [])
    }

    // MARK: - Ordering / all stages persist

    func testCommitWritesEveryStageAndReportsTheCounts() async throws {
        let store = try await WhoopStore.inMemory()
        let report = try await ImportCommitter().commit(try fullBatch(), to: store)

        XCTAssertFalse(report.isPartial)
        XCTAssertEqual(report.written.dailyMetrics, 2)
        XCTAssertEqual(report.written.sleepSessions, 1)
        XCTAssertEqual(report.written.metricPoints, 2)
        XCTAssertEqual(report.written.journal, 1)
        XCTAssertEqual(report.written.workouts, 1)
        XCTAssertEqual(report.written.appleDaily, 0)
        XCTAssertEqual(report.written.total, 7)
        // Phase 1: no trace, no derived keys yet.
        XCTAssertTrue(report.traceLines.isEmpty)
        XCTAssertTrue(report.derivedKeys.isEmpty)

        // The counts agree with what actually landed under the source partition.
        XCTAssertEqual(try rowCount(store, "dailyMetric"), 2)
        XCTAssertEqual(try rowCount(store, "sleepSession"), 1)
        XCTAssertEqual(try rowCount(store, "metricSeries"), 2)
        XCTAssertEqual(try rowCount(store, "journal"), 1)
        XCTAssertEqual(try rowCount(store, "workout"), 1)
    }

    func testCommittedRowsAreReadableUnderTheSourcePartition() async throws {
        let store = try await WhoopStore.inMemory()
        _ = try await ImportCommitter().commit(try fullBatch(), to: store)
        let days = try await store.dailyMetrics(deviceId: "oura-import", from: "2026-06-01", to: "2026-06-30")
        XCTAssertEqual(days.map(\.day), ["2026-06-01", "2026-06-02"])
        XCTAssertEqual(days.first?.restingHr, 49)
    }

    // MARK: - Idempotence

    func testRecommittingIsIdempotentAndConverges() async throws {
        let store = try await WhoopStore.inMemory()
        let committer = ImportCommitter()
        _ = try await committer.commit(try fullBatch(rhr: 49), to: store)
        // Re-commit the SAME natural keys with an updated value: rows update in place, none duplicate.
        let second = try await committer.commit(try fullBatch(rhr: 51), to: store)
        XCTAssertFalse(second.isPartial)

        XCTAssertEqual(try rowCount(store, "dailyMetric"), 2, "re-commit must not duplicate rows")
        XCTAssertEqual(try rowCount(store, "metricSeries"), 2)
        XCTAssertEqual(try rowCount(store, "workout"), 1)

        let days = try await store.dailyMetrics(deviceId: "oura-import", from: "2026-06-01", to: "2026-06-30")
        XCTAssertEqual(days.first?.restingHr, 51, "latest value wins on conflict")
    }

    // MARK: - Loop-guard

    func testStrapLoopIsUnrepresentableSoNothingIsWritten() async throws {
        let store = try await WhoopStore.inMemory()
        // The guard fires at source construction: an imported (non-WHOOP) source can't even NAME the strap
        // partition, so there is no batch to commit and the store is never touched.
        XCTAssertThrowsError(try ImportSource(provenance: .shortcut, deviceId: "my-whoop"))
        XCTAssertEqual(try rowCount(store, "dailyMetric"), 0)
        XCTAssertEqual(try rowCount(store, "appleDaily"), 0)
    }

    // MARK: - Partial-failure report

    func testMidCommitFailureReturnsAPartialReport() async throws {
        let store = try await WhoopStore.inMemory()
        // Sabotage the `workout` table (stage 5 of 6) so the workouts upsert throws mid-commit. The earlier
        // stages (daily / sleep / metricPoints / journal) have already persisted; the report is partial.
        try await store.registryWriter.write { db in try db.execute(sql: "DROP TABLE workout") }

        do {
            _ = try await ImportCommitter().commit(try fullBatch(), to: store)
            XCTFail("expected the workouts stage to fail")
        } catch let error as CommitError {
            XCTAssertEqual(error.stage, .workouts)
            XCTAssertTrue(error.report.isPartial)
            // The stages that ran are counted; the failing + later stages are zero.
            XCTAssertEqual(error.report.written.dailyMetrics, 2)
            XCTAssertEqual(error.report.written.sleepSessions, 1)
            XCTAssertEqual(error.report.written.metricPoints, 2)
            XCTAssertEqual(error.report.written.journal, 1)
            XCTAssertEqual(error.report.written.workouts, 0)
            XCTAssertEqual(error.report.written.appleDaily, 0)
            // And they genuinely landed - a retry (after repair) resumes via the idempotent upserts.
            XCTAssertEqual(try rowCount(store, "dailyMetric"), 2)
            XCTAssertEqual(try rowCount(store, "journal"), 1)
        }
    }
}
