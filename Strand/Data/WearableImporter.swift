import Foundation
import WhoopStore
import StrandImport

/// Thin app wrapper over the Oura/Fitbit/Garmin import->store path: parse the export, map it into an
/// `ImportBatch` via the package `WearableBatchProducer`, commit it through the single `ImportCommitter`,
/// and (in Import test mode) emit the days/sleeps trace built from the committer's honest post-commit counts.
///
/// Phase 2 (#3): the mapping now lives in StrandImport so the whole path is package-testable. HONEST DATA:
/// a brand's own scores stay under REFERENCE keys; recovery/strain are never set. No em-dashes.
enum WearableImporter {

    /// The Oura/Fitbit/Garmin export mapping revision (forwarded from the package producer).
    static let importerVersion = WearableBatchProducer.importerVersion

    @discardableResult
    static func importExport(url: URL, into store: WhoopStore,
                             trace: (@Sendable ([String]) -> Void)? = nil) async throws -> WearableImportResult {
        let result = try ImportCoordinator().importWearableExport(from: url)
        let batch = try WearableBatchProducer.makeBatch(from: result)

        // The single write path: fixed upsert order + honest per-stage change counts + WAL checkpoint.
        let report = try await ImportCommitter().commit(batch, to: store)

        // Import & Data Ingest test mode: emit the per-stage / reject / day-delta trace iff the mode is on.
        // The counts come from the committer's report, so emission changes nothing saved and the trace can
        // never disagree with what persisted.
        if let trace {
            trace([
                ImportTrace.parserVersionLine(sourceKind: result.brand.dataSourceKind, importerVersion: importerVersion),
                ImportTrace.stageLine(category: "days", rowsIn: batch.dailyMetrics.count, rowsOut: report.written.dailyMetrics),
                ImportTrace.stageLine(category: "sleeps", rowsIn: batch.sleepSessions.count, rowsOut: report.written.sleepSessions),
                // The Oura/Fitbit/Garmin parser drops unusable rows upstream in StrandImport; the app map
                // keeps every day/sleep, so the reject signal at this seam is the day-delta below.
                ImportTrace.rejectLine(droppedRows: batch.origin.droppedRows, skippedSpans: batch.origin.skippedSpans),
                ImportTrace.dayDeltaLine(category: "days", daysMapped: batch.distinctDailyDays, daysPersisted: report.written.dailyMetrics),
            ])
        }

        return result
    }
}
