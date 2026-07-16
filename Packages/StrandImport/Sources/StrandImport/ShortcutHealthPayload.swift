import Foundation
import WhoopStore

// ShortcutHealthPayload.swift - the pure parse + map half of the HealthKit-free Shortcuts import
// (`noop://import-health`), moved out of the app target (#3, Phase 2) so the whole payload->store path is
// package-testable alongside the other Import Sources.
//
// The app's `ShortcutHealthImport` remains the URL/Outcome facade (scheme/host/version guard, the strap
// loop-guard on the target source, dashboard refresh); it decodes the URL, then delegates the line parse
// and the batch mapping here and commits through the single `ImportCommitter`. The payload carries no NOOP
// scores (recovery/strain are nil), so the `.shortcut` provenance clears the Honest-Data gate. No em-dashes.
public enum ShortcutHealthPayload {

    /// A parsed daily-totals line. All metrics optional; a day with no metric is dropped.
    public struct Day: Equatable {
        public let day: String                 // yyyy-MM-dd
        public var steps: Int? = nil
        public var activeKcal: Double? = nil
        public var restingHr: Int? = nil
        public var hrvMs: Double? = nil
        public var avgHr: Int? = nil
        public var asleepMin: Double? = nil
        public var vo2max: Double? = nil
        public var weightKg: Double? = nil

        public init(day: String) { self.day = day }

        public var hasAnyMetric: Bool {
            steps != nil || activeKcal != nil || restingHr != nil || hrvMs != nil
                || avgHr != nil || asleepMin != nil || vo2max != nil || weightKg != nil
        }
    }

    /// A parsed workout line.
    public struct Workout: Equatable {
        public let startTs: Int
        public let endTs: Int
        public let sport: String
        public var durationS: Double? = nil
        public var energyKcal: Double? = nil
        public var distanceM: Double? = nil

        public init(startTs: Int, endTs: Int, sport: String) {
            self.startTs = startTs
            self.endTs = endTs
            self.sport = sport
        }
    }

    public struct Parsed: Equatable {
        public var days: [Day] = []
        public var workouts: [Workout] = []
        public init() {}
        public var isEmpty: Bool { days.isEmpty && workouts.isEmpty }
    }

    // MARK: - base64

    /// Accept both standard and URL-safe base64, with or without `=` padding.
    public static func decodeBase64(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let pad = t.count % 4
        if pad != 0 { t += String(repeating: "=", count: 4 - pad) }
        return Data(base64Encoded: t)
    }

    // MARK: - Pure parse

    /// Parse the decoded payload text into days + workouts. Unknown record kinds and unparseable lines
    /// are skipped (forward-compatible). Days with no metric are dropped.
    public static func parse(_ text: String) -> Parsed {
        var out = Parsed()
        // Split on ANY newline via `Character.isNewline`. Critically, a CRLF (`\r\n`) is a SINGLE Swift
        // Character (extended grapheme cluster), so an `$0 == "\n" || $0 == "\r"` predicate would NOT
        // match it: a Windows/Shortcuts CRLF-terminated payload would then glue the line ending onto the
        // next record's kind field ("\r\nW" != "W") and silently DROP that valid record. `isNewline`
        // matches CR, LF and the CRLF grapheme. Trim newlines too (not just spaces) as belt-and-braces.
        for raw in text.split(whereSeparator: { $0.isNewline }) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let f = line.components(separatedBy: ",")
            guard let kind = f.first?.uppercased() else { continue }
            switch kind {
            case "D":
                if let d = parseDay(f) { out.days.append(d) }
            case "W":
                if let w = parseWorkout(f) { out.workouts.append(w) }
            default:
                continue   // forward-compatible: ignore record kinds this build doesn't know
            }
        }
        return out
    }

    private static func field(_ f: [String], _ i: Int) -> String? {
        guard i < f.count else { return nil }
        let v = f[i].trimmingCharacters(in: .whitespaces)
        return v.isEmpty ? nil : v
    }

    private static func parseDay(_ f: [String]) -> Day? {
        // D,day,steps,activeKcal,restingHr,hrvMs,avgHr,asleepMin,vo2max,weightKg
        guard let day = field(f, 1), isValidDay(day) else { return nil }
        var d = Day(day: day)
        d.steps      = field(f, 2).flatMap { Int($0) }
        d.activeKcal = field(f, 3).flatMap { Double($0) }
        d.restingHr  = field(f, 4).flatMap { Int($0) }
        d.hrvMs      = field(f, 5).flatMap { Double($0) }
        d.avgHr      = field(f, 6).flatMap { Int($0) }
        d.asleepMin  = field(f, 7).flatMap { Double($0) }
        d.vo2max     = field(f, 8).flatMap { Double($0) }
        d.weightKg   = field(f, 9).flatMap { Double($0) }
        return d.hasAnyMetric ? d : nil
    }

    private static func parseWorkout(_ f: [String]) -> Workout? {
        // W,startUnix,endUnix,sport,durationS,energyKcal,distanceM
        guard let startS = field(f, 1), let start = Int(startS),
              let endS = field(f, 2), let end = Int(endS),
              let sport = field(f, 3), end >= start else { return nil }
        var w = Workout(startTs: start, endTs: end, sport: sport)
        w.durationS  = field(f, 4).flatMap { Double($0) } ?? Double(end - start)
        w.energyKcal = field(f, 5).flatMap { Double($0) }
        w.distanceM  = field(f, 6).flatMap { Double($0) }
        return w
    }

    /// A strict `yyyy-MM-dd` shape check (the store keys on the day string; a garbage key would
    /// scatter rows). Calendar-validity is not enforced: the importer never date-maths the key.
    public static func isValidDay(_ s: String) -> Bool {
        let parts = s.split(separator: "-")
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return false }
        return true
    }

    // MARK: - Parsed → store rows

    /// Map the parsed days into the same three store shapes the `export.zip` importer writes
    /// (`AppleDaily`, `DailyMetric`, generic `MetricPoint`). Internal: only `makeBatch` consumes these.
    static func appleDailyRows(_ days: [Day]) -> [AppleDaily] {
        days.map { d in
            AppleDaily(day: d.day, steps: d.steps, activeKcal: d.activeKcal, basalKcal: nil,
                       vo2max: d.vo2max, avgHr: d.avgHr, maxHr: nil, walkingHr: nil,
                       weightKg: d.weightKg)
        }
    }

    static func dailyMetricRows(_ days: [Day]) -> [DailyMetric] {
        days.map { d in
            DailyMetric(day: d.day,
                        totalSleepMin: d.asleepMin, efficiency: nil,
                        deepMin: nil, remMin: nil, lightMin: nil, disturbances: nil,
                        restingHr: d.restingHr, avgHrv: d.hrvMs,
                        recovery: nil, strain: nil, exerciseCount: nil,
                        spo2Pct: nil, skinTempDevC: nil, respRateBpm: nil)
        }
    }

    static func metricPointRows(_ days: [Day]) -> [MetricPoint] {
        var out: [MetricPoint] = []
        for d in days {
            func add(_ key: String, _ v: Double?) { if let v { out.append(MetricPoint(day: d.day, key: key, value: v)) } }
            add("steps", d.steps.map(Double.init))
            add("active_kcal", d.activeKcal)
            add("resting_hr", d.restingHr.map(Double.init))
            add("hrv", d.hrvMs)
            add("avg_hr", d.avgHr.map(Double.init))
            add("asleep_min", d.asleepMin)
            add("vo2max", d.vo2max)
            add("weight", d.weightKg)
        }
        return out
    }

    static func workoutRows(_ workouts: [Workout], source: String) -> [WorkoutRow] {
        workouts.map { w in
            WorkoutRow(startTs: w.startTs, endTs: w.endTs, sport: w.sport,
                       source: source,
                       durationS: w.durationS, energyKcal: w.energyKcal,
                       avgHr: nil, maxHr: nil, strain: nil,
                       distanceM: w.distanceM, zonesJSON: nil, notes: nil)
        }
    }

    /// Map the parsed payload into the neutral `ImportBatch` the committer persists, under `source`. The
    /// strap loop-guard is a construction-time invariant of `ImportSource` (throws on a strap id), so the
    /// "never write imported data back onto the strap" rule holds for this path too. `workoutSource` is the
    /// persisted `workout.source` string (the app's WorkoutSource value).
    public static func makeBatch(from parsed: Parsed, source: String, workoutSource: String) throws -> ImportBatch {
        let importSource = try ImportSource(provenance: .shortcut, deviceId: source)
        return try ImportBatch(
            source: importSource,
            dailyMetrics: dailyMetricRows(parsed.days),
            metricPoints: metricPointRows(parsed.days),
            workouts: workoutRows(parsed.workouts, source: workoutSource),
            appleDaily: appleDailyRows(parsed.days))
    }
}
