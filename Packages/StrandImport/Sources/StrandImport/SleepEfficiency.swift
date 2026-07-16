import Foundation

// SleepEfficiency.swift - the shared sleep-efficiency fallbacks used when a wearable export gives no
// efficiency figure of its own (#3, Phase 2). Both the Oura/Fitbit/Garmin producer and the Mi Fitness
// producer carried a byte-identical copy of these two helpers; consolidating them here is the same
// anti-copy-paste tidy the import refactor is about. No em-dashes.
enum SleepEfficiency {

    /// Asleep fraction of in-bed time, from the daily stage minutes (when the export gave no efficiency).
    static func fromDailyMinutes(total: Double?, awake: Double?) -> Double? {
        guard let total, total > 0 else { return nil }
        let awake = awake ?? 0
        let inBed = total + awake
        return inBed > 0 ? min(100, total / inBed * 100) : nil
    }

    /// Asleep fraction from the hypnogram segments (non-wake / in-bed span).
    static func fromSegments(_ segs: [[String: Any]], start: Int, end: Int) -> Double? {
        guard end > start, !segs.isEmpty else { return nil }
        var asleep = 0
        for seg in segs {
            guard let s = seg["start"] as? Int, let e = seg["end"] as? Int,
                  let stage = seg["stage"] as? String, stage != "wake" else { continue }
            asleep += max(0, e - s)
        }
        return min(100, Double(asleep) / Double(end - start) * 100)
    }
}
