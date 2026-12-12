import XCTest
@testable import Picnic

/// The keeper diagnostic's outcome classification and tally.
final class KeeperTallyTests: XCTestCase {
    func testClassifyPrecedence() {
        XCTAssertEqual(DownloadOutcome.classify(hasImage: true, degraded: false, cancelled: false), .ok)
        XCTAssertEqual(DownloadOutcome.classify(hasImage: false, degraded: false, cancelled: false), .nilImage)
        XCTAssertEqual(DownloadOutcome.classify(hasImage: true, degraded: true, cancelled: false), .degraded)
        XCTAssertEqual(DownloadOutcome.classify(hasImage: false, degraded: false, cancelled: true), .cancelled)
    }

    func testTallyCountsStatsAndCompact() {
        var t = KeeperTally()
        for ms in [30.0, 10, 20] { t.record(DownloadOutcome(kind: .nilImage, inCloud: true, error: "D 1: x", elapsedMs: ms)) }
        t.record(DownloadOutcome(kind: .ok, inCloud: false, error: nil, elapsedMs: 40))
        var all = KeeperTally()
        all.merge(t)
        XCTAssertEqual(all.requests, 4)
        XCTAssertEqual(all.counts["nilImage"], 3)
        XCTAssertEqual(all.inCloudCount, 3)
        XCTAssertEqual(all.sampleErrors, ["D 1: x"])
        XCTAssertEqual(all.minMs, 10)
        XCTAssertEqual(all.maxMs, 40)
        XCTAssertEqual(all.medianMs, 30)
        XCTAssertEqual(all.compact, "ok=1 nil=3 cancelled=0 degraded=0 cloud=3 err=D 1: x")
    }
}
