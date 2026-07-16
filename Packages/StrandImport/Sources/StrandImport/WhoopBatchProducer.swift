import Foundation
import WhoopStore

// WhoopBatchProducer.swift - the pure WhoopImportResult -> ImportBatch mapping (#3, Phase 2).
//
// This is the WHOOP importer's "map" half, moved out of the app target so the whole import->store path is
// package-testable: the package golden characterization (ImportBatchGoldenTests) drives this producer + the
// ImportCommitter against an in-memory store and byte-compares the dump, exactly as the app golden does.
// The app's WhoopImporter is now a thin wrapper that parses, calls this producer, commits, and (in Import
// test mode) emits its own trace.
//
// The derivation math (stress proxy, HR-zone minutes, restorative sleep) lives here as ordinary MEASURED
// points so the golden snapshot is unchanged; Phase 3 moves it into the committer's source-agnostic
// enrichment. No em-dashes.
public enum WhoopBatchProducer {

    /// The WHOOP CSV mapping revision, stamped into the Import test-mode parser line. Bump when this
    /// producer's column->store mapping changes so a shared report's parser version is unambiguous.
    public static let importerVersion = 1

    /// Map a parsed WHOOP export into the neutral `ImportBatch` the committer persists. Nothing is written;
    /// the batch's `Origin` carries the parse-vs-map drop count and the importer version the trace reads.
    public static func makeBatch(from result: WhoopImportResult, deviceId: String) throws -> ImportBatch {
        // physiological_cycles → DailyMetric (one row per sleep-to-sleep day)
        var metrics: [DailyMetric] = []
        for c in result.cycles {
            guard let day = cycleDay(wake: c.wakeOnset, end: c.cycleEnd, start: c.cycleStart,
                                     tzOffsetMin: c.tzOffsetMin) else { continue }
            metrics.append(DailyMetric(
                day: day,
                totalSleepMin: c.asleepDurationMin,
                efficiency: c.sleepEfficiencyPct,
                deepMin: c.deepSleepDurationMin,
                remMin: c.remDurationMin,
                lightMin: c.lightSleepDurationMin,
                disturbances: nil,
                restingHr: c.restingHeartRate.map { Int($0.rounded()) },
                avgHrv: c.hrvMs,
                recovery: c.recoveryScore,
                // WHOOP Day Strain (0-21) -> NOOP's 0-100 Effort axis at the store boundary.
                strain: WhoopExportImporter.effortFromImportedDayStrain(c.dayStrain),
                exerciseCount: nil,
                spo2Pct: c.bloodOxygenPct,
                skinTempDevC: c.skinTempCelsius,   // NOTE: Whoop export gives absolute C, not a baseline deviation
                respRateBpm: c.respiratoryRate))
        }

        // sleeps → CachedSleepSession (stage durations encoded as JSON; export has no per-epoch timeline)
        var sessions: [CachedSleepSession] = []
        for s in result.sleeps where !s.isNap {
            guard let onset = s.sleepOnset, let wake = s.wakeOnset else { continue }
            let stages: [String: Double] = [
                "light": s.lightSleepDurationMin ?? 0,
                "deep": s.deepSleepDurationMin ?? 0,
                "rem": s.remDurationMin ?? 0,
                "awake": s.awakeDurationMin ?? 0,
            ]
            let json = (try? JSONSerialization.data(withJSONObject: stages))
                .flatMap { String(data: $0, encoding: .utf8) }
            sessions.append(CachedSleepSession(
                startTs: Int(onset.timeIntervalSince1970),
                endTs: Int(wake.timeIntervalSince1970),
                efficiency: s.sleepEfficiencyPct,
                restingHr: nil, avgHrv: nil, stagesJSON: json))
        }

        // Generic metric series — every cycle field, keyed, for the explorer + correlations.
        var points: [MetricPoint] = []
        func add(_ day: String, _ key: String, _ v: Double?) {
            if let v { points.append(MetricPoint(day: day, key: key, value: v)) }
        }
        for c in result.cycles {
            guard let day = cycleDay(wake: c.wakeOnset, end: c.cycleEnd, start: c.cycleStart,
                                     tzOffsetMin: c.tzOffsetMin) else { continue }
            add(day, "recovery", c.recoveryScore);        add(day, "strain", WhoopExportImporter.effortFromImportedDayStrain(c.dayStrain))
            add(day, "rhr", c.restingHeartRate);          add(day, "hrv", c.hrvMs)
            add(day, "spo2", c.bloodOxygenPct);           add(day, "skin_temp", c.skinTempCelsius)
            add(day, "resp_rate", c.respiratoryRate);     add(day, "energy_kcal", c.energyKcal)
            add(day, "avg_hr", c.avgHeartRate);           add(day, "max_hr", c.maxHeartRate)
            add(day, "sleep_total_min", c.asleepDurationMin); add(day, "in_bed_min", c.inBedDurationMin)
            add(day, "sleep_deep_min", c.deepSleepDurationMin); add(day, "sleep_rem_min", c.remDurationMin)
            add(day, "sleep_light_min", c.lightSleepDurationMin); add(day, "awake_min", c.awakeDurationMin)
            add(day, "sleep_efficiency", c.sleepEfficiencyPct); add(day, "sleep_performance", c.sleepPerformancePct)
            add(day, "sleep_consistency", c.sleepConsistencyPct); add(day, "sleep_need_min", c.sleepNeedMin)
            add(day, "sleep_debt_min", c.sleepDebtMin)
            if let deep = c.deepSleepDurationMin, let rem = c.remDurationMin {
                add(day, "restorative_min", deep + rem)
                if let asleep = c.asleepDurationMin, asleep > 0 {
                    add(day, "restorative_pct", (deep + rem) / asleep * 100)
                }
            }
            if let asleep = c.asleepDurationMin, let need = c.sleepNeedMin, need > 0 {
                add(day, "hours_vs_needed_pct", asleep / need * 100)
            }
        }
        // Derived: a daily stress proxy from RHR (up) + HRV (down) vs the personal baseline.
        func meanStd(_ a: [Double]) -> (Double, Double) {
            guard !a.isEmpty else { return (0, 1) }
            let m = a.reduce(0, +) / Double(a.count)
            let v = a.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(a.count)
            return (m, max(v.squareRoot(), 0.0001))
        }
        let (rm, rs) = meanStd(result.cycles.compactMap(\.restingHeartRate))
        let (hm, hs) = meanStd(result.cycles.compactMap(\.hrvMs))
        for c in result.cycles {
            guard let rhr = c.restingHeartRate, let hrv = c.hrvMs,
                  let day = cycleDay(wake: c.wakeOnset, end: c.cycleEnd, start: c.cycleStart,
                                     tzOffsetMin: c.tzOffsetMin) else { continue }
            let z = 0.6 * ((rhr - rm) / rs) - 0.6 * ((hrv - hm) / hs)
            add(day, "stress", max(0, min(3, 1.5 + z)))
        }
        // Derived: daily HR-zone minutes + strength-activity time from workouts.
        var zoneByDay: [String: [Double]] = [:]
        var strengthByDay: [String: Double] = [:]
        for w in result.workouts {
            guard let s = w.workoutStart, let e = w.workoutEnd else { continue }
            let day = dayString(s, tzOffsetMin: w.tzOffsetMin)
            let dur = e.timeIntervalSince(s) / 60.0
            let zp = [w.hrZone1Pct, w.hrZone2Pct, w.hrZone3Pct, w.hrZone4Pct, w.hrZone5Pct]
            var arr = zoneByDay[day] ?? [0, 0, 0, 0, 0]
            for i in 0..<5 { if let p = zp[i] { arr[i] += dur * p / 100.0 } }
            zoneByDay[day] = arr
            if let n = w.activityName?.lowercased(), n.contains("strength") || n.contains("weight") {
                strengthByDay[day, default: 0] += dur
            }
        }
        for (day, a) in zoneByDay {
            add(day, "hr_zone1_min", a[0]); add(day, "hr_zone2_min", a[1]); add(day, "hr_zone3_min", a[2])
            add(day, "hr_zone4_min", a[3]); add(day, "hr_zone5_min", a[4])
            add(day, "hr_zones13_min", a[0] + a[1] + a[2]); add(day, "hr_zones45_min", a[3] + a[4])
            add(day, "hr_zones_all_min", a.reduce(0, +))
        }
        for (day, m) in strengthByDay { add(day, "strength_min", m) }

        // Journal behaviours → correlation insights.
        let journal: [JournalEntry] = result.journal.compactMap { j in
            // journal_entries.csv carries only cycle_start (the onset evening), no wake time, so entries
            // stay keyed to the onset day rather than the wake day the cycle metrics now use. A minor
            // correlation-only offset; aligning it needs the parser to thread each cycle's wake day.
            guard let start = j.cycleStart, let q = j.question else { return nil }
            return JournalEntry(day: dayString(start, tzOffsetMin: j.tzOffsetMin),
                                question: q,
                                answeredYes: (j.answer ?? "").lowercased() == "true",
                                notes: j.notes)
        }

        // Workouts.
        let workouts: [WorkoutRow] = result.workouts.compactMap { w in
            guard let s = w.workoutStart, let e = w.workoutEnd else { return nil }
            let zones = ["z1": w.hrZone1Pct, "z2": w.hrZone2Pct, "z3": w.hrZone3Pct,
                         "z4": w.hrZone4Pct, "z5": w.hrZone5Pct].compactMapValues { $0 }
            let zjson = (try? JSONSerialization.data(withJSONObject: zones))
                .flatMap { String(data: $0, encoding: .utf8) }
            return WorkoutRow(startTs: Int(s.timeIntervalSince1970), endTs: Int(e.timeIntervalSince1970),
                              sport: w.activityName ?? "Workout", source: "whoop",
                              durationS: e.timeIntervalSince(s), energyKcal: w.energyKcal,
                              avgHr: w.avgHeartRate.map { Int($0.rounded()) },
                              maxHr: w.maxHeartRate.map { Int($0.rounded()) },
                              strain: WhoopExportImporter.effortFromImportedDayStrain(w.activityStrain), distanceM: w.distanceMeters,
                              zonesJSON: zjson, notes: nil)
        }

        // Rows the PARSER produced but this map then dropped (a cycle with no wake day, a non-nap sleep
        // with no onset/wake, a workout with no start/end): the genuine ingest reject count, carried on the
        // Origin for the trace's reject line.
        let counts = result.summary.countsByCategory
        let droppedInMap = max(0, (counts["cycles"] ?? 0) - metrics.count)
            + max(0, (counts["sleeps"] ?? 0) - sessions.count)
            + max(0, (counts["workouts"] ?? 0) - workouts.count)

        let source = try ImportSource(provenance: .whoop, deviceId: deviceId)
        return try ImportBatch(
            source: source,
            dailyMetrics: metrics,
            sleepSessions: sessions,
            metricPoints: points,
            workouts: workouts,
            journal: journal,
            origin: ImportBatch.Origin(importerVersion: importerVersion,
                                       droppedRows: droppedInMap,
                                       skippedSpans: result.summary.skippedSpans,
                                       parsedCounts: counts))
    }

    /// The NOOP day a WHOOP cycle belongs to: the local calendar day you WOKE. See
    /// `WhoopDayKeying.wakeDayKey` for the full rationale (WHOOP exports are onset-to-onset, so a
    /// cycle's start is the evening before; keying off it blanked Today for import-only users, v8.2.1).
    private static func cycleDay(wake: Date?, end: Date?, start: Date?, tzOffsetMin: Int) -> String? {
        WhoopDayKeying.wakeDayKey(wake: wake, end: end, start: start, tzOffsetMin: tzOffsetMin)
    }

    /// Local-calendar day string for the cycle's own UTC offset.
    private static func dayString(_ d: Date, tzOffsetMin: Int) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: tzOffsetMin * 60) ?? TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
