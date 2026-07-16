import XCTest
@testable import StrandImport

/// Pins `ImportSource` (#3, ADR-0001): the strap loop-guard as a construction-time invariant, the WHOOP
/// carve-out (the strap partition's legitimate owner), and the provenance -> sourceKind mapping the trace
/// uses. Pure value tests, no store, no I/O, no em-dashes.
final class ImportSourceTests: XCTestCase {

    // MARK: - Loop-guard

    func testNonWhoopProvenanceCannotTargetTheStrapPartition() {
        for id in ImportSource.strapDeviceIds {
            for prov in ImportSource.Provenance.allCases where !prov.ownsStrapPartition {
                XCTAssertThrowsError(try ImportSource(provenance: prov, deviceId: id)) { err in
                    XCTAssertEqual(err as? ImportSource.InitError,
                                   .strapLoopRejected(deviceId: id, provenance: prov))
                }
            }
        }
    }

    func testWhoopOwnsTheStrapPartition() throws {
        // WHOOP CSV import IS where the strap's own rows belong, so it alone may name a strap id.
        let src = try ImportSource(provenance: .whoop, deviceId: "my-whoop")
        XCTAssertEqual(src.deviceId, "my-whoop")
        XCTAssertEqual(src.provenance, .whoop)
        XCTAssertNoThrow(try ImportSource(provenance: .whoop, deviceId: "my-whoop-noop"))
    }

    func testNonStrapPartitionsAreAlwaysAllowed() throws {
        // The real per-source partitions the importers use today all construct cleanly.
        let cases: [(ImportSource.Provenance, String)] = [
            (.appleHealth, "apple-health"),
            (.shortcut, "apple-health"),
            (.oura, "oura-import"),
            (.fitbit, "fitbit-import"),
            (.garmin, "garmin-import"),
            (.xiaomiBand, "xiaomi-band"),
        ]
        for (prov, id) in cases {
            let src = try ImportSource(provenance: prov, deviceId: id)
            XCTAssertEqual(src.deviceId, id)
        }
    }

    func testEmptyDeviceIdIsRejected() {
        XCTAssertThrowsError(try ImportSource(provenance: .appleHealth, deviceId: "")) { err in
            XCTAssertEqual(err as? ImportSource.InitError, .emptyDeviceId)
        }
    }

    // MARK: - Provenance mapping

    func testProvenanceMapsToTheTraceSourceKind() throws {
        XCTAssertEqual(ImportSource.Provenance.whoop.sourceKind, .whoopExport)
        XCTAssertEqual(ImportSource.Provenance.appleHealth.sourceKind, .appleHealth)
        // Both Apple paths report the same kind so a shared trace reads identically.
        XCTAssertEqual(ImportSource.Provenance.shortcut.sourceKind, .appleHealth)
        XCTAssertEqual(ImportSource.Provenance.oura.sourceKind, .ouraImport)
        XCTAssertEqual(ImportSource.Provenance.fitbit.sourceKind, .fitbitImport)
        XCTAssertEqual(ImportSource.Provenance.garmin.sourceKind, .garminImport)
        XCTAssertEqual(ImportSource.Provenance.xiaomiBand.sourceKind, .xiaomiBand)

        let src = try ImportSource(provenance: .oura, deviceId: "oura-import")
        XCTAssertEqual(src.sourceKind, .ouraImport)
    }

    func testOnlyWhoopOwnsTheStrapPartition() {
        let owners = ImportSource.Provenance.allCases.filter { $0.ownsStrapPartition }
        XCTAssertEqual(owners, [.whoop])
    }

    func testOnlyWhoopMayCarryNoopScores() {
        // The Honest-Data invariant is a SEPARATE predicate from strap-ownership (though both are .whoop
        // today), so the two rules can never be silently fused.
        let scored = ImportSource.Provenance.allCases.filter { $0.mayCarryNoopScores }
        XCTAssertEqual(scored, [.whoop])
    }
}
