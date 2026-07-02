import XCTest
import WhoopStore
@testable import StrandAnalytics

/// Garmin registration in the fusion policy + the Garmin × WHOOP workout reconciliation. Garmin is a
/// dedicated worn sensor surfaced via the Apple Health bridge under its own `garmin` source, so it
/// tiers like the Mi Band for the metrics it measures (tier 0 vitals / steps / sleep) and only loses a
/// same-tier tie to the strap (stable sourcePriority). Mirrors the spec's trust-ordering contract.
final class GarminFusionTests: XCTestCase {

    // MARK: - Policy table

    func testGarminVitalsAreTierZero() {
        for metric in [MetricArbitrationPolicy.MetricKind.restingHR, .heartRate, .hrv, .spo2, .skinTemp] {
            XCTAssertEqual(MetricArbitrationPolicy.tier(metric: metric, source: .garmin), 0,
                           "Garmin should be a direct worn sensor for \(metric)")
        }
    }

    func testGarminStepsAndSleepTierZeroCaloriesEstimate() {
        XCTAssertEqual(MetricArbitrationPolicy.tier(metric: .steps, source: .garmin), 0)   // watch pedometer
        XCTAssertEqual(MetricArbitrationPolicy.tier(metric: .sleep, source: .garmin), 0)   // own staging
        XCTAssertEqual(MetricArbitrationPolicy.tier(metric: .calories, source: .garmin), 3) // estimate
    }

    func testGarminSourcePriorityAheadOfPhone() {
        // A dedicated worn watch tiebreaks ahead of the phone aggregate (but behind the strap), so its
        // direct count wins a SAME-tier tie against the phone — see `testGarminStepsBeatPhoneCount`.
        XCTAssertEqual(MetricArbitrationPolicy.sourcePriority(.garmin), 2)
        XCTAssertLessThan(MetricArbitrationPolicy.sourcePriority(.garmin),
                          MetricArbitrationPolicy.sourcePriority(.appleHealth))
        XCTAssertLessThan(MetricArbitrationPolicy.sourcePriority(.whoopImport),
                          MetricArbitrationPolicy.sourcePriority(.garmin))
    }

    func testGarminReasons() {
        XCTAssertEqual(MetricArbitrationPolicy.reason(metric: .steps, source: .garmin), "counts directly")
        XCTAssertEqual(MetricArbitrationPolicy.reason(metric: .sleep, source: .garmin), "own sleep staging")
    }

    func testGarminDisplayName() {
        XCTAssertEqual(FusionSource.garmin.displayName, "Garmin")
        XCTAssertEqual(FusionSource(rawValue: "garmin"), .garmin)
    }

    // MARK: - Fusion ordering

    func testWhoopBeatsGarminOnSameTierVital() {
        // RHR: both strap-grade tier 0; the stable tiebreak (sourcePriority whoop 0 < garmin 2) keeps
        // the strap as the winner even though Garmin is listed first.
        let point = FusionResolver.resolve(metricKey: "rhr", inputs: [
            FusionInput(source: .garmin, value: 50),
            FusionInput(source: .whoopImport, value: 52),
        ])
        XCTAssertEqual(point?.winningSource, .whoopImport)
        XCTAssertEqual(point?.value, 52)
    }

    func testGarminBeatsPhoneAggregate() {
        // Garmin measures HRV directly (tier 0); Apple Health aggregates it (tier 2) → Garmin wins.
        let point = FusionResolver.resolve(metricKey: "hrv", inputs: [
            FusionInput(source: .appleHealth, value: 61),
            FusionInput(source: .garmin, value: 65),
        ])
        XCTAssertEqual(point?.winningSource, .garmin)
        XCTAssertEqual(point?.value, 65)
    }

    func testGarminBeatsNoopComputedForSleep() {
        // Garmin's own staging (tier 0) outranks NOOP-computed stages (tier 1).
        let point = FusionResolver.resolve(metricKey: "sleep_total_min", inputs: [
            FusionInput(source: .noopComputed, value: 400),
            FusionInput(source: .garmin, value: 430),
        ])
        XCTAssertEqual(point?.winningSource, .garmin)
    }

    func testGarminStepsBeatPhoneCount() {
        // Steps: the Garmin watch pedometer and the phone pedometer are BOTH tier 0 (both count
        // directly), so this is a same-tier tie. The stable tiebreak (sourcePriority garmin 2 <
        // appleHealth 3) keeps the worn watch's direct count as the winner over the phone-in-pocket.
        let point = FusionResolver.resolve(metricKey: "steps", inputs: [
            FusionInput(source: .appleHealth, value: 6000),
            FusionInput(source: .garmin, value: 9000),
        ])
        XCTAssertEqual(point?.winningSource, .garmin)
        XCTAssertEqual(point?.value, 9000)
    }

    // MARK: - Workout reconciliation

    private func row(source: String, strain: Double?, avg: Int?, max: Int?,
                     kcal: Double?, dist: Double?) -> WorkoutRow {
        WorkoutRow(startTs: 1_700_000_000, endTs: 1_700_003_600, sport: "Running", source: source,
                   durationS: 3600, energyKcal: kcal, avgHr: avg, maxHr: max, strain: strain,
                   distanceM: dist, zonesJSON: nil, notes: nil)
    }

    func testReconcileAgreeOnAvgHrAndCarriesBothViews() {
        let whoop = row(source: "my-whoop", strain: 14.2, avg: 150, max: 170, kcal: nil, dist: nil)
        let garmin = row(source: "garmin", strain: nil, avg: 148, max: 168, kcal: 320, dist: 5200)
        let c = WorkoutReconciliation.compare(whoop: whoop, garmin: garmin)

        XCTAssertEqual(c.whoopStrain, 14.2)
        XCTAssertEqual(c.whoopAvgHr, 150)
        XCTAssertEqual(c.garminAvgHr, 148)
        XCTAssertEqual(c.garminEnergyKcal, 320)
        XCTAssertEqual(c.garminDistanceM, 5200)
        XCTAssertEqual(c.avgHrDelta, 2)                 // |150 - 148|
        XCTAssertEqual(c.agreement, .agree)             // delta 2 <= heartRate agree edge 5
    }

    func testReconcileConflictOnLargeAvgHrGap() {
        let whoop = row(source: "my-whoop", strain: 10, avg: 150, max: 165, kcal: nil, dist: nil)
        let garmin = row(source: "garmin", strain: nil, avg: 175, max: 190, kcal: nil, dist: nil)
        let c = WorkoutReconciliation.compare(whoop: whoop, garmin: garmin)
        XCTAssertEqual(c.avgHrDelta, 25)
        XCTAssertEqual(c.agreement, .conflict)          // 25 > heartRate minor edge 12
    }

    func testReconcileSingleWhenGarminHasNoAvgHr() {
        let whoop = row(source: "my-whoop", strain: 12, avg: 150, max: 165, kcal: nil, dist: nil)
        let garmin = row(source: "garmin", strain: nil, avg: nil, max: nil, kcal: 280, dist: nil)
        let c = WorkoutReconciliation.compare(whoop: whoop, garmin: garmin)
        XCTAssertNil(c.avgHrDelta)
        XCTAssertEqual(c.agreement, .single)
    }
}
