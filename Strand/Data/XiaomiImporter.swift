import Foundation
import WhoopStore
import StrandImport

/// Thin app wrapper over the Xiaomi / Mi Band import->store path: parse the Mi Fitness export, map it into
/// an `ImportBatch` via the package `XiaomiBatchProducer`, commit it through the single `ImportCommitter`,
/// and (in Import test mode) emit the days/sleeps trace from the committer's honest post-commit counts.
///
/// Phase 2 (#3): the mapping now lives in StrandImport so the whole path is package-testable. No em-dashes.
enum XiaomiImporter {

    /// Per-source partition key (mirrors `"my-whoop"` / `"apple-health"`).
    static let deviceId = XiaomiBatchProducer.deviceId

    /// The Mi Fitness mapping revision (forwarded from the package producer).
    static let importerVersion = XiaomiBatchProducer.importerVersion

    @discardableResult
    static func importExport(url: URL, into store: WhoopStore, deviceId: String = deviceId,
                             trace: (@Sendable ([String]) -> Void)? = nil) async throws -> ImportSummary {
        let result = try ImportCoordinator().importXiaomiBand(from: url)
        let batch = try XiaomiBatchProducer.makeBatch(from: result, deviceId: deviceId)

        // The single write path: fixed upsert order + honest per-stage change counts + WAL checkpoint.
        let report = try await ImportCommitter().commit(batch, to: store)

        // Import & Data Ingest test mode: emit the per-stage / reject / day-delta trace iff the mode is on.
        // The counts come from the committer's report, so emission changes nothing saved.
        if let trace {
            trace([
                ImportTrace.parserVersionLine(sourceKind: .xiaomiBand, importerVersion: importerVersion),
                ImportTrace.stageLine(category: "days", rowsIn: batch.dailyMetrics.count, rowsOut: report.written.dailyMetrics),
                ImportTrace.stageLine(category: "sleeps", rowsIn: batch.sleepSessions.count, rowsOut: report.written.sleepSessions),
                // The Mi Fitness rollups already drop unusable rows upstream in StrandImport; the app map
                // keeps every day/sleep, so the only reject signal at this seam is the day-delta below.
                ImportTrace.rejectLine(droppedRows: batch.origin.droppedRows, skippedSpans: batch.origin.skippedSpans),
                ImportTrace.dayDeltaLine(category: "days", daysMapped: batch.distinctDailyDays, daysPersisted: report.written.dailyMetrics),
            ])
        }

        return result.summary
    }
}
