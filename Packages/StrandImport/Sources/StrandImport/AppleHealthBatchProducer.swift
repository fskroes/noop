import Foundation
import WhoopStore

// AppleHealthBatchProducer.swift - the pure AppleHealthImportResult -> ImportBatch mapping (#3, Phase 2).
//
// The Apple Health importer's aggregate+map half, moved out of the app target so the whole import->store
// path is package-testable. recovery/strain are never set (Apple doesn't compute them). The persisted
// `workout.source` string is passed in (`workoutSource`, default "apple-health") so the app's WorkoutSource
// constant stays the single source of truth. No em-dashes.
public enum AppleHealthBatchProducer {

    /// The Apple Health mapping revision, stamped into the Import test-mode parser line.
    public static let importerVersion = 1

    /// The default persisted `workout.source` for Apple Health workouts (the app's WorkoutSource value).
    public static let defaultWorkoutSource = "apple-health"

    /// Aggregate a parsed Apple Health export and map it into the neutral `ImportBatch` the committer
    /// persists (appleDaily + dailyMetric + generic metricSeries + workouts).
    public static func makeBatch(from result: AppleHealthImportResult, deviceId: String,
                                 workoutSource: String = defaultWorkoutSource) throws -> ImportBatch {
        let daily = AppleHealthAggregator.aggregate(result)

        // Apple-specific daily aggregates (steps/energy/vo2/hr/weight).
        let appleRows = daily.map { d in
            AppleDaily(day: d.day,
                       steps: d.steps.map { Int($0) },
                       activeKcal: d.activeKcal, basalKcal: d.basalKcal, vo2max: d.vo2max,
                       avgHr: d.avgHr.map { Int($0.rounded()) },
                       maxHr: d.maxHr.map { Int($0.rounded()) },
                       walkingHr: d.walkingHr.map { Int($0.rounded()) },
                       weightKg: d.weightKg)
        }

        // Recovery-relevant subset into dailyMetric (recovery/strain are nil — Apple doesn't compute them).
        let dm = daily.map { d in
            DailyMetric(day: d.day,
                        totalSleepMin: d.asleepMin, efficiency: nil,
                        deepMin: d.deepMin, remMin: d.remMin, lightMin: d.coreMin,
                        disturbances: nil,
                        restingHr: d.restingHr.map { Int($0.rounded()) },
                        avgHrv: d.hrvSDNN, recovery: nil, strain: nil, exerciseCount: nil,
                        spo2Pct: d.spo2Pct, skinTempDevC: nil, respRateBpm: d.respRate)
        }

        // Everything, generically, for the metric explorer.
        let points = AppleHealthAggregator.metricPoints(daily)
            .map { MetricPoint(day: $0.day, key: $0.key, value: $0.value) }

        // Workouts.
        let workouts = result.workouts.map { w in
            WorkoutRow(startTs: Int(w.start.timeIntervalSince1970),
                       endTs: Int(w.end.timeIntervalSince1970),
                       sport: w.activityType, source: workoutSource,
                       durationS: w.durationS, energyKcal: w.energyKcal,
                       avgHr: nil, maxHr: nil, strain: nil,
                       distanceM: w.distanceM, zonesJSON: nil, notes: nil)
        }

        let source = try ImportSource(provenance: .appleHealth, deviceId: deviceId)
        return try ImportBatch(
            source: source,
            dailyMetrics: dm,
            metricPoints: points,
            workouts: workouts,
            appleDaily: appleRows,
            origin: ImportBatch.Origin(importerVersion: importerVersion,
                                       droppedRows: 0,
                                       skippedSpans: result.summary.skippedSpans,
                                       parsedCounts: result.summary.countsByCategory))
    }
}
