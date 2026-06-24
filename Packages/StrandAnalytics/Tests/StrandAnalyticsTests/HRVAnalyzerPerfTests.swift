import XCTest
@testable import StrandAnalytics

/// Performance baseline for the analytics core (audit: measurement scaffold).
///
/// Unlike the app-target baselines in StrandTests, this one runs in the EXISTING, already-green
/// package CI (swift-packages.yml) — so there is a perf regression guard in place immediately,
/// before the app test job lands. `HRVAnalyzer.analyze` is a good probe: pure, allocation-heavy
/// (range filter + ectopic rejection + RMSSD/SDNN over the cleaned series), and on the hot path
/// for every recovery computation.
///
/// The input is a fixed deterministic oscillation — no RNG, no clock — so the timing is
/// reproducible across machines and runs.
final class HRVAnalyzerPerfTests: XCTestCase {

    /// ~6 hours of ~1 Hz R-R intervals: a realistic full-night window, which is the size
    /// `analyze` actually sees when scoring a recovery.
    private static func nightRR(count: Int = 21_600) -> [Double] {
        (0..<count).map { (i: Int) -> Double in
            // Smooth respiratory-sinus-style oscillation around 850 ms, plus a slow drift.
            let osc: Double = 25.0 * sin(Double(i) * 0.12)
            let drift: Double = Double(i % 120) * 0.05
            return 850.0 + osc + drift
        }
    }

    func testAnalyzePerformanceBaseline() {
        let rr = Self.nightRR()
        measure {
            _ = HRVAnalyzer.analyze(rawRR: rr)
        }
    }
}
