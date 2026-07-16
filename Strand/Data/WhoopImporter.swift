import Foundation
import WhoopStore
import StrandImport

/// Thin app wrapper over the WHOOP import->store path: parse the CSV export, map it into an `ImportBatch`
/// via the package `WhoopBatchProducer`, commit it through the single `ImportCommitter`, and (in Import
/// test mode) emit the WHOOP-labelled trace built from the committer's honest post-commit counts.
///
/// Phase 2 (#3): the mapping now lives in StrandImport (`WhoopBatchProducer.makeBatch`) so the whole path
/// is package-testable; this type keeps the app-facing signature and the WHOOP category labels. No em-dashes.
enum WhoopImporter {

    /// The WHOOP CSV mapping revision, stamped into the Import test-mode parser line (forwarded from the
    /// package producer so there is one source of truth).
    static let importerVersion = WhoopBatchProducer.importerVersion

    @discardableResult
    static func importExport(url: URL, into store: WhoopStore, deviceId: String,
                             trace: (@Sendable ([String]) -> Void)? = nil) async throws -> ImportSummary {
        let result = try ImportCoordinator().importWhoopExport(from: url)
        let batch = try WhoopBatchProducer.makeBatch(from: result, deviceId: deviceId)

        // The single write path: fixed upsert order + honest per-stage change counts + WAL checkpoint.
        let report = try await ImportCommitter().commit(batch, to: store)

        // Import & Data Ingest test mode (Test Centre): emit the per-stage / reject / day-delta trace iff
        // the mode is on. The caller passes a non-nil `trace` ONLY when TestCentre.active(.dataImport), so
        // nothing here runs when the mode is off (zero cost). The counts come from the committer's report,
        // so emitting them changes nothing about what was saved and the trace can never disagree with what
        // persisted. No raw cell value or file name is in any line.
        if let trace {
            trace(traceLines(batch: batch, report: report))
        }

        return result.summary
    }

    /// Build the WHOOP Import test-mode trace from the batch's parse-stage counts and the committer's
    /// honest post-commit counts. Keeps today's WHOOP category labels ("cycles"/"sleeps"/"workouts") so
    /// the output is byte-identical to the pre-Phase-2 importer; only the SOURCE of the persisted counts
    /// moved (from hand-rolled per-stage capture to the one committer's report).
    private static func traceLines(batch: ImportBatch, report: CommitReport) -> [String] {
        // dailyMetric is keyed by (deviceId, day), so metrics.count == the mapped distinct days.
        [
            ImportTrace.parserVersionLine(sourceKind: .whoopExport, importerVersion: importerVersion),
            ImportTrace.stageLine(category: "cycles", rowsIn: batch.dailyMetrics.count, rowsOut: report.written.dailyMetrics),
            ImportTrace.stageLine(category: "sleeps", rowsIn: batch.sleepSessions.count, rowsOut: report.written.sleepSessions),
            ImportTrace.stageLine(category: "workouts", rowsIn: batch.workouts.count, rowsOut: report.written.workouts),
            ImportTrace.rejectLine(droppedRows: batch.origin.droppedRows, skippedSpans: batch.origin.skippedSpans),
            ImportTrace.dayDeltaLine(category: "cycles", daysMapped: batch.distinctDailyDays, daysPersisted: report.written.dailyMetrics),
        ]
    }
}
