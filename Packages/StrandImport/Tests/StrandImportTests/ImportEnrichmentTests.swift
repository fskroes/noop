import XCTest
import WhoopStore
@testable import StrandImport

/// Pins the committer's source-agnostic enrichment (#3, ADR-0001, Phase 3 commit 17): the derivation math
/// (stress proxy, restorative sleep, HR-zone minutes) moved out of the WHOOP producer into a pure
/// `ImportBatch -> [MetricPoint]` step the committer runs for EVERY source that carries the raw keys. The
/// values here are byte-pinned to the pre-refactor WHOOP output (see whoop_golden.txt), so the WHOOP
/// snapshot stays identical; the source-agnostic cases pin the deliberate behavior change (a non-WHOOP
/// source carrying the raw keys now gains the same derived series). No em-dashes.
final class ImportEnrichmentTests: XCTestCase {

    // MARK: - Helpers

    private func point(_ points: [MetricPoint], _ day: String, _ key: String) -> Double? {
        points.first { $0.day == day && $0.key == key }?.value
    }

    /// A WHOOP-provenance batch carrying the raw keys the enrichment reads, matching the golden fixture's
    /// two-day shape (rhr/hrv baseline, sleep durations, one zoned workout on 2024-01-02).
    private func whoopRawBatch() throws -> ImportBatch {
        let workoutStart = 1_704_214_800   // 2024-01-02 17:00:00 UTC
        return try ImportBatch(
            source: try ImportSource(provenance: .whoop, deviceId: "my-whoop"),
            metricPoints: [
                MetricPoint(day: "2024-01-02", key: "rhr", value: 52),
                MetricPoint(day: "2024-01-02", key: "hrv", value: 68.4),
                MetricPoint(day: "2024-01-02", key: "sleep_deep_min", value: 95),
                MetricPoint(day: "2024-01-02", key: "sleep_rem_min", value: 115),
                MetricPoint(day: "2024-01-02", key: "sleep_total_min", value: 420),
                MetricPoint(day: "2024-01-03", key: "rhr", value: 58),
                MetricPoint(day: "2024-01-03", key: "hrv", value: 41.2),
                MetricPoint(day: "2024-01-03", key: "sleep_deep_min", value: 70),
                MetricPoint(day: "2024-01-03", key: "sleep_rem_min", value: 100),
                MetricPoint(day: "2024-01-03", key: "sleep_total_min", value: 390),
            ],
            workouts: [
                WorkoutRow(startTs: workoutStart, endTs: workoutStart + 2_700, sport: "Running",
                           source: "whoop", durationS: 2_700, energyKcal: nil, avgHr: nil, maxHr: nil,
                           strain: nil, distanceM: nil,
                           zonesJSON: "{\"z1\":5,\"z2\":20,\"z3\":40,\"z4\":30,\"z5\":5}", notes: nil),
            ])
    }

    // MARK: - The derivation math (byte-pinned to the pre-refactor WHOOP output)

    func testStressProxyMatchesThePreRefactorMath() throws {
        let derived = ImportEnrichment.derive(from: try whoopRawBatch())
        // baseline rhr mean=55 std=3, hrv mean=54.8 std=13.6; z=0.6*((rhr-m)/s) - 0.6*((hrv-m)/s)
        XCTAssertEqual(try XCTUnwrap(point(derived, "2024-01-02", "stress")), 0.3, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(point(derived, "2024-01-03", "stress")), 2.7, accuracy: 1e-9)
    }

    func testRestorativeSleepMatchesThePreRefactorMath() throws {
        let derived = ImportEnrichment.derive(from: try whoopRawBatch())
        XCTAssertEqual(try XCTUnwrap(point(derived, "2024-01-02", "restorative_min")), 210, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(point(derived, "2024-01-02", "restorative_pct")), 50, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(point(derived, "2024-01-03", "restorative_min")), 170, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(point(derived, "2024-01-03", "restorative_pct")),
                       170.0 / 390.0 * 100, accuracy: 1e-9)
    }

    func testHrZoneMinutesMatchThePreRefactorMath() throws {
        let derived = ImportEnrichment.derive(from: try whoopRawBatch())
        XCTAssertEqual(try XCTUnwrap(point(derived, "2024-01-02", "hr_zone1_min")), 2.25, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(point(derived, "2024-01-02", "hr_zone2_min")), 9, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(point(derived, "2024-01-02", "hr_zone3_min")), 18, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(point(derived, "2024-01-02", "hr_zone4_min")), 13.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(point(derived, "2024-01-02", "hr_zone5_min")), 2.25, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(point(derived, "2024-01-02", "hr_zones13_min")), 29.25, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(point(derived, "2024-01-02", "hr_zones45_min")), 15.75, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(point(derived, "2024-01-02", "hr_zones_all_min")), 45, accuracy: 1e-9)
    }

    func testEveryEnrichedPointCarriesADerivedKey() throws {
        let derived = ImportEnrichment.derive(from: try whoopRawBatch())
        XCTAssertFalse(derived.isEmpty)
        for p in derived {
            XCTAssertTrue(MetricKey.derivedRawValues.contains(p.key), "\(p.key) is not a derived key")
        }
    }

    // MARK: - Source-agnostic (the deliberate Phase 3 behavior change)

    func testANonWhoopSourceCarryingRawKeysGainsDerivedSeries() throws {
        // An Oura batch carries rhr+hrv and sleep durations but never had derived series before Phase 3.
        let batch = try ImportBatch(
            source: try ImportSource(provenance: .oura, deviceId: "oura-import"),
            metricPoints: [
                MetricPoint(day: "2026-06-01", key: "rhr", value: 49),
                MetricPoint(day: "2026-06-01", key: "hrv", value: 65),
                MetricPoint(day: "2026-06-01", key: "sleep_deep_min", value: 90),
                MetricPoint(day: "2026-06-01", key: "sleep_rem_min", value: 100),
                MetricPoint(day: "2026-06-01", key: "sleep_total_min", value: 420),
            ])
        let derived = ImportEnrichment.derive(from: batch)
        // A single day gives a zero-variance baseline (std floored), so stress lands on the 1.5 midpoint.
        XCTAssertEqual(try XCTUnwrap(point(derived, "2026-06-01", "stress")), 1.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(point(derived, "2026-06-01", "restorative_min")), 190, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(point(derived, "2026-06-01", "restorative_pct")),
                       190.0 / 420.0 * 100, accuracy: 1e-9)
    }

    func testASourceLackingTheRawKeysGainsNothing() throws {
        // rhr but no hrv, no sleep durations, no zoned workout -> nothing to derive.
        let batch = try ImportBatch(
            source: try ImportSource(provenance: .oura, deviceId: "oura-import"),
            metricPoints: [MetricPoint(day: "2026-06-01", key: "rhr", value: 49),
                           MetricPoint(day: "2026-06-01", key: "steps", value: 8421)])
        XCTAssertTrue(ImportEnrichment.derive(from: batch).isEmpty)
    }

    // MARK: - End to end through the committer

    func testCommitPersistsDerivedSeriesAndReportsTheKeys() async throws {
        let store = try await WhoopStore.inMemory()
        let report = try await ImportCommitter().commit(try whoopRawBatch(), to: store)

        // The report names exactly the derived keys the enrichment minted (nothing measured).
        XCTAssertEqual(report.derivedKeys, [
            "stress", "restorative_min", "restorative_pct",
            "hr_zone1_min", "hr_zone2_min", "hr_zone3_min", "hr_zone4_min", "hr_zone5_min",
            "hr_zones13_min", "hr_zones45_min", "hr_zones_all_min",
        ])
        XCTAssertTrue(report.derivedKeys.isSubset(of: MetricKey.derivedRawValues))

        // The derived rows actually landed under the source partition, alongside the raw ones.
        let stress = try await store.metricSeries(deviceId: "my-whoop", key: "stress",
                                                  from: "2024-01-01", to: "2024-01-31")
        XCTAssertEqual(stress.first { $0.day == "2024-01-03" }?.value ?? 0, 2.7, accuracy: 1e-9)
    }

    func testDerivedKeySetIsTheFullDerivedVocabulary() {
        // The committer exposes the full derived-key vocabulary (commit 18 uses it to exclude derived
        // series from cross-source consensus), which is exactly MetricKey's derived namespace.
        XCTAssertEqual(ImportCommitter.derivedKeySet, MetricKey.derivedRawValues)
    }
}
