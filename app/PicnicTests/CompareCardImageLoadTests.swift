import XCTest
import UIKit
@testable import Picnic

/// Compare pages used to show PhotoKit's tiny degraded stand-in stretched to
/// full screen while the deck showed the same photo sharp from WarmThumbCache.
final class CompareCardImageLoadTests: XCTestCase {
    private func img(_ w: CGFloat, _ h: CGFloat) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: {
            let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f
        }()).image { _ in }
    }

    func testWarmCopyIsShownAndADegradedStandInNeverReplacesIt() {
        let warm = img(1179, 1572)
        var load = CompareCardImageLoad()
        load.begin(warmCopy: warm)
        XCTAssertTrue(load.image === warm, "the warm screen-width copy must be what Compare shows first")
        XCTAssertTrue(load.state.hasScreenCopy, "with a warm copy PhotoKit is asked for local data only")
        XCTAssertEqual(load.state.quality, .full, "a warm copy counts as seen for the delete gate")
        load.apply(DeckImageUpdate(image: img(60, 80), isDegraded: true, isInCloud: false))
        XCTAssertTrue(load.image === warm, "the 60px degraded stand-in must not overwrite the sharp warm copy")
        XCTAssertFalse(load.state.showsDownloading)
    }

    func testWithoutWarmCopyTheStandInShowsAsDownloadingThenTheFullImageWins() {
        var load = CompareCardImageLoad()
        load.begin(warmCopy: nil)
        let standIn = img(60, 80)
        load.apply(DeckImageUpdate(image: standIn, isDegraded: true, isInCloud: false))
        XCTAssertTrue(load.image === standIn)
        XCTAssertTrue(load.state.showsDownloading, "a blurry stand-in must show the downloading spinner")
        let full = img(1179, 1572)
        load.apply(DeckImageUpdate(image: full, isDegraded: false, isInCloud: false))
        XCTAssertTrue(load.image === full)
        XCTAssertFalse(load.state.showsDownloading)
    }
}
