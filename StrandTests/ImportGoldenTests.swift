import XCTest
import Foundation
import SQLite3
import WhoopStore
@testable import Strand

/// Phase 0 of the import→store refactor (#3): a golden CHARACTERIZATION safety net. Each test runs one
/// of the five current importers over a fixed fixture into a fresh in-memory store, then byte-compares a
/// normalized full-table dump (`WhoopStore.goldenTableDumpForTest`) against a committed snapshot. These
/// pin TODAY's persisted output so the upcoming ImportBatch/ImportCommitter migration can prove "no
/// behaviour change": the goldens must stay byte-identical through Phase 2 and are only updated
/// deliberately (and visibly) in Phase 3 when derived metrics are extended to every source.
///
/// The goldens live beside this file as `Goldens/<name>_golden.txt`, bundled with the test target.
/// REGENERATING: delete the relevant `Goldens/<name>_golden.txt` and run the suite. Any test whose golden
/// is missing prints its actual dump to stdout between `<<<GOLDEN:name>>>` / `<<<END:name>>>` markers and
/// fails; write the text between the markers back to the file, then run again to confirm it is green.
final class ImportGoldenTests: XCTestCase {

    // MARK: - Harness

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("noop-golden-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, to url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// The committed golden for `name`, loaded from the `<name>_golden.txt` resource bundled with the
    /// test target, or nil when it hasn't been pinned yet.
    private func goldenText(_ name: String) -> String? {
        guard let url = Bundle(for: Self.self).url(forResource: "\(name)_golden", withExtension: "txt")
        else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// Compare `actual` against the committed golden resource. When the golden is missing, print the
    /// actual dump to stdout between `<<<GOLDEN:name>>>` markers and fail — nothing is an oracle until
    /// its `<name>_golden.txt` is written. Only trailing newlines are normalized (the dump ends with a
    /// blank line, which a hand-saved file need not preserve exactly); all interior bytes must match.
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
                       "Golden mismatch for \(name). Delete \(name)_golden.txt and re-run to recapture.",
                       file: file, line: line)
    }

    /// Build a minimal Mi Fitness-shaped SQLite DB at `url` using the system SQLite3 (the app test target
    /// links neither GRDB nor a DB writer, so we drive libsqlite3 directly). The SQL is the readable
    /// fixture; the importer opens the file read-only and folds the day rollups + sleep session.
    private func buildXiaomiDB(at url: URL) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let db = handle else {
            if let db = handle { sqlite3_close(db) }
            throw NSError(domain: "ImportGoldenTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "sqlite3_open failed"])
        }
        defer { sqlite3_close(db) }
        var errPtr: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, Self.xiaomiSQL, nil, nil, &errPtr) != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? "unknown sqlite error"
            sqlite3_free(errPtr)
            throw NSError(domain: "ImportGoldenTests", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    // MARK: - 0.1 WHOOP

    func testWhoopImportGolden() async throws {
        let dir = try makeTempDir("whoop")
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(Self.whoopCyclesCSV, to: dir.appendingPathComponent("physiological_cycles.csv"))
        try write(Self.whoopSleepsCSV, to: dir.appendingPathComponent("sleeps.csv"))
        try write(Self.whoopWorkoutsCSV, to: dir.appendingPathComponent("workouts.csv"))
        try write(Self.whoopJournalCSV, to: dir.appendingPathComponent("journal_entries.csv"))

        let store = try await WhoopStore.inMemory()
        _ = try await WhoopImporter.importExport(url: dir, into: store, deviceId: "my-whoop")
        let dump = try await store.goldenTableDumpForTest()
        assertGolden(dump, name: "whoop")
    }

    // MARK: - 0.2 Apple Health

    func testAppleHealthImportGolden() async throws {
        let dir = try makeTempDir("apple")
        defer { try? FileManager.default.removeItem(at: dir) }
        let xml = dir.appendingPathComponent("export.xml")
        try write(Self.appleHealthXML, to: xml)

        let store = try await WhoopStore.inMemory()
        _ = try await AppleHealthImport.importExport(url: xml, into: store, deviceId: "apple-health")
        let dump = try await store.goldenTableDumpForTest()
        assertGolden(dump, name: "apple")
    }

    // MARK: - 0.3 Wearable (Oura-shaped)

    func testWearableImportGolden() async throws {
        let dir = try makeTempDir("wearable")
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(Self.ouraExportJSON, to: dir.appendingPathComponent("oura_export.json"))

        let store = try await WhoopStore.inMemory()
        _ = try await WearableImporter.importExport(url: dir, into: store)
        let dump = try await store.goldenTableDumpForTest()
        assertGolden(dump, name: "wearable")
    }

    // MARK: - 0.4 Xiaomi

    func testXiaomiImportGolden() async throws {
        let dir = try makeTempDir("xiaomi")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("12345678.db")
        try buildXiaomiDB(at: dbURL)

        let store = try await WhoopStore.inMemory()
        _ = try await XiaomiImporter.importExport(url: dbURL, into: store)
        let dump = try await store.goldenTableDumpForTest()
        assertGolden(dump, name: "xiaomi")
    }

    // MARK: - 0.5 Shortcut health payload

    func testShortcutImportGolden() async throws {
        let store = try await WhoopStore.inMemory()
        let b64 = Data(Self.shortcutPayload.utf8).base64EncodedString()
        let encoded = b64.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? b64
        let url = try XCTUnwrap(URL(string: "noop://import-health?v=1&payload=\(encoded)"))

        let outcome = await ShortcutHealthImport.ingest(url: url, into: store)
        guard case .imported = outcome else {
            return XCTFail("Shortcut ingest did not import: \(outcome)")
        }
        let dump = try await store.goldenTableDumpForTest()
        assertGolden(dump, name: "shortcut")
    }

    // MARK: - Fixtures
    //
    // The WHOOP CSVs and the Apple Health XML below are faithful byte-copies of the StrandImport package
    // test resources (`Packages/StrandImport/Tests/StrandImportTests/Resources/`). They are inlined rather
    // than referenced because this app test target cannot read another target's test bundle; keep them in
    // sync with those files. The wearable / Xiaomi / Shortcut fixtures are synthesized minimal inputs.

    // WHOOP CSV export (mirrors the package `physiological_cycles`/`sleeps`/`workouts`/`journal` fixtures, incl. BOM).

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

    // MARK: - Fixtures: Apple Health XML export (mirrors the StrandImport package fixture)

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

    // MARK: - Fixtures: Oura-shaped wearable export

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

    // MARK: - Fixtures: Xiaomi / Mi Fitness SQLite (built at runtime via libsqlite3)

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

    // MARK: - Fixtures: Shortcut health payload (line-oriented, no header)

    static let shortcutPayload = """
    D,2024-01-02,8421,540,58,42.5,72,415,48.2,72.5
    D,2024-01-03,10233,610,56,45.0,70,432,48.5,72.3
    W,1704207600,1704210300,Running,2700,540,8050
    """

}
