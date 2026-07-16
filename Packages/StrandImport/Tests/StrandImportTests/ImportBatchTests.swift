import XCTest
import WhoopStore
@testable import StrandImport

/// Pins `ImportBatch` (#3, ADR-0001): the six store-shaped collections, the Origin the trace reads, and
/// the Honest-Data type invariant (only WHOOP may carry recovery/strain on a daily metric). Pure value
/// tests, no store, no I/O, no em-dashes.
final class ImportBatchTests: XCTestCase {

    private func whoop() throws -> ImportSource { try ImportSource(provenance: .whoop, deviceId: "my-whoop") }
    private func oura() throws -> ImportSource { try ImportSource(provenance: .oura, deviceId: "oura-import") }

    private func daily(_ day: String, recovery: Double? = nil, strain: Double? = nil,
                       rhr: Int? = 50) -> DailyMetric {
        DailyMetric(day: day, totalSleepMin: 420, efficiency: 92, deepMin: 90, remMin: 110,
                    lightMin: 210, disturbances: nil, restingHr: rhr, avgHrv: 65,
                    recovery: recovery, strain: strain, exerciseCount: nil)
    }

    // MARK: - Honest Data

    func testWhoopBatchMayCarryRecoveryAndStrain() throws {
        let batch = try ImportBatch(source: whoop(),
                                    dailyMetrics: [daily("2024-01-02", recovery: 72, strain: 55)])
        XCTAssertEqual(batch.dailyMetrics.count, 1)
        XCTAssertEqual(batch.dailyMetrics.first?.recovery, 72)
    }

    func testNonWhoopBatchRejectsRecovery() throws {
        XCTAssertThrowsError(try ImportBatch(source: oura(),
                                             dailyMetrics: [daily("2026-06-01", recovery: 81)])) { err in
            XCTAssertEqual(err as? ImportBatch.InitError, .honestDataViolation(day: "2026-06-01", field: "recovery"))
        }
    }

    func testNonWhoopBatchRejectsStrain() throws {
        XCTAssertThrowsError(try ImportBatch(source: oura(),
                                             dailyMetrics: [daily("2026-06-01", strain: 40)])) { err in
            XCTAssertEqual(err as? ImportBatch.InitError, .honestDataViolation(day: "2026-06-01", field: "strain"))
        }
    }

    func testNonWhoopBatchWithNilScoresIsFine() throws {
        // A wearable batch that leaves recovery/strain nil (the honest default) constructs cleanly.
        let batch = try ImportBatch(source: oura(),
                                    dailyMetrics: [daily("2026-06-01", recovery: nil, strain: nil)],
                                    metricPoints: [MetricPoint(day: "2026-06-01", key: "rhr", value: 49)])
        XCTAssertEqual(batch.dailyMetrics.count, 1)
        XCTAssertEqual(batch.metricPoints.count, 1)
    }

    // MARK: - Shape

    func testEmptyBatchIsEmptyAndCountsNoDays() throws {
        let batch = try ImportBatch(source: oura())
        XCTAssertTrue(batch.isEmpty)
        XCTAssertEqual(batch.distinctDailyDays, 0)
    }

    func testDistinctDailyDaysDeduplicates() throws {
        let batch = try ImportBatch(source: whoop(),
                                    dailyMetrics: [daily("2024-01-02"), daily("2024-01-02"), daily("2024-01-03")])
        XCTAssertEqual(batch.distinctDailyDays, 2)
        XCTAssertFalse(batch.isEmpty)
    }

    func testOriginCarriesParseStageCounts() throws {
        let origin = ImportBatch.Origin(importerVersion: 2, droppedRows: 3, skippedSpans: 1,
                                        parsedCounts: ["cycles": 30])
        let batch = try ImportBatch(source: whoop(), origin: origin)
        XCTAssertEqual(batch.origin.importerVersion, 2)
        XCTAssertEqual(batch.origin.droppedRows, 3)
        XCTAssertEqual(batch.origin.skippedSpans, 1)
        XCTAssertEqual(batch.origin.parsedCounts["cycles"], 30)
    }

    func testAllSixCollectionsAreCarried() throws {
        let batch = try ImportBatch(
            source: whoop(),
            dailyMetrics: [daily("2024-01-02")],
            sleepSessions: [CachedSleepSession(startTs: 1, endTs: 2, efficiency: 90, restingHr: 50,
                                               avgHrv: 65, stagesJSON: nil)],
            metricPoints: [MetricPoint(day: "2024-01-02", key: "rhr", value: 50)],
            workouts: [WorkoutRow(startTs: 10, endTs: 20, sport: "Running", source: "whoop",
                                  durationS: 10, energyKcal: nil, avgHr: nil, maxHr: nil, strain: nil,
                                  distanceM: nil, zonesJSON: nil, notes: nil)],
            journal: [JournalEntry(day: "2024-01-02", question: "Alcohol?", answeredYes: false, notes: nil)],
            appleDaily: [AppleDaily(day: "2024-01-02", steps: 100, activeKcal: nil, basalKcal: nil,
                                    vo2max: nil, avgHr: nil, maxHr: nil, walkingHr: nil, weightKg: nil)])
        XCTAssertEqual(batch.dailyMetrics.count, 1)
        XCTAssertEqual(batch.sleepSessions.count, 1)
        XCTAssertEqual(batch.metricPoints.count, 1)
        XCTAssertEqual(batch.workouts.count, 1)
        XCTAssertEqual(batch.journal.count, 1)
        XCTAssertEqual(batch.appleDaily.count, 1)
        XCTAssertFalse(batch.isEmpty)
    }
}
