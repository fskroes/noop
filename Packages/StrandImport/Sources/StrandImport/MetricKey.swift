import Foundation

// MetricKey.swift - the type fence around the long-format metric-series key space (#3, ADR-0001).
//
// The five importers currently pass raw `String` keys straight into `store.upsertMetricSeries`, so a
// typo ("recovry") or a brand's own score smuggled in as if it were a measured input is a compile-clean
// bug. `MetricKey` closes that door: it has NO public raw-string initializer, so a metric point can only
// ever carry a key from one of three provably-distinct spaces:
//
//   - MEASURED    - the closed vocabulary of raw values an Import Source is allowed to carry straight
//                   from its export (`MetricKey.Measured`, one case per key). This is exactly the set the
//                   pre-refactor importers write; the rawValues are byte-identical so the golden
//                   snapshots stay unchanged through the Phase 2 migration.
//   - REFERENCE   - a brand's OWN score (Oura readiness, a brand sleep score), stored for browsing only
//                   and NEVER an input to NOOP's scores. `init(reference:)` ALWAYS emits a `ref_`-prefixed
//                   key, so a reference metric is unmistakable and can never collide with a measured one
//                   (the "HONEST DATA" rule, made a type invariant).
//   - DERIVED     - a metric NOOP computes itself in the committer's source-agnostic enrichment (the
//                   stress proxy, HR-zone minutes, restorative sleep). Its initializer is committer-internal
//                   (`init(derived:)`, not public) so only the enrichment step can mint a derived key.
//
// This is Phase 1 of the seam: the type exists and is unit-tested but nothing constructs it yet. No em-dashes.
// The Kotlin twin will mirror the same three spaces once the Swift interface settles.
public struct MetricKey: Hashable, Sendable, CustomStringConvertible {

    /// The persisted key string, exactly as it lands in `metricSeries.key`. Read-only: there is no
    /// public initializer that takes an arbitrary `String`, so every value here came from one of the
    /// three vetted constructors below.
    public let rawValue: String

    public var description: String { rawValue }

    // MARK: - Measured (closed vocabulary)

    /// The complete set of raw metric keys an Import Source may carry straight from its export. One case
    /// per key; the `rawValue` of each is the EXACT string the pre-refactor importers persist, so keying a
    /// point through `MetricKey(.rhr)` is byte-identical to today's `"rhr"` and the golden snapshots do not
    /// move. Adding a sixth source (or a new column) means adding a case here - a deliberate, reviewable
    /// widening of the vocabulary rather than a silent new string.
    public enum Measured: String, CaseIterable, Sendable {
        // Recovery / cardiovascular inputs
        case recovery
        case strain
        case rhr
        case hrv
        case spo2
        case skinTemp = "skin_temp"
        case skinTempDevC = "skin_temp_dev_c"
        case respRate = "resp_rate"
        case avgHr = "avg_hr"
        case maxHr = "max_hr"
        case minHr = "min_hr"
        // Energy / activity
        case energyKcal = "energy_kcal"
        case totalKcal = "total_kcal"
        case steps
        case distanceM = "distance_m"
        case intensityMin = "intensity_min"
        case standCount = "stand_count"
        case strengthMin = "strength_min"
        case vitality
        case vo2max
        // Sleep (durations + the export's own performance/efficiency figures)
        case sleepTotalMin = "sleep_total_min"
        case inBedMin = "in_bed_min"
        case sleepDeepMin = "sleep_deep_min"
        case sleepRemMin = "sleep_rem_min"
        case sleepLightMin = "sleep_light_min"
        case awakeMin = "awake_min"
        case sleepEfficiency = "sleep_efficiency"
        case sleepPerformance = "sleep_performance"
        case sleepConsistency = "sleep_consistency"
        case sleepNeedMin = "sleep_need_min"
        case sleepDebtMin = "sleep_debt_min"
        case hoursVsNeededPct = "hours_vs_needed_pct"
        /// A band's own sleep score persisted under its plain key (Mi Fitness); distinct from the
        /// `ref_sleep_score` REFERENCE key that Oura/Fitbit/Garmin exports carry. Both spaces coexist.
        case sleepScore = "sleep_score"
    }

    /// A measured metric key from the closed vocabulary. The only "direct" constructor, and it cannot
    /// name anything outside `Measured`.
    public init(_ measured: Measured) {
        self.rawValue = measured.rawValue
    }

    // MARK: - Reference (a brand's own score, browse-only)

    /// The `ref_` namespace every Reference metric lives under. A key in this namespace is a brand's own
    /// score kept for display only - it is never read back as an input to NOOP's own scores.
    public static let referencePrefix = "ref_"

    /// A Reference metric key. `name` is the bare score name (e.g. `"readiness_score"`); the result is
    /// ALWAYS `ref_`-prefixed, so a reference metric can never be confused with a measured one. Passing a
    /// name that already carries the prefix is idempotent (it is not doubled), so both `"readiness_score"`
    /// and `"ref_readiness_score"` yield `ref_readiness_score`.
    public init(reference name: String) {
        let bare = name.hasPrefix(Self.referencePrefix)
            ? String(name.dropFirst(Self.referencePrefix.count))
            : name
        self.rawValue = Self.referencePrefix + bare
    }

    /// True when this key is a Reference metric (lives in the `ref_` namespace).
    public var isReference: Bool { rawValue.hasPrefix(Self.referencePrefix) }

    // MARK: - Derived (committer-internal enrichment output)

    /// The metrics NOOP derives itself from imported raw values, in the committer's source-agnostic
    /// enrichment. One case per derived key; the `rawValue`s match the strings the pre-refactor WHOOP
    /// importer wrote so the WHOOP golden is unchanged when Phase 3 moves the math into the committer.
    public enum Derived: String, CaseIterable, Sendable {
        /// Daily stress proxy from resting HR (up) + HRV (down) vs the personal baseline.
        case stressProxy = "stress"
        // HR-zone minutes folded from the day's workouts.
        case hrZone1Min = "hr_zone1_min"
        case hrZone2Min = "hr_zone2_min"
        case hrZone3Min = "hr_zone3_min"
        case hrZone4Min = "hr_zone4_min"
        case hrZone5Min = "hr_zone5_min"
        case hrZones13Min = "hr_zones13_min"
        case hrZones45Min = "hr_zones45_min"
        case hrZonesAllMin = "hr_zones_all_min"
        // Restorative sleep (deep + REM).
        case restorativeMin = "restorative_min"
        case restorativePct = "restorative_pct"
    }

    /// A derived metric key. Deliberately NOT public: only the committer's enrichment (same module) may
    /// mint a derived key, so a derived series can never be forged by an importer or the app layer.
    init(derived: Derived) {
        self.rawValue = derived.rawValue
    }

    /// Every derived key's raw string. The committer exposes this as its `derivedKeySet` (Phase 3) so
    /// consumers can exclude derived series from cross-source consensus views without a key rename.
    public static let derivedRawValues: Set<String> = Set(Derived.allCases.map(\.rawValue))

    /// True when this key names a Derived metric (NOOP computed it; it is not a raw imported value).
    public var isDerived: Bool { Self.derivedRawValues.contains(rawValue) }
}
