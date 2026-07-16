import XCTest
import WhoopStore
@testable import StrandImport

/// Pins the committer's trace assembly (#3, ADR-0001, Phase 1 commit 10): the exact line SHAPES, built
/// after commit from parsed-vs-persisted counts through the shared `ImportTrace` formatters, so a shared
/// report reads byte-identically to the pre-refactor importers' Import test-mode output. String fixtures;
/// the pure builder needs no store. No em-dashes.
final class ImportCommitterTraceTests: XCTestCase {

    private func daily(_ day: String) -> DailyMetric {
        DailyMetric(day: day, totalSleepMin: 420, efficiency: 92, deepMin: 90, remMin: 110,
                    lightMin: 210, disturbances: nil, restingHr: 49, avgHrv: 65,
                    recovery: nil, strain: nil, exerciseCount: nil)
    }

    private func batch(dailyDays: [String] = ["2026-06-01", "2026-06-02"],
                       droppedRows: Int = 1, importerVersion: Int = 3) throws -> ImportBatch {
        try ImportBatch(
            source: try ImportSource(provenance: .oura, deviceId: "oura-import"),
            dailyMetrics: dailyDays.map(daily),
            sleepSessions: [CachedSleepSession(startTs: 1_000, endTs: 2_000, efficiency: 92,
                                               restingHr: 48, avgHrv: 65, stagesJSON: nil)],
            metricPoints: [MetricPoint(day: "2026-06-01", key: "rhr", value: 49),
                           MetricPoint(day: "2026-06-01", key: "steps", value: 8421)],
            workouts: [WorkoutRow(startTs: 10, endTs: 20, sport: "Running", source: "oura-import",
                                  durationS: 10, energyKcal: nil, avgHr: nil, maxHr: nil, strain: nil,
                                  distanceM: nil, zonesJSON: nil, notes: nil)],
            journal: [],
            appleDaily: [],
            origin: ImportBatch.Origin(importerVersion: importerVersion, droppedRows: droppedRows,
                                       skippedSpans: 0))
    }

    // MARK: - Pure builder (string fixtures)

    func testTraceLinesForACleanCommit() throws {
        var written = CommitReport.Written()
        written.dailyMetrics = 2
        written.sleepSessions = 1
        written.metricPoints = 2
        written.workouts = 1

        let lines = ImportCommitter().makeTraceLines(for: try batch(), written: written)
        XCTAssertEqual(lines, [
            "import parser=ouraImport v=3 traceV=\(ImportTrace.traceVersion)",
            "import stage=dailyMetrics rowsIn=2 rowsOut=2 (all written)",
            "import stage=sleepSessions rowsIn=1 rowsOut=1 (all written)",
            "import stage=metricPoints rowsIn=2 rowsOut=2 (all written)",
            "import stage=workouts rowsIn=1 rowsOut=1 (all written)",
            "import rejects droppedRows=1 skippedSpans=0",
            "import dayDelta stage=dailyMetrics daysMapped=2 daysPersisted=2 (all days persisted)",
        ])
    }

    func testTraceLinesSurfaceAWriteGap() throws {
        // The store wrote fewer daily rows than were mapped: the stage + dayDelta lines flag the shortfall,
        // which is the "didn't save" / day-owner-collision tell (#601 / #749).
        var written = CommitReport.Written()
        written.dailyMetrics = 1   // one of two days did not persist
        written.sleepSessions = 1
        written.metricPoints = 2
        written.workouts = 1

        let lines = ImportCommitter().makeTraceLines(for: try batch(), written: written)
        XCTAssertTrue(lines.contains("import stage=dailyMetrics rowsIn=2 rowsOut=1 (1 not written)"), "\(lines)")
        XCTAssertTrue(lines.contains(
            "import dayDelta stage=dailyMetrics daysMapped=2 daysPersisted=1 (1 days not persisted)"), "\(lines)")
    }

    func testEmptyCollectionsEmitNoStageLine() throws {
        // journal + appleDaily are empty, so neither adds a stage line; the parser/reject/dayDelta lines stay.
        let lines = ImportCommitter().makeTraceLines(for: try batch(), written: CommitReport.Written())
        XCTAssertFalse(lines.contains { $0.contains("stage=journal") })
        XCTAssertFalse(lines.contains { $0.contains("stage=appleDaily") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("import rejects ") })
    }

    // MARK: - End to end through commit(trace:)

    func testCommitPopulatesTraceLinesFromRealPersistedCounts() async throws {
        let store = try await WhoopStore.inMemory()
        let report = try await ImportCommitter().commit(try batch(), to: store, trace: true)
        // Fresh store: every mapped row lands, so the trace reports a clean round-trip built from the
        // store's OWN post-commit change counts.
        XCTAssertEqual(report.traceLines.first, "import parser=ouraImport v=3 traceV=\(ImportTrace.traceVersion)")
        XCTAssertTrue(report.traceLines.contains("import stage=dailyMetrics rowsIn=2 rowsOut=2 (all written)"))
        XCTAssertTrue(report.traceLines.contains(
            "import dayDelta stage=dailyMetrics daysMapped=2 daysPersisted=2 (all days persisted)"))
    }

    func testTraceIsNotAssembledWhenNotRequested() async throws {
        let store = try await WhoopStore.inMemory()
        let report = try await ImportCommitter().commit(try batch(), to: store)   // trace defaults to false
        XCTAssertTrue(report.traceLines.isEmpty, "no trace assembled when the mode is off")
    }
}
