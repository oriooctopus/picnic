import XCTest
@testable import Picnic

/// Compare groups follow visual similarity of ADJACENT photos; time is only a
/// 30-minute sanity cap (user, 2026-12-11: 10s gaps were the wrong signal).
final class GroupingServiceTests: XCTestCase {
    private let base = Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 12))!

    private func item(_ id: String, _ offset: TimeInterval) -> (id: String, date: Date) {
        (id: id, date: base.addingTimeInterval(offset))
    }

    /// Distance lookup from a table keyed by "a|b" (earlier|later).
    private func table(_ d: [String: Float]) -> (String, String) -> Float? {
        { a, b in d["\(a)|\(b)"] }
    }

    func testSimilarAdjacentWithinCapGroup() {
        let groups = GroupingService.cluster(items: [item("a", 0), item("b", 120)], distance: table(["a|b": 0.2]))
        XCTAssertEqual(groups, [["a", "b"]])
    }

    func testDissimilarAdjacentWithinTenSecondsDoNotGroup() {
        let groups = GroupingService.cluster(items: [item("a", 0), item("b", 3)], distance: table(["a|b": 1.4]))
        XCTAssertEqual(groups, [])
    }

    func testSimilarButOverCapApartDoNotGroup() {
        let groups = GroupingService.cluster(items: [item("a", 0), item("b", 31 * 60)], distance: table(["a|b": 0.1]))
        XCTAssertEqual(groups, [])
    }

    func testUnknownDistanceDoesNotGroup() {
        let groups = GroupingService.cluster(items: [item("a", 0), item("b", 5)], distance: table([:]))
        XCTAssertEqual(groups, [])
    }

    func testChainOfAdjacentSimilarPairsIsOneGroup() {
        // a~b and b~c, a and c never compared (or far apart): still one group.
        let groups = GroupingService.cluster(
            items: [item("c", 200), item("a", 0), item("b", 100)],
            distance: table(["a|b": 0.3, "b|c": 0.3, "a|c": 1.5]))
        XCTAssertEqual(groups, [["a", "b", "c"]])
    }

    func testDifferentDaySplits() {
        let nextDay = item("b", 24 * 3600)
        let groups = GroupingService.cluster(items: [item("a", 0), nextDay], maxGap: 48 * 3600, distance: table(["a|b": 0.1]))
        XCTAssertEqual(groups, [])
    }

    func testDissimilarPairBreaksAGroupInTwo() {
        let groups = GroupingService.cluster(
            items: [item("a", 0), item("b", 10), item("c", 20), item("d", 30)],
            distance: table(["a|b": 0.1, "b|c": 1.2, "c|d": 0.1]))
        XCTAssertEqual(groups, [["a", "b"], ["c", "d"]])
    }
}
