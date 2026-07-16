import Foundation
import WhoopStore
import StrandImport

/// Maps a parsed + aggregated Apple Health export into the on-device store under its own
/// source id ("apple-health"), so it sits BESIDE Whoop for the per-source pages and cross-source
/// consensus. Populates appleDaily, dailyMetric, the generic metricSeries, and workouts.
enum AppleHealthImport {

    /// The Apple Health mapping revision, stamped into the Import test-mode parser line. Bump when this
    /// importer's aggregate->store mapping changes.
    static let importerVersion = 1

    @discardableResult
    static func importExport(url: URL, into store: WhoopStore, deviceId: String,
                             trace: (@Sendable ([String]) -> Void)? = nil) async throws -> ImportSummary {
        // retainRawSamples:false — a multi-year export is millions of HealthSample
        // structs (hundreds of MB to >1 GB); iOS jetsam-kills the app if we hold
        // them all (issue #355). The importer folds them into per-day aggregates
        // incrementally and drops the raw array; `aggregate` consumes the
        // pre-folded `sampleDailies`.
        let result = try ImportCoordinator().importAppleHealth(from: url, retainRawSamples: false)
        let batch = try makeBatch(from: result, deviceId: deviceId)

        // The single write path: fixed upsert order + honest per-stage change counts + WAL checkpoint.
        let report = try await ImportCommitter().commit(batch, to: store)

        // Import & Data Ingest test mode: emit the per-stage / reject / day-delta trace iff the mode is on
        // (the caller passes a non-nil `trace` only when TestCentre.active(.dataImport)). The counts come
        // from the committer's report, so emission changes nothing saved and the trace stays honest.
        if let trace {
            trace([
                ImportTrace.parserVersionLine(sourceKind: .appleHealth, importerVersion: importerVersion),
                ImportTrace.stageLine(category: "appleDaily", rowsIn: batch.appleDaily.count, rowsOut: report.written.appleDaily),
                ImportTrace.stageLine(category: "dailyMetric", rowsIn: batch.dailyMetrics.count, rowsOut: report.written.dailyMetrics),
                ImportTrace.stageLine(category: "workouts", rowsIn: batch.workouts.count, rowsOut: report.written.workouts),
                // Apple Health is tolerant: skippedSpans counts XML spans the sanitizer scrubbed / a partial
                // parse. The aggregator drops nothing further, so droppedRows is 0 here.
                ImportTrace.rejectLine(droppedRows: batch.origin.droppedRows, skippedSpans: batch.origin.skippedSpans),
                // Apple keys its day-delta on the appleDaily stage (its own daily aggregate rows).
                ImportTrace.dayDeltaLine(category: "appleDaily", daysMapped: Set(batch.appleDaily.map(\.day)).count, daysPersisted: report.written.appleDaily),
            ])
        }

        return result.summary
    }

    /// Pure producer: aggregate a parsed Apple Health export and map it into the neutral `ImportBatch` the
    /// committer persists (appleDaily + dailyMetric + generic metricSeries + workouts). recovery/strain are
    /// never set (Apple doesn't compute them).
    static func makeBatch(from result: AppleHealthImportResult, deviceId: String) throws -> ImportBatch {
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
                       sport: w.activityType, source: WorkoutSource.appleHealthSource,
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
