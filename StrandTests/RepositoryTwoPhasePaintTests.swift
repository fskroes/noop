import XCTest
import Foundation
import WhoopStore
import WhoopProtocol
@testable import Strand

/// Two-phase fast-paint read path (audit P2). `refresh()` paints the recent `fastPaintDays` window
/// first (a fast first paint), then backfills the full history. These guard the two properties a
/// reviewer cares about: the FINAL published state equals a single full load (the fast paint is a
/// latency optimization, never a data change), and the two-phase only runs when the caller asked for
/// a window wider than the fast slice. Driven against an in-memory store via `setStoreForTesting`.
final class RepositoryTwoPhasePaintTests: XCTestCase {

    private static let dev = "my-whoop"

    /// Seed `nDays` of imported daily metrics ending today, with day keys aligned to `refresh()`'s
    /// own `dayString(now - i*86400)` window math so they fall inside the queried ranges.
    @MainActor
    private func seed(_ store: WhoopStore, days nDays: Int) async throws -> Set<String> {
        try await store.upsertDevice(id: Self.dev, mac: nil, name: "WHOOP")
        let now = Date()
        var rows: [DailyMetric] = []
        var keys = Set<String>()
        for i in 0..<nDays {
            let day = Repository.dayString(now.addingTimeInterval(-Double(i) * 86_400))
            guard keys.insert(day).inserted else { continue }   // guard against a DST double-map
            rows.append(DailyMetric(day: day, totalSleepMin: 420, efficiency: 0.9, deepMin: 90,
                remMin: 110, lightMin: 200, disturbances: 3, restingHr: 52, avgHrv: 65,
                recovery: 70, strain: 12, exerciseCount: 1))
        }
        _ = try await store.upsertDailyMetrics(rows, deviceId: Self.dev)
        return keys
    }

    /// A default `refresh()` (two-phase) ends with the FULL history loaded — the backfill restores
    /// everything beyond the fast window, and the final day set is byte-identical to the seed.
    @MainActor
    func testDefaultRefreshBackfillsFullHistory() async throws {
        let store = try await WhoopStore.inMemory()
        let seeded = try await seed(store, days: 200)          // > fastPaintDays (120)
        XCTAssertGreaterThan(seeded.count, Repository.fastPaintDays)

        let repo = Repository(deviceId: Self.dev)
        repo.setStoreForTesting(store)
        await repo.refresh()                                   // default 4000 → fast 120, then full

        XCTAssertTrue(repo.loaded)
        XCTAssertEqual(Set(repo.days.map(\.day)), seeded, "two-phase final state must equal a full load")
        XCTAssertEqual(repo.refreshSeq, 2, "a wide refresh runs two passes: fast paint + backfill")
    }

    /// The fast paint genuinely covers only the recent window: after exactly one pass the recent days
    /// are present and the deep history is not (it arrives on the second pass). Verified by driving the
    /// fast window directly — `refresh(days: fastPaintDays)` collapses to a single pass.
    @MainActor
    func testFastWindowIsSinglePassAndScoped() async throws {
        let store = try await WhoopStore.inMemory()
        let seeded = try await seed(store, days: 200)

        let repo = Repository(deviceId: Self.dev)
        repo.setStoreForTesting(store)
        await repo.refresh(days: Repository.fastPaintDays)     // fast == nDays → no backfill pass

        XCTAssertEqual(repo.refreshSeq, 1, "a window == fastPaintDays runs exactly one pass")
        XCTAssertLessThan(repo.days.count, seeded.count, "the scoped pass must NOT read the deep history")
        XCTAssertGreaterThan(repo.days.count, 0)
        // Everything it did load is within the recent fastPaintDays window.
        XCTAssertLessThanOrEqual(repo.days.count, Repository.fastPaintDays + 1)
    }

    /// A caller asking for a narrow window (smaller than the fast slice) still does a single pass and
    /// reads only that window — the two-phase machinery never over-reads for small requests.
    @MainActor
    func testNarrowRequestStaysSinglePass() async throws {
        let store = try await WhoopStore.inMemory()
        _ = try await seed(store, days: 200)

        let repo = Repository(deviceId: Self.dev)
        repo.setStoreForTesting(store)
        await repo.refresh(days: 30)

        XCTAssertEqual(repo.refreshSeq, 1)
        XCTAssertLessThanOrEqual(repo.days.count, 35)          // ~31 days back, never the full 200
        XCTAssertTrue(repo.loaded)
    }
}
