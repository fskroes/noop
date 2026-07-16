import Foundation
import WhoopStore

// ImportEnrichment.swift - the committer's source-agnostic Derived-metric step (#3, ADR-0001, Phase 3).
//
// Until Phase 3 the derivation math (a daily stress proxy, restorative sleep, HR-zone minutes) lived ONLY
// in the WHOOP producer, hand-computed from its parsed cycles and written as ordinary measured points. This
// moves it to ONE pure function the committer runs for EVERY Import Source, reading the raw values off the
// store-shaped ImportBatch (metric points + workouts) rather than any one source's parse result. Any source
// that carries the raw keys now gains the same derived series - the deliberate behavior change landed in
// commit 17 (wearable/etc. snapshots gain series they never had).
//
// The output is a pure `[MetricPoint]` keyed with committer-internal `MetricKey(derived:)` keys, so a
// derived series can never be forged by an importer or the app layer - only this step, inside the module,
// mints one. Reading off the persisted batch (not the parse result) is what makes it source-agnostic: the
// enrichment cannot see a brand's private columns, only the neutral keys every source already writes.
//
// The math is byte-pinned to the pre-refactor WHOOP output (ImportEnrichmentTests + whoop_golden.txt), so
// the WHOOP snapshot is unchanged when the producer stops emitting these points. No em-dashes.
enum ImportEnrichment {

    /// Every Derived metric point for `batch`, keyed under the committer-internal derived namespace. Reads
    /// only the neutral store-shaped collections (metric points + workouts), so it applies identically to
    /// every source: a source that carries the raw keys gains the series, one that does not gains nothing.
    static func derive(from batch: ImportBatch) -> [MetricPoint] {
        stressProxyPoints(batch.metricPoints)
            + restorativeSleepPoints(batch.metricPoints)
            + hrZoneMinutePoints(batch.workouts)
    }

    // MARK: - Stress proxy (RHR up + HRV down vs the personal baseline)

    /// A daily stress proxy from resting HR (up) + HRV (down) measured against the batch's OWN rhr/hrv
    /// baseline. Needs both a `rhr` and an `hrv` point for a day; the baseline mean/std spans every rhr (and
    /// every hrv) point in the batch, matching the pre-refactor per-cycle math exactly.
    private static func stressProxyPoints(_ points: [MetricPoint]) -> [MetricPoint] {
        let rhrKey = MetricKey(.rhr).rawValue
        let hrvKey = MetricKey(.hrv).rawValue
        let rhrValues = points.filter { $0.key == rhrKey }.map(\.value)
        let hrvValues = points.filter { $0.key == hrvKey }.map(\.value)
        guard !rhrValues.isEmpty, !hrvValues.isEmpty else { return [] }

        let (rm, rs) = meanStd(rhrValues)
        let (hm, hs) = meanStd(hrvValues)
        var rhrByDay: [String: Double] = [:]
        var hrvByDay: [String: Double] = [:]
        for p in points where p.key == rhrKey { rhrByDay[p.day] = p.value }
        for p in points where p.key == hrvKey { hrvByDay[p.day] = p.value }

        var out: [MetricPoint] = []
        for day in Set(rhrByDay.keys).intersection(hrvByDay.keys) {
            let rhr = rhrByDay[day]!, hrv = hrvByDay[day]!
            let z = 0.6 * ((rhr - rm) / rs) - 0.6 * ((hrv - hm) / hs)
            out.append(derivedPoint(day: day, .stressProxy, max(0, min(3, 1.5 + z))))
        }
        return out
    }

    // MARK: - Restorative sleep (deep + REM)

    /// Restorative sleep minutes (deep + REM) and its share of total sleep, for any day carrying both a
    /// `sleep_deep_min` and a `sleep_rem_min` point (the percentage additionally needs a positive
    /// `sleep_total_min`).
    private static func restorativeSleepPoints(_ points: [MetricPoint]) -> [MetricPoint] {
        let deepKey = MetricKey(.sleepDeepMin).rawValue
        let remKey = MetricKey(.sleepRemMin).rawValue
        let totalKey = MetricKey(.sleepTotalMin).rawValue
        var deepByDay: [String: Double] = [:]
        var remByDay: [String: Double] = [:]
        var totalByDay: [String: Double] = [:]
        for p in points {
            switch p.key {
            case deepKey:  deepByDay[p.day] = p.value
            case remKey:   remByDay[p.day] = p.value
            case totalKey: totalByDay[p.day] = p.value
            default: break
            }
        }

        var out: [MetricPoint] = []
        for day in Set(deepByDay.keys).intersection(remByDay.keys) {
            let restorative = deepByDay[day]! + remByDay[day]!
            out.append(derivedPoint(day: day, .restorativeMin, restorative))
            if let total = totalByDay[day], total > 0 {
                out.append(derivedPoint(day: day, .restorativePct, restorative / total * 100))
            }
        }
        return out
    }

    // MARK: - HR-zone minutes (folded from the day's zoned workouts)

    /// Per-day HR-zone minutes from every workout that recorded a zone breakdown. Each workout's minutes are
    /// split across its five zones by the zone percentages in `zonesJSON`, then summed by the UTC calendar day
    /// of its start. Deliberate ADR-0001 consequence, not an oversight: enrichment reads the store-shaped
    /// batch, and a persisted `WorkoutRow` keeps only the UTC `startTs` (no per-workout timezone, and the
    /// schema is out of scope to change). The pre-refactor WHOOP producer keyed off the workout's LOCAL day
    /// (`tzOffsetMin`), so a workout whose local day differs from its UTC day now attributes its zone minutes
    /// to the adjacent day. The golden fixtures do not straddle that boundary, so the snapshot is unchanged;
    /// this is a correlation-only series where the shift is acceptable. Stress + restorative are unaffected
    /// (they read day-keyed metric points, whose day was already resolved at parse time).
    private static func hrZoneMinutePoints(_ workouts: [WorkoutRow]) -> [MetricPoint] {
        var zoneMinutesByDay: [String: [Double]] = [:]
        for w in workouts {
            // Reuse the canonical zonesJSON parser so both the macOS ("z1".."z5") and Android
            // ("zone1".."zone5") key forms are read; nil when the workout carries no usable zone data.
            guard let pcts = WhoopCsvExporter.zonePercents(w.zonesJSON) else { continue }
            let day = utcDayString(unixSeconds: w.startTs)
            let durationMin = (w.durationS ?? Double(w.endTs - w.startTs)) / 60.0
            var arr = zoneMinutesByDay[day] ?? [0, 0, 0, 0, 0]
            for i in 0..<5 { arr[i] += durationMin * pcts[i] / 100.0 }
            zoneMinutesByDay[day] = arr
        }

        var out: [MetricPoint] = []
        for (day, a) in zoneMinutesByDay {
            out.append(derivedPoint(day: day, .hrZone1Min, a[0]))
            out.append(derivedPoint(day: day, .hrZone2Min, a[1]))
            out.append(derivedPoint(day: day, .hrZone3Min, a[2]))
            out.append(derivedPoint(day: day, .hrZone4Min, a[3]))
            out.append(derivedPoint(day: day, .hrZone5Min, a[4]))
            out.append(derivedPoint(day: day, .hrZones13Min, a[0] + a[1] + a[2]))
            out.append(derivedPoint(day: day, .hrZones45Min, a[3] + a[4]))
            out.append(derivedPoint(day: day, .hrZonesAllMin, a.reduce(0, +)))
        }
        return out
    }

    // MARK: - Shared helpers

    /// Mean and standard deviation (population), with the std floored so a zero-variance baseline (e.g. a
    /// single day) can never divide by zero. Matches the pre-refactor WHOOP importer's helper exactly.
    private static func meanStd(_ a: [Double]) -> (Double, Double) {
        guard !a.isEmpty else { return (0, 1) }
        let m = a.reduce(0, +) / Double(a.count)
        let v = a.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(a.count)
        return (m, max(v.squareRoot(), 0.0001))
    }

    /// The UTC calendar day (YYYY-MM-DD) of a unix-seconds instant.
    private static func utcDayString(unixSeconds: Int) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(unixSeconds)))
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private static func derivedPoint(day: String, _ key: MetricKey.Derived, _ value: Double) -> MetricPoint {
        MetricPoint(day: day, key: MetricKey(derived: key).rawValue, value: value)
    }
}
