import Foundation

// ImportSource.swift - the provenance of one import run, and the type home of the strap loop-guard
// (#3, ADR-0001).
//
// Today the "never write imported data to the strap" guard lives as a hand-rolled `forbiddenSources`
// check in ONE importer (ShortcutHealthImport); every other path is on the honour system. NOOP can export
// the strap's own data into Apple Health (#155), so if an import then wrote back into the strap partition
// (`my-whoop`) the two would form a feedback loop that re-imports NOOP's own numbers as if they were fresh.
//
// `ImportSource` makes that unrepresentable: its initializer THROWS when a non-WHOOP provenance targets a
// strap partition, so the loop-guard is enforced once, for every Import Source, before a batch can even be
// built. The WHOOP CSV import is the sole legitimate owner of the strap partition (that IS where its rows
// belong), so `.whoop` is the one provenance allowed to name a strap device id.
//
// Phase 1: the type exists and is unit-tested but nothing constructs it yet. No em-dashes. The Kotlin twin
// mirrors the same guard once the Swift interface settles.
public struct ImportSource: Hashable, Sendable {

    /// Where an import run's data comes from. One case per Import Source (WHOOP CSV export, Apple Health
    /// export, the three wearable own-data exports, the Mi Fitness band export, and the Apple-Health
    /// Shortcut payload). Drives the store partition id, the trace `sourceKind`, and the Honest-Data gate
    /// (only `.whoop` may carry NOOP recovery/strain scores on a daily metric).
    public enum Provenance: Hashable, Sendable, CaseIterable {
        /// WHOOP CSV export. The ONLY provenance that owns the strap partition and the ONLY one whose
        /// batch may carry non-nil recovery/strain (they ARE NOOP's own scores for the strap).
        case whoop
        case appleHealth
        case oura
        case fitbit
        case garmin
        case xiaomiBand
        /// Apple Health delivered via the import Shortcut payload. Writes the SAME `apple-health` partition
        /// as the export.zip path so the two Apple timelines merge; never the strap.
        case shortcut

        /// The trace source-kind for this provenance (the `import parser=<kind>` line). Apple's two paths
        /// both report `.appleHealth`; the wearable brands map to their own kinds.
        public var sourceKind: DataSourceKind {
            switch self {
            case .whoop:      return .whoopExport
            case .appleHealth, .shortcut: return .appleHealth
            case .oura:       return .ouraImport
            case .fitbit:     return .fitbitImport
            case .garmin:     return .garminImport
            case .xiaomiBand: return .xiaomiBand
            }
        }

        /// True for the one provenance (WHOOP) allowed to write the strap partition. Gates the loop-guard
        /// (`ImportSource.init`): every OTHER provenance is rejected from a strap device id.
        public var ownsStrapPartition: Bool { self == .whoop }

        /// True for the one provenance whose batch may carry NOOP's OWN scores (recovery/strain) on a
        /// daily metric - the Honest-Data rule. Deliberately SEPARATE from `ownsStrapPartition` even though
        /// both are `.whoop` today: they are two distinct invariants (where may I write vs may I claim a
        /// NOOP score), and fusing them would let a hypothetical future strap-owning source smuggle scores
        /// through. `ImportBatch.init` gates on THIS.
        public var mayCarryNoopScores: Bool { self == .whoop }
    }

    /// The store partitions imported data must NEVER be written to - writing here is what would close the
    /// export -> Apple Health -> import loop back onto the strap's own data. Mirrors the pre-refactor
    /// `ShortcutHealthImport.forbiddenSources`.
    public static let strapDeviceIds: Set<String> = ["my-whoop", "my-whoop-noop"]

    /// Why an `ImportSource` could not be constructed.
    public enum InitError: Error, Equatable, CustomStringConvertible {
        /// A non-WHOOP provenance tried to target a strap partition (the export/import loop-guard).
        case strapLoopRejected(deviceId: String, provenance: Provenance)
        /// The device id was empty (a partition must have a name).
        case emptyDeviceId

        public var description: String {
            switch self {
            case .strapLoopRejected(let id, let p):
                return "ImportSource: provenance \(p) may not write the strap partition \"\(id)\" (loop-guard)"
            case .emptyDeviceId:
                return "ImportSource: deviceId must not be empty"
            }
        }
    }

    /// The provenance of this import run.
    public let provenance: Provenance
    /// The store partition every row of this run is written under (the `deviceId`).
    public let deviceId: String

    /// Build an import source, enforcing the strap loop-guard. Throws `strapLoopRejected` when a
    /// non-WHOOP provenance names a strap partition, so imported data can never be written back onto the
    /// strap's own timeline; throws `emptyDeviceId` when the partition name is blank.
    public init(provenance: Provenance, deviceId: String) throws {
        guard !deviceId.isEmpty else { throw InitError.emptyDeviceId }
        if Self.strapDeviceIds.contains(deviceId), !provenance.ownsStrapPartition {
            throw InitError.strapLoopRejected(deviceId: deviceId, provenance: provenance)
        }
        self.provenance = provenance
        self.deviceId = deviceId
    }

    /// The trace source-kind for this run (convenience passthrough to `provenance.sourceKind`).
    public var sourceKind: DataSourceKind { provenance.sourceKind }
}
