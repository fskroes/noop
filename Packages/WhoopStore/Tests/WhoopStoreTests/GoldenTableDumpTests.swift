import XCTest
@testable import WhoopStore

/// The golden-snapshot dump used by the import→store characterization tests (#3) must be a pure
/// function of the persisted DATA: stable across repeated runs, independent of insertion order, and
/// immune to `JSONSerialization`'s unspecified key order. These pin exactly those guarantees so the
/// Phase-0 goldens can be trusted as the "no behaviour change" oracle through the refactor.
final class GoldenTableDumpTests: XCTestCase {

    func testDumpIsDeterministicAndOrderIndependent() async throws {
        // Two stores fed the SAME rows in DIFFERENT order must dump byte-identically.
        let a = try await WhoopStore.inMemory()
        let b = try await WhoopStore.inMemory()

        let m1 = DailyMetric(day: "2024-01-03", totalSleepMin: 400, efficiency: 90, deepMin: 70,
                             remMin: 100, lightMin: 220, disturbances: nil, restingHr: 58, avgHrv: 41,
                             recovery: 55, strain: nil, exerciseCount: nil, spo2Pct: 95,
                             skinTempDevC: 33.4, respRateBpm: 15)
        let m2 = DailyMetric(day: "2024-01-02", totalSleepMin: 420, efficiency: 92, deepMin: 95,
                             remMin: 115, lightMin: 210, disturbances: nil, restingHr: 52, avgHrv: 68,
                             recovery: 72, strain: nil, exerciseCount: nil, spo2Pct: 96,
                             skinTempDevC: 33.1, respRateBpm: 14)

        _ = try await a.upsertDailyMetrics([m1, m2], deviceId: "s")
        _ = try await b.upsertDailyMetrics([m2, m1], deviceId: "s")

        let dumpA = try await a.goldenTableDumpForTest()
        let dumpB = try await b.goldenTableDumpForTest()
        XCTAssertEqual(dumpA, dumpB, "dump must not depend on insertion order")

        // Re-dumping the same store is byte-identical too.
        let dumpAgain = try await a.goldenTableDumpForTest()
        XCTAssertEqual(dumpA, dumpAgain)

        // Empty tables are skipped; a table that got rows shows up with a header + count.
        XCTAssertTrue(dumpA.contains("## dailyMetric (2)"), "populated table appears with row count")
        // Every data table is dumped, including the seeded registry row — but its wall-clock columns
        // are redacted so the snapshot stays byte-stable across runs.
        XCTAssertTrue(dumpA.contains("## pairedDevice (1)"), "the seeded registry row is not dropped\n\(dumpA)")
        XCTAssertTrue(dumpA.contains("<redacted>"), "wall-clock columns are redacted, not raw\n\(dumpA)")
    }

    func testWallClockColumnsAreRedactedNotRaw() async throws {
        // The seed row's addedAt/lastSeenAt are the store-creation instant; a raw dump would differ
        // between two stores created moments apart. Redaction makes two fresh stores dump identically.
        let a = try await WhoopStore.inMemory()
        let b = try await WhoopStore.inMemory()
        let dumpA = try await a.goldenTableDumpForTest()
        let dumpB = try await b.goldenTableDumpForTest()
        XCTAssertEqual(dumpA, dumpB, "redacted wall-clock columns must make fresh stores dump identically")
    }

    func testJsonStringValuesAreKeySorted() async throws {
        let store = try await WhoopStore.inMemory()
        // A sleep session whose stages JSON has keys in a deliberately NON-sorted order.
        let session = CachedSleepSession(startTs: 1_704_150_900, endTs: 1_704_177_000,
                                         efficiency: 92, restingHr: nil, avgHrv: nil,
                                         stagesJSON: "{\"light\":210,\"deep\":95,\"rem\":115,\"awake\":35}")
        _ = try await store.upsertSleepSessions([session], deviceId: "s")

        let dump = try await store.goldenTableDumpForTest()
        // The dump re-serializes the JSON with sorted keys, so the raw (unsorted) form must be gone.
        XCTAssertTrue(dump.contains("{\"awake\":35,\"deep\":95,\"light\":210,\"rem\":115}"),
                      "JSON string values must be key-sorted for a stable golden\n\(dump)")
        XCTAssertFalse(dump.contains("{\"light\":210"), "the unsorted JSON form must not survive")
    }
}
