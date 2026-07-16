import Foundation
import WhoopStore
import StrandImport

/// PR #581 — HealthKit-free Apple Health **import** for sideloaded iOS installs. The mirror of the
/// #155 export (`ShortcutHealthExport`): a free (7-day) signing identity can't carry the HealthKit
/// entitlement, so the in-app `AppleHealthImport` (which reads an `export.zip` via HealthKit-shaped
/// XML) is the user's only path — and that still works. This adds a SECOND, lighter path for the
/// data Apple Health can hand a Shortcut directly: the reporter builds a Siri Shortcut that reads
/// their daily Health totals + workouts and opens
///
///   noop://import-health?v=1&payload=<base64(text)>
///
/// where the decoded text is line-oriented, en_US_POSIX, NO header, one record per line. Two record
/// kinds, discriminated by the first field:
///
///   D,yyyy-MM-dd,steps,activeKcal,restingHr,hrvMs,avgHr,asleepMin,vo2max,weightKg
///   W,startUnix,endUnix,sport,durationS,energyKcal,distanceM
///
/// Empty fields keep their commas (fixed column positions); a missing optional is empty, not 0.
///
/// Phase 2 (#3): the pure line parse + the Parsed->ImportBatch mapping now live in the package
/// (`ShortcutHealthPayload`) so the whole payload->store path is package-testable; this type stays the
/// app-facing facade (URL decode, Outcome, the strap loop-guard on the target source) and commits through
/// the single `ImportCommitter`, which owns the upsert ordering and the WAL checkpoint (#590).
///
/// LOOP-FREEDOM (the #581 review's central risk). Everything this ingests lands under the
/// `apple-health` source id — the SAME source the `export.zip` importer writes and NEVER the strap
/// (`my-whoop`) source. The complementary export (#155) reads the strap source ONLY and writes into
/// Apple Health. So the round-trip is one-way at each hop:
///
///   strap (`my-whoop`)  --[#155 export Shortcut]-->  Apple Health  --[this import]-->  `apple-health`
///
/// A value this import writes can never be picked up by the export (the export ignores `apple-health`)
/// and so can never be re-logged into Apple Health and re-imported. `targetSource` is asserted equal to
/// `WorkoutSource.appleHealthSource` and is REJECTED if it is ever the strap source — a belt-and-braces
/// guard so a future caller can't accidentally point the ingest at the strap and create the loop; the
/// same loop-guard is now also a construction-time invariant of `ImportSource`.
/// `ShortcutHealthImportTests.testRejectsStrapTarget` pins this.
///
/// Platform-neutral (no UIKit) so it compiles into the macOS target too, mirroring `ShortcutHealthExport`;
/// the iOS-only `.onOpenURL` wiring lives in StrandiOS/ (see crossLaneNotes / Lane E) and calls
/// `AppModel.handleHealthImportURL(_:)`.
enum ShortcutHealthImport {

    /// The only source id this import is ever allowed to write to. Equal to the `export.zip` importer's
    /// source so the two Apple paths merge into one timeline. NEVER a strap device id.
    static let targetSource = WorkoutSource.appleHealthSource   // "apple-health"

    /// The strap source ids the import must never write to — writing here is what would close the
    /// export→import loop. Used only by the guard + its test.
    static let forbiddenSources: Set<String> = ["my-whoop", "my-whoop-noop"]

    static let scheme = "noop"
    static let host = "import-health"
    static let payloadParam = "payload"
    static let versionParam = "v"
    static let supportedVersion = 1

    enum Outcome: Error, Equatable {
        case imported(days: Int, workouts: Int)
        case nothingToImport
        case rejected(String)
    }

    // The pure parse types + line parse + row mapping live in the package. These aliases + forwards keep
    // the app-facing names (`ShortcutHealthImport.parse`, `.Parsed`, `.ParsedDay`, ...) stable.
    typealias Parsed = ShortcutHealthPayload.Parsed
    typealias ParsedDay = ShortcutHealthPayload.Day
    typealias ParsedWorkout = ShortcutHealthPayload.Workout

    /// Parse the decoded payload text into days + workouts (delegates to the package).
    static func parse(_ text: String) -> Parsed { ShortcutHealthPayload.parse(text) }

    /// A strict `yyyy-MM-dd` shape check (delegates to the package).
    static func isValidDay(_ s: String) -> Bool { ShortcutHealthPayload.isValidDay(s) }

    /// Accept both standard and URL-safe base64, with or without `=` padding (delegates to the package).
    static func decodeBase64(_ s: String) -> Data? { ShortcutHealthPayload.decodeBase64(s) }

    // MARK: - URL → outcome

    /// Validate + decode the `noop://import-health` URL into the raw text payload. Returns nil with a
    /// `.rejected` reason on any malformed/foreign URL so a stray deep link can't reach the store.
    static func decodePayload(from url: URL) -> Result<String, Outcome> {
        guard url.scheme?.lowercased() == scheme else {
            return .failure(.rejected("Not a noop:// link."))
        }
        guard url.host?.lowercased() == host else {
            return .failure(.rejected("Unsupported noop:// action."))
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let params = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        if let v = params[versionParam], let n = Int(v), n != supportedVersion {
            return .failure(.rejected("Unsupported import version \(n)."))
        }
        guard let b64 = params[payloadParam], !b64.isEmpty else {
            return .failure(.rejected("No import payload."))
        }
        // Tolerate URL-safe base64 (Shortcuts' "Base64 Encode" can emit either) + missing padding.
        guard let data = decodeBase64(b64), let text = String(data: data, encoding: .utf8) else {
            return .failure(.rejected("Couldn't decode the import payload."))
        }
        return .success(text)
    }

    // MARK: - Ingest

    /// Decode → parse → commit into `store` under `targetSource` via the single `ImportCommitter` (which
    /// owns the upsert ordering and the WAL checkpoint #590). Returns a typed outcome. Rejects any
    /// caller-supplied source that targets the strap (loop guard). Does NOT refresh the dashboard — the
    /// caller (AppModel) does, matching the file-import path.
    @discardableResult
    static func ingest(url: URL, into store: WhoopStore,
                       targetSource source: String = ShortcutHealthImport.targetSource) async -> Outcome {
        // Loop guard: never write to the strap source, and only ever the Apple Health source. This pins the
        // target beyond ImportSource's strap check (which alone would allow any non-strap id).
        guard !forbiddenSources.contains(source), source == targetSource else {
            return .rejected("Import target must be the Apple Health source, not the strap.")
        }
        let text: String
        switch decodePayload(from: url) {
        case .success(let t): text = t
        case .failure(let outcome): return outcome
        }
        let parsed = parse(text)
        guard !parsed.isEmpty else { return .nothingToImport }
        do {
            let batch = try ShortcutHealthPayload.makeBatch(from: parsed, source: source,
                                                            workoutSource: WorkoutSource.appleHealthSource)
            try await ImportCommitter().commit(batch, to: store)
            return .imported(days: parsed.days.count, workouts: parsed.workouts.count)
        } catch {
            return .rejected("Import failed: \(error.localizedDescription)")
        }
    }
}
