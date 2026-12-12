import XCTest
@testable import Picnic

/// The offline-probe diagnostic's reason mapping must keep the old Bool answer
/// (image && !degraded && !inCloud) and the tally must split seeded/unseeded.
final class ProbeReasonTests: XCTestCase {
    func testClassifyMatchesOldBoolAndNamesTheReason() {
        XCTAssertEqual(ProbeReason.classify(hasImage: true, degraded: false, inCloud: false), .ok)
        XCTAssertEqual(ProbeReason.classify(hasImage: false, degraded: false, inCloud: false), .nilImage)
        XCTAssertEqual(ProbeReason.classify(hasImage: true, degraded: true, inCloud: false), .degraded)
        XCTAssertEqual(ProbeReason.classify(hasImage: true, degraded: false, inCloud: true), .inCloudWithImage)
        XCTAssertEqual(ProbeReason.classify(hasImage: false, degraded: false, inCloud: true), .inCloudNoImage)
        for hasImage in [true, false] { for degraded in [true, false] { for inCloud in [true, false] {
            XCTAssertEqual(ProbeReason.classify(hasImage: hasImage, degraded: degraded, inCloud: inCloud).isAvailable,
                           hasImage && !degraded && !inCloud)
        } } }
        XCTAssertTrue(ProbeReason.warm.isAvailable)
    }

    func testTallySplitsSeededAndCapsErrors() {
        var t = ProbeTally()
        t.record(ProbeResult(reason: .ok, error: nil), seeded: true)
        t.record(ProbeResult(reason: .inCloudWithImage, error: nil), seeded: true)
        t.record(ProbeResult(reason: .inCloudWithImage, error: nil), seeded: false)
        for i in 0..<8 { t.record(ProbeResult(reason: .nilImage, error: "e\(i)"), seeded: false) }
        XCTAssertEqual(t.seeded, ["ok": 1, "inCloudWithImage": 1])
        XCTAssertEqual(t.unseeded["inCloudWithImage"], 1)
        XCTAssertEqual(t.unseeded["nilImage"], 8)
        XCTAssertEqual(t.total, 11)
        XCTAssertEqual(t.sampleErrors.count, ProbeTally.maxSampleErrors)
    }
}
