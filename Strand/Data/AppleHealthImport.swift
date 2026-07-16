import Foundation
import WhoopStore
import StrandImport

/// Thin app wrapper over the Apple Health import->store path: parse + aggregate the export, map it into an
/// `ImportBatch` via the package `AppleHealthBatchProducer`, commit it through the single `ImportCommitter`,
/// and (in Import test mode) emit the appleDaily/dailyMetric/workouts trace from the committer's honest
/// post-commit counts. Data lands under its own source id ("apple-health") beside WHOOP.
///
/// Phase 2 (#3): the mapping now lives in StrandImport so the whole path is package-testable. No em-dashes.
enum AppleHealthImport {

    /// The Apple Health mapping revision (forwarded from the package producer).
    static let importerVersion = AppleHealthBatchProducer.importerVersion

    @discardableResult
    static func importExport(url: URL, into store: WhoopStore, deviceId: String,
                             trace: (@Sendable ([String]) -> Void)? = nil) async throws -> ImportSummary {
        // retainRawSamples:false — a multi-year export is millions of HealthSample
        // structs (hundreds of MB to >1 GB); iOS jetsam-kills the app if we hold
        // them all (issue #355). The importer folds them into per-day aggregates
        // incrementally and drops the raw array; the aggregator consumes the
        // pre-folded `sampleDailies`.
        let result = try ImportCoordinator().importAppleHealth(from: url, retainRawSamples: false)
        let batch = try AppleHealthBatchProducer.makeBatch(from: result, deviceId: deviceId,
                                                           workoutSource: WorkoutSource.appleHealthSource)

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
}
