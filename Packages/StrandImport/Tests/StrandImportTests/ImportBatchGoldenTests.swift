import XCTest
import Foundation
import SQLite3
import WhoopStore
@testable import StrandImport

/// The package-side MIRROR of the app golden characterization net (#3, Phase 2 commit 16). Each test runs
/// one Import Source's PACKAGE path - parse (`ImportCoordinator` / `ShortcutHealthPayload.parse`), map
/// (`*BatchProducer.makeBatch`), commit (`ImportCommitter`) - over the SAME fixtures the app
/// `ImportGoldenTests` uses, into a fresh in-memory store, then byte-compares a normalized full-table dump
/// against the SAME committed goldens (copied verbatim into this target's `Resources/Goldens`).
///
/// Now that the batch producers live in this package, the whole import->store path is package-testable and
/// these goldens are the cross-platform contract (the Android mirror, #3 Phase 4, ports against them). The
/// goldens must stay byte-identical through Phase 2 and are only updated deliberately in Phase 3. No em-dashes.
///
/// REGENERATING: delete the relevant `Resources/Goldens/<name>_golden.txt` and run the suite; a missing
/// golden prints its dump to stdout between `<<<GOLDEN:name>>>` / `<<<END:name>>>` markers and fails.
final class ImportBatchGoldenTests: XCTestCase {

    // MARK: - Harness

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("noop-pkg-golden-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, to url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func goldenText(_ name: String) -> String? {
        let bundle = Bundle.module
        let url = bundle.url(forResource: "\(name)_golden", withExtension: "txt", subdirectory: "Resources/Goldens")
            ?? bundle.url(forResource: "\(name)_golden", withExtension: "txt")
        guard let url else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private func assertGolden(_ actual: String, name: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        guard let expected = goldenText(name), !expected.isEmpty else {
            print("<<<GOLDEN:\(name)>>>\n\(actual)\n<<<END:\(name)>>>")
            XCTFail("No committed golden \(name)_golden.txt; captured its dump to stdout.",
                    file: file, line: line)
            return
        }
        func trimTrailingNewlines(_ s: String) -> String {
            var s = s
            while s.hasSuffix("\n") { s.removeLast() }
            return s
        }
        XCTAssertEqual(trimTrailingNewlines(actual), trimTrailingNewlines(expected),
                       "Golden mismatch for \(name). Delete Resources/Goldens/\(name)_golden.txt and re-run to recapture.",
                       file: file, line: line)
    }

    /// Build a minimal Mi Fitness-shaped SQLite DB at `url` using the system SQLite3 (the readable fixture).
    private func buildXiaomiDB(at url: URL) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let db = handle else {
            if let db = handle { sqlite3_close(db) }
            throw NSError(domain: "ImportBatchGoldenTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "sqlite3_open failed"])
        }
        defer { sqlite3_close(db) }
        var errPtr: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, Self.xiaomiSQL, nil, nil, &errPtr) != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? "unknown sqlite error"
            sqlite3_free(errPtr)
            throw NSError(domain: "ImportBatchGoldenTests", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    // MARK: - 16.1 WHOOP

    func testWhoopBatchGolden() async throws {
        let dir = try makeTempDir("whoop")
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(Self.whoopCyclesCSV, to: dir.appendingPathComponent("physiological_cycles.csv"))
        try write(Self.whoopSleepsCSV, to: dir.appendingPathComponent("sleeps.csv"))
        try write(Self.whoopWorkoutsCSV, to: dir.appendingPathComponent("workouts.csv"))
        try write(Self.whoopJournalCSV, to: dir.appendingPathComponent("journal_entries.csv"))

        let result = try ImportCoordinator().importWhoopExport(from: dir)
        let batch = try WhoopBatchProducer.makeBatch(from: result, deviceId: "my-whoop")
        let store = try await WhoopStore.inMemory()
        _ = try await ImportCommitter().commit(batch, to: store)
        let dump = try await store.goldenTableDumpForTest()
        assertGolden(dump, name: "whoop")
    }

    // MARK: - 16.2 Apple Health

    func testAppleHealthBatchGolden() async throws {
        let dir = try makeTempDir("apple")
        defer { try? FileManager.default.removeItem(at: dir) }
        let xml = dir.appendingPathComponent("export.xml")
        try write(Self.appleHealthXML, to: xml)

        let result = try ImportCoordinator().importAppleHealth(from: xml, retainRawSamples: false)
        let batch = try AppleHealthBatchProducer.makeBatch(from: result, deviceId: "apple-health",
                                                           workoutSource: "apple-health")
        let store = try await WhoopStore.inMemory()
        _ = try await ImportCommitter().commit(batch, to: store)
        let dump = try await store.goldenTableDumpForTest()
        assertGolden(dump, name: "apple")
    }

    // MARK: - 16.3 Wearable (Oura-shaped)

    func testWearableBatchGolden() async throws {
        let dir = try makeTempDir("wearable")
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(Self.ouraExportJSON, to: dir.appendingPathComponent("oura_export.json"))

        let result = try ImportCoordinator().importWearableExport(from: dir)
        let batch = try WearableBatchProducer.makeBatch(from: result)
        let store = try await WhoopStore.inMemory()
        _ = try await ImportCommitter().commit(batch, to: store)
        let dump = try await store.goldenTableDumpForTest()
        assertGolden(dump, name: "wearable")
    }

    // MARK: - 16.4 Xiaomi

    func testXiaomiBatchGolden() async throws {
        let dir = try makeTempDir("xiaomi")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("12345678.db")
        try buildXiaomiDB(at: dbURL)

        let result = try ImportCoordinator().importXiaomiBand(from: dbURL)
        let batch = try XiaomiBatchProducer.makeBatch(from: result)
        let store = try await WhoopStore.inMemory()
        _ = try await ImportCommitter().commit(batch, to: store)
        let dump = try await store.goldenTableDumpForTest()
        assertGolden(dump, name: "xiaomi")
    }

    // MARK: - 16.5 Shortcut health payload

    func testShortcutBatchGolden() async throws {
        let parsed = ShortcutHealthPayload.parse(Self.shortcutPayload)
        let batch = try ShortcutHealthPayload.makeBatch(from: parsed, source: "apple-health",
                                                        workoutSource: "apple-health")
        let store = try await WhoopStore.inMemory()
        _ = try await ImportCommitter().commit(batch, to: store)
        let dump = try await store.goldenTableDumpForTest()
        assertGolden(dump, name: "shortcut")
    }

    // MARK: - Fixtures
    //
    // Byte-copies of the app `ImportGoldenTests` fixtures (WHOOP CSVs + Apple XML mirror the package
    // Resources; wearable / Xiaomi / Shortcut are the same synthesized inputs). Kept inline so this mirror
    // is self-contained and provably drives the identical inputs the app goldens were captured from.

    static let whoopCyclesCSV = "\u{FEFF}Cycle start time,Cycle end time,Cycle timezone,Recovery score %,Resting heart rate (bpm),Heart rate variability (ms),Skin temp (celsius),Blood oxygen %,Day Strain,Energy burned (cal),Max HR (bpm),Average HR (bpm),Sleep onset,Wake onset,Sleep performance %,Respiratory rate (rpm),Asleep duration (min),In bed duration (min),Light sleep duration (min),Deep (SWS) duration (min),REM duration (min),Awake duration (min),Sleep efficiency %,Sleep consistency %,Sleep need (min),Sleep debt (min)\n"
        + "2024-01-02 06:30:00,2024-01-03 06:29:00,UTC+01:00,72,52,68.4,33.1,96.0,12.5,2450,165,68,2024-01-01 23:15:00,2024-01-02 06:30:00,85,14.2,420,455,210,95,115,35,92.3,88.0,480,60\n"
        + "2024-01-03 06:29:00,2024-01-04 06:31:00,UTC-05:00,55,58,41.2,33.4,95.0,16.1,2980,178,74,2024-01-03 00:05:00,2024-01-03 07:10:00,70,15.0,390,430,220,70,100,40,90.0,80.0,500,110\n"

    static let whoopSleepsCSV = "Cycle start time,Sleep onset,Wake onset,Cycle timezone,Nap,Sleep performance %,Respiratory rate (rpm),Asleep duration (min),In bed duration (min),Light sleep duration (min),Deep (SWS) duration (min),REM duration (min),Awake duration (min),Sleep efficiency %,Sleep consistency %,Sleep need (min),Sleep debt (min)\n"
        + "2024-01-02 06:30:00,2024-01-01 23:15:00,2024-01-02 06:30:00,UTC+01:00,false,85,14.2,420,455,210,95,115,35,92.3,88.0,480,60\n"
        + "2024-01-02 06:30:00,2024-01-02 14:00:00,2024-01-02 14:25:00,UTC+01:00,true,,,25,25,20,5,0,0,,,,\n"

    static let whoopWorkoutsCSV = "Cycle start time,Workout start time,Workout end time,Cycle timezone,Activity name,Activity Strain,Energy burned (cal),Max HR (bpm),Average HR (bpm),HR Zone 1 %,HR Zone 2 %,HR Zone 3 %,HR Zone 4 %,HR Zone 5 %\n"
        + "2024-01-02 06:30:00,2024-01-02 17:00:00,2024-01-02 17:45:00,UTC+00:00,Running,11.2,540,182,158,5.0,20.0,40.0,30.0,5.0\n"
        + "2024-01-03 06:29:00,2024-01-03 18:30:00,2024-01-03 19:15:00,UTC+00:00,Weightlifting,8.4,310,150,120,30.0,40.0,20.0,8.0,2.0\n"

    static let whoopJournalCSV = "Cycle start time,Cycle timezone,Question text,Answered yes/no,Notes\n"
        + "2024-01-02 06:30:00,UTC+01:00,Did you drink any alcohol?,false,\n"
        + "2024-01-02 06:30:00,UTC+01:00,Did you have any caffeine?,true,One coffee in the morning\n"

    static let appleHealthXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <HealthData locale="en_US">
      <Record type="HKQuantityTypeIdentifierBodyMass" sourceName="Apple Watch" unit="kg" startDate="2024-01-02 06:30:00 +0100" endDate="2024-01-02 06:30:00 +0100" value="72.5"/>
      <Record type="HKQuantityTypeIdentifierHeartRate" sourceName="Apple Watch" unit="count/min" startDate="2024-01-02 08:00:00 +0100" endDate="2024-01-02 08:00:00 +0100" value="61"/>
      <Record type="HKQuantityTypeIdentifierRestingHeartRate" sourceName="Apple Watch" unit="count/min" startDate="2024-01-02 06:00:00 +0100" endDate="2024-01-02 06:00:00 +0100" value="58"/>
      <Record type="HKQuantityTypeIdentifierOxygenSaturation" sourceName="Apple Watch" unit="%" startDate="2024-01-02 06:05:00 +0100" endDate="2024-01-02 06:05:00 +0100" value="0.97"/>
      <Record type="HKQuantityTypeIdentifierRespiratoryRate" sourceName="Apple Watch" unit="count/min" startDate="2024-01-02 06:10:00 +0100" endDate="2024-01-02 06:10:00 +0100" value="15.8"/>
      <Record type="HKQuantityTypeIdentifierStepCount" sourceName="iPhone" unit="count" startDate="2024-01-02 09:00:00 +0100" endDate="2024-01-02 10:00:00 +0100" value="1200"/>
      <Record type="HKQuantityTypeIdentifierDietaryWater" sourceName="iPhone" unit="mL" startDate="2024-01-02 09:00:00 +0100" endDate="2024-01-02 09:00:00 +0100" value="250"/>
      <Record type="HKCategoryTypeIdentifierSleepAnalysis" sourceName="Apple Watch" startDate="2024-01-01 23:15:00 +0100" endDate="2024-01-02 00:15:00 +0100" value="HKCategoryValueSleepAnalysisAsleepCore"/>
      <Record type="HKCategoryTypeIdentifierSleepAnalysis" sourceName="Apple Watch" startDate="2024-01-02 00:15:00 +0100" endDate="2024-01-02 01:15:00 +0100" value="HKCategoryValueSleepAnalysisAsleepDeep"/>
      <Record type="HKCategoryTypeIdentifierSleepAnalysis" sourceName="Apple Watch" startDate="2024-01-02 01:15:00 +0100" endDate="2024-01-02 01:30:00 +0100" value="HKCategoryValueSleepAnalysisAwake"/>
      <Correlation type="HKCorrelationTypeIdentifierBloodPressure" sourceName="Apple Watch" startDate="2024-01-02 08:00:00 +0100" endDate="2024-01-02 08:00:00 +0100">
        <Record type="HKQuantityTypeIdentifierHeartRate" sourceName="Apple Watch" unit="count/min" startDate="2024-01-02 08:00:00 +0100" endDate="2024-01-02 08:00:00 +0100" value="61"/>
      </Correlation>
      <Workout workoutActivityType="HKWorkoutActivityTypeRunning" sourceName="Apple Watch" duration="45" durationUnit="min" totalDistance="8.05" totalDistanceUnit="km" totalEnergyBurned="540" totalEnergyBurnedUnit="kcal" startDate="2024-01-02 17:00:00 +0100" endDate="2024-01-02 17:45:00 +0100"/>
    </HealthData>
    """

    static let ouraExportJSON = """
    {
      "sleep": [
        {
          "day": "2026-06-01",
          "bedtime_start": "2026-05-31T23:15:00+00:00",
          "bedtime_end": "2026-06-01T06:30:00+00:00",
          "total_sleep_duration": 25200,
          "deep_sleep_duration": 5400,
          "light_sleep_duration": 13800,
          "rem_sleep_duration": 6000,
          "awake_time": 900,
          "efficiency": 92,
          "average_heart_rate": 54,
          "lowest_heart_rate": 48,
          "average_hrv": 65,
          "average_breath": 14.2
        }
      ],
      "daily_readiness": [
        { "day": "2026-06-01", "score": 81, "temperature_deviation": -0.2,
          "contributors": { "resting_heart_rate": 49 } }
      ],
      "daily_activity": [
        { "day": "2026-06-01", "steps": 8421, "active_calories": 520, "total_calories": 2450 }
      ]
    }
    """

    static let xiaomiSQL = """
    CREATE TABLE "steps_day"       (sid TEXT, key TEXT, time INTEGER, value TEXT, zone_offset INTEGER, time_zero INTEGER, deleted INTEGER DEFAULT 0);
    CREATE TABLE "calories_day"    (sid TEXT, key TEXT, time INTEGER, value TEXT, zone_offset INTEGER, time_zero INTEGER, deleted INTEGER DEFAULT 0);
    CREATE TABLE "heart_rate_day"  (sid TEXT, key TEXT, time INTEGER, value TEXT, zone_offset INTEGER, time_zero INTEGER, deleted INTEGER DEFAULT 0);
    CREATE TABLE "stress_day"      (sid TEXT, key TEXT, time INTEGER, value TEXT, zone_offset INTEGER, time_zero INTEGER, deleted INTEGER DEFAULT 0);
    CREATE TABLE "spo2_day"        (sid TEXT, key TEXT, time INTEGER, value TEXT, zone_offset INTEGER, time_zero INTEGER, deleted INTEGER DEFAULT 0);
    CREATE TABLE "valid_stand_day" (sid TEXT, key TEXT, time INTEGER, value TEXT, zone_offset INTEGER, time_zero INTEGER, deleted INTEGER DEFAULT 0);
    CREATE TABLE "sleep"           (sid TEXT, key TEXT, time INTEGER, value TEXT, zone_offset INTEGER, time_zero INTEGER, deleted INTEGER DEFAULT 0);
    INSERT INTO "steps_day"       VALUES ('default','steps_day',1742601600,'{"steps":8421,"distance":6123,"goal":6000}',0,1742601600,0);
    INSERT INTO "calories_day"    VALUES ('default','calories_day',1742601600,'{"calories":312,"goal":500}',0,1742601600,0);
    INSERT INTO "heart_rate_day"  VALUES ('default','heart_rate_day',1742601600,'{"avg_hr":71,"min_hr":55,"max_hr":142,"avg_rhr":58}',0,1742601600,0);
    INSERT INTO "stress_day"      VALUES ('default','stress_day',1742601600,'{"avg_stress":34}',0,1742601600,0);
    INSERT INTO "spo2_day"        VALUES ('default','spo2_day',1742601600,'{"avg_spo2":97}',0,1742601600,0);
    INSERT INTO "valid_stand_day" VALUES ('default','valid_stand_day',1742601600,'{"count":9}',0,1742601600,0);
    INSERT INTO "steps_day"       VALUES ('default','steps_day',1742688000,'{"steps":99999}',0,1742688000,1);
    INSERT INTO "sleep" VALUES ('default','sleep',1752740880,'{"bedtime":1752718320,"out_bed_timestamp":1752740880,"avg_hr":60,"min_hr":53,"max_hr":82,"sleep_deep_duration":123,"sleep_light_duration":159,"sleep_rem_duration":85,"sleep_awake_duration":9,"awake_count":3,"items":[{"start_time":1752718320,"end_time":1752720180,"state":3},{"start_time":1752720180,"end_time":1752720600,"state":2},{"start_time":1752720600,"end_time":1752720840,"state":4},{"start_time":1752720840,"end_time":1752720960,"state":1}]}',3600,1752740880,0);
    """

    static let shortcutPayload = """
    D,2024-01-02,8421,540,58,42.5,72,415,48.2,72.5
    D,2024-01-03,10233,610,56,45.0,70,432,48.5,72.3
    W,1704207600,1704210300,Running,2700,540,8050
    """
}
