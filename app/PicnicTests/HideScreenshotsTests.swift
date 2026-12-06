import XCTest
import Photos
@testable import Picnic

final class HideScreenshotsTests: XCTestCase {
    func testScreenshotHiddenOnlyWhenToggleOn() {
        XCTAssertFalse(DeckViewModel.isShown(subtypes: .photoScreenshot, hideScreenshots: true))
        XCTAssertTrue(DeckViewModel.isShown(subtypes: .photoScreenshot, hideScreenshots: false))
    }

    func testNonScreenshotAlwaysShown() {
        XCTAssertTrue(DeckViewModel.isShown(subtypes: [], hideScreenshots: true))
        XCTAssertTrue(DeckViewModel.isShown(subtypes: .photoLive, hideScreenshots: true))
        XCTAssertFalse(DeckViewModel.isShown(subtypes: [.photoLive, .photoScreenshot], hideScreenshots: true))
    }
}
