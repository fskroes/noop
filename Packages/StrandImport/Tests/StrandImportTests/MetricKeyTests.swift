import XCTest
@testable import StrandImport

/// Pins `MetricKey` (#3, ADR-0001): the three provably-distinct key spaces (measured / reference /
/// derived), the byte-identical rawValues that keep the Phase 0 golden snapshots frozen, and the type
/// fence that keeps a Reference score from ever masquerading as a measured input. Pure value tests, no
/// store, no I/O, no em-dashes.
final class MetricKeyTests: XCTestCase {

    // MARK: - Measured vocabulary

    func testMeasuredRawValuesAreTheExactImporterStrings() {
        // A spot-check that the enum's rawValues match today's persisted keys byte-for-byte, so keying a
        // point through MetricKey does not perturb a golden snapshot.
        XCTAssertEqual(MetricKey(.recovery).rawValue, "recovery")
        XCTAssertEqual(MetricKey(.rhr).rawValue, "rhr")
        XCTAssertEqual(MetricKey(.skinTemp).rawValue, "skin_temp")
        XCTAssertEqual(MetricKey(.skinTempDevC).rawValue, "skin_temp_dev_c")
        XCTAssertEqual(MetricKey(.sleepTotalMin).rawValue, "sleep_total_min")
        XCTAssertEqual(MetricKey(.hoursVsNeededPct).rawValue, "hours_vs_needed_pct")
        XCTAssertEqual(MetricKey(.distanceM).rawValue, "distance_m")
        XCTAssertEqual(MetricKey(.sleepScore).rawValue, "sleep_score")
    }

    func testMeasuredVocabularyIsClosedAndUnique() {
        let raws = MetricKey.Measured.allCases.map { MetricKey($0).rawValue }
        XCTAssertEqual(Set(raws).count, raws.count, "measured rawValues must be unique")
        // The vocabulary is the union of what the five importers write today; assert a stable size so a
        // future case addition (or accidental deletion) is a deliberate, visible change.
        XCTAssertEqual(MetricKey.Measured.allCases.count, 33)
    }

    func testAMeasuredKeyIsNeitherReferenceNorDerived() {
        let k = MetricKey(.strain)
        XCTAssertFalse(k.isReference)
        XCTAssertFalse(k.isDerived)
    }

    // MARK: - Reference space

    func testReferenceKeyAlwaysCarriesThePrefix() {
        XCTAssertEqual(MetricKey(reference: "readiness_score").rawValue, "ref_readiness_score")
        XCTAssertEqual(MetricKey(reference: "sleep_score").rawValue, "ref_sleep_score")
    }

    func testReferencePrefixIsNotDoubled() {
        // Idempotent: an already-prefixed name is not re-prefixed, so both call styles agree.
        XCTAssertEqual(MetricKey(reference: "ref_readiness_score").rawValue, "ref_readiness_score")
        XCTAssertEqual(MetricKey(reference: "ref_sleep_score"),
                       MetricKey(reference: "sleep_score"))
    }

    func testReferenceKeyIsFlaggedReference() {
        XCTAssertTrue(MetricKey(reference: "readiness_score").isReference)
        XCTAssertFalse(MetricKey(reference: "readiness_score").isDerived)
    }

    func testReferenceAndMeasuredSleepScoreAreDistinctKeys() {
        // A band's plain "sleep_score" (measured) and a brand's "ref_sleep_score" (reference) never collide.
        XCTAssertNotEqual(MetricKey(.sleepScore).rawValue, MetricKey(reference: "sleep_score").rawValue)
    }

    // MARK: - Derived space

    func testDerivedRawValuesMatchTheImporterStrings() {
        XCTAssertEqual(MetricKey(derived: .stressProxy).rawValue, "stress")
        XCTAssertEqual(MetricKey(derived: .hrZone1Min).rawValue, "hr_zone1_min")
        XCTAssertEqual(MetricKey(derived: .hrZonesAllMin).rawValue, "hr_zones_all_min")
        XCTAssertEqual(MetricKey(derived: .restorativeMin).rawValue, "restorative_min")
        XCTAssertEqual(MetricKey(derived: .restorativePct).rawValue, "restorative_pct")
    }

    func testDerivedKeyIsFlaggedDerived() {
        let k = MetricKey(derived: .stressProxy)
        XCTAssertTrue(k.isDerived)
        XCTAssertFalse(k.isReference)
    }

    func testDerivedRawValueSetCoversEveryCase() {
        XCTAssertEqual(MetricKey.derivedRawValues, Set(MetricKey.Derived.allCases.map { MetricKey(derived: $0).rawValue }))
        XCTAssertEqual(MetricKey.derivedRawValues.count, MetricKey.Derived.allCases.count)
    }

    // MARK: - Spaces are disjoint

    func testMeasuredAndDerivedKeysNeverOverlap() {
        let measured = Set(MetricKey.Measured.allCases.map { MetricKey($0).rawValue })
        XCTAssertTrue(measured.isDisjoint(with: MetricKey.derivedRawValues),
                      "a key is either measured or derived, never both")
    }
}
