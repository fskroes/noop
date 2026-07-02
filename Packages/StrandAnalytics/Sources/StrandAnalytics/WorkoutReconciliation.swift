import Foundation
import WhoopStore

// MARK: - WorkoutReconciliation (Garmin × WHOOP, same bout)
//
// When a session is recorded by BOTH a WHOOP strap (live, rich — strain + zones + HR trace) and a
// Garmin watch (imported via Apple Health — HR avg/max + energy + distance), the user asked to see the
// two views of that one bout side by side: "Garmin saw X, WHOOP scored Y effort." The cross-source
// dedup (`WorkoutSource.dedupCrossSource`) deliberately COLLAPSES that pair in the workout list (keeps
// the richer WHOOP row), so this comparison must be fed the pre-dedup pair — the Repository pairs the
// rows (via `WorkoutSource.sameActivity`, which lives in the app target) and hands each pair here.
//
// Pure + deterministic: no I/O, no averaging of the two sources into one number (we never fabricate a
// merged value — both views are shown, with an honest agreement label on the one metric they share,
// average HR). Reuses the fusion vocabulary (`AgreementState`, the heart-rate tolerance) so the label
// matches the rest of the app.
public enum WorkoutReconciliation {

    /// One bout seen by both sources. WHOOP's effort (strain) has no Garmin counterpart, and Garmin's
    /// energy/distance have no WHOOP counterpart — those are shown as each source's unique contribution.
    /// Average heart rate is the one metric both measure, so it carries the delta + agreement label.
    public struct Comparison: Equatable, Sendable {
        public let sport: String
        public let startTs: Int
        public let durationS: Double?

        /// WHOOP's view of the session.
        public let whoopStrain: Double?
        public let whoopAvgHr: Int?
        public let whoopMaxHr: Int?

        /// Garmin's view of the session.
        public let garminAvgHr: Int?
        public let garminMaxHr: Int?
        public let garminEnergyKcal: Double?
        public let garminDistanceM: Double?

        /// |WHOOP avg HR − Garmin avg HR|, when both present (the shared, comparable metric).
        public let avgHrDelta: Int?
        /// Agreement on average HR across the two sources (`.single` if only one reported it).
        public let agreement: AgreementState

        public init(sport: String, startTs: Int, durationS: Double?,
                    whoopStrain: Double?, whoopAvgHr: Int?, whoopMaxHr: Int?,
                    garminAvgHr: Int?, garminMaxHr: Int?,
                    garminEnergyKcal: Double?, garminDistanceM: Double?,
                    avgHrDelta: Int?, agreement: AgreementState) {
            self.sport = sport; self.startTs = startTs; self.durationS = durationS
            self.whoopStrain = whoopStrain; self.whoopAvgHr = whoopAvgHr; self.whoopMaxHr = whoopMaxHr
            self.garminAvgHr = garminAvgHr; self.garminMaxHr = garminMaxHr
            self.garminEnergyKcal = garminEnergyKcal; self.garminDistanceM = garminDistanceM
            self.avgHrDelta = avgHrDelta; self.agreement = agreement
        }
    }

    /// Build the comparison for one already-paired bout (the caller pairs WHOOP↔Garmin rows; see the
    /// type doc for why the pairing is NOT done here). The WHOOP row supplies effort/strain + its HR;
    /// the Garmin row supplies its HR + energy + distance. Honest agreement on the shared metric (avg
    /// HR) via the heart-rate tolerance.
    public static func compare(whoop: WorkoutRow, garmin: WorkoutRow) -> Comparison {
        let avgHrDelta: Int? = (whoop.avgHr != nil && garmin.avgHr != nil)
            ? abs(whoop.avgHr! - garmin.avgHr!) : nil

        let agreement = avgHrAgreement(whoopAvgHr: whoop.avgHr, garminAvgHr: garmin.avgHr)

        return Comparison(
            sport: whoop.sport,
            startTs: whoop.startTs,
            durationS: whoop.durationS ?? garmin.durationS,
            whoopStrain: whoop.strain,
            whoopAvgHr: whoop.avgHr,
            whoopMaxHr: whoop.maxHr,
            garminAvgHr: garmin.avgHr,
            garminMaxHr: garmin.maxHr,
            garminEnergyKcal: garmin.energyKcal,
            garminDistanceM: garmin.distanceM,
            avgHrDelta: avgHrDelta,
            agreement: agreement)
    }

    /// Classify how the two sources' average HR agree, using the shared heart-rate tolerance band.
    /// `.single` when only one side reported it (nothing to cross-check). Reuses `FusionResolver.classify`
    /// so the thresholds are byte-identical to the dashboard's agreement chip.
    static func avgHrAgreement(whoopAvgHr: Int?, garminAvgHr: Int?) -> AgreementState {
        guard let w = whoopAvgHr, let g = garminAvgHr else { return .single }
        let contributors = [
            ContributingSource(source: .whoopImport, value: Double(w), tier: 0,
                               sourcePriority: MetricArbitrationPolicy.sourcePriority(.whoopImport), reason: ""),
            ContributingSource(source: .garmin, value: Double(g), tier: 0,
                               sourcePriority: MetricArbitrationPolicy.sourcePriority(.garmin), reason: ""),
        ]
        return FusionResolver.classify(metric: .heartRate, winningValue: Double(w), contributors: contributors)
    }
}
