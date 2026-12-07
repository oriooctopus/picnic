import XCTest
import UIKit
import Photos
@testable import Picnic

/// The deck's delete gate end to end below the view layer: PhotoKit callbacks
/// fold into DeckCardImageState (which DeckView hands to the card), the card
/// refuses a delete swipe and explains why. Each assertion message names the
/// regression it guards.
@MainActor
final class DeckGateWiringTests: XCTestCase {
    private func update(image: Bool, degraded: Bool, inCloud: Bool) -> DeckImageUpdate {
        DeckImageUpdate(image: image ? UIImage() : nil, isDegraded: degraded, isInCloud: inCloud)
    }

    // MARK: DeckCardImageState (what DeckView passes to the card)

    func testNoPixelsFromAnICloudPhotoBlocksDeleteWithoutBadge() {
        var s = DeckCardImageState()
        s.begin(prefetched: false)
        XCTAssertFalse(s.deleteBlocked, "a card still loading must not be locked")
        s.apply(update(image: false, degraded: false, inCloud: true))
        XCTAssertTrue(s.deleteBlocked, "final result with no pixels must block the delete swipe")
        XCTAssertFalse(s.showsICloudBadge, "the badge is only for a card showing a low-res stand-in")
    }

    func testLowResThenFailedDownloadKeepsPartialQualityBadgeAndAllowsDelete() {
        var s = DeckCardImageState()
        s.begin(prefetched: false)
        s.apply(update(image: true, degraded: true, inCloud: true))
        XCTAssertTrue(s.showsDownloading, "while the full image is still coming, the card says it is downloading")
        XCTAssertFalse(s.showsICloudBadge, "the in-iCloud badge waits until the download has actually failed")
        // iCloud download fails: PhotoKit's final callback has no image.
        s.apply(update(image: false, degraded: false, inCloud: true))
        XCTAssertEqual(s.quality, .partial, "a failed download after a low-res image must keep .partial (the fold)")
        XCTAssertFalse(s.deleteBlocked, "the user can see the low-res photo, so delete stays allowed")
        XCTAssertTrue(s.showsICloudBadge, "badge stays while the low-res stand-in is what is shown")
        XCTAssertFalse(s.showsDownloading, "a finished (failed) request is no longer downloading")
    }

    func testPrefetchedStandInShowsDownloadingUntilTheFullImageArrives() {
        var s = DeckCardImageState()
        s.begin(prefetched: true)
        XCTAssertTrue(s.showsDownloading, "a promoted prefetch is low-res until PhotoKit's final image")
        // PhotoKit's degraded callback during a live download has isInCloud false.
        s.apply(update(image: true, degraded: true, inCloud: false))
        XCTAssertTrue(s.showsDownloading, "a degraded callback is not the end of the download")
        s.apply(update(image: true, degraded: false, inCloud: false))
        XCTAssertFalse(s.showsDownloading, "the full image ends the downloading state")
    }

    func testFullImageClearsBadgeAndPrefetchedCardStartsPartial() {
        var s = DeckCardImageState()
        s.begin(prefetched: true)
        XCTAssertEqual(s.quality, .partial, "a prefetched stand-in is pixels on screen")
        s.apply(update(image: true, degraded: false, inCloud: false))
        XCTAssertEqual(s.quality, .full)
        XCTAssertFalse(s.showsICloudBadge)
        XCTAssertFalse(s.deleteBlocked)
    }

    func testVideoCardIsNeverDeleteBlocked() {
        var s = DeckCardImageState()
        s.begin(prefetched: false)
        s.markVideo()
        XCTAssertFalse(s.deleteBlocked)
    }

    func testBeginResetsPreviousCardsState() {
        var s = DeckCardImageState()
        s.apply(update(image: false, degraded: false, inCloud: true))
        XCTAssertTrue(s.deleteBlocked)
        s.begin(prefetched: false)
        XCTAssertFalse(s.deleteBlocked, "the next card must not inherit the previous card's block")
        XCTAssertFalse(s.showsICloudBadge)
    }

    // MARK: The card

    private func card(deleteBlocked: Bool, badge: Bool = false) -> PicnicSwipeCard {
        let card = PicnicSwipeCard(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        card.configure(
            image: nil, isLivePhoto: false, compareCount: nil, videoPlayer: nil,
            showsICloudBadge: badge, deleteBlocked: deleteBlocked
        )
        return card
    }

    func testBlockedCardDoesNotAllowLeftSwipeButKeepsKeep() {
        XCTAssertFalse(card(deleteBlocked: true).allowsDeleteSwipe, "a delete-blocked card must not list .left")
        XCTAssertTrue(card(deleteBlocked: false).allowsDeleteSwipe, "an ordinary card must still list .left")
        XCTAssertFalse(PicnicSwipeCard.allowsDeleteSwipe(deleteBlocked: true))
        XCTAssertTrue(PicnicSwipeCard.allowsDeleteSwipe(deleteBlocked: false))
    }

    func testPinchZoomKeepsAnchorUnderFingersAndClamps() {
        let center = CGPoint(x: 150, y: 200)
        let anchor = CGPoint(x: 60, y: 90)
        let location = CGPoint(x: 100, y: 120)
        let t = PicnicSwipeCard.zoomTransform(scale: 3, anchor: anchor, location: location, center: center)
        // UIKit applies a view transform about its center.
        let mapped = CGPoint(x: anchor.x - center.x, y: anchor.y - center.y).applying(t)
        XCTAssertEqual(mapped.x + center.x, location.x, accuracy: 0.001, "the pinched photo point must stay under the fingers")
        XCTAssertEqual(mapped.y + center.y, location.y, accuracy: 0.001)
        XCTAssertEqual(t.a, 3, accuracy: 0.001)
        XCTAssertEqual(PicnicSwipeCard.zoomTransform(scale: 0.3, anchor: anchor, location: anchor, center: center), .identity,
                       "pinching in past 1x must not shrink the photo")
        XCTAssertEqual(PicnicSwipeCard.zoomTransform(scale: 50, anchor: center, location: center, center: center).a,
                       PicnicSwipeCard.maxZoom, accuracy: 0.001)
    }

    func testCardHasPinchAndOneFingerSwipe() {
        let c = card(deleteBlocked: false)
        XCTAssertTrue(c.hasPinchZoom, "the card must carry the pinch-zoom recognizer")
        XCTAssertEqual(c.swipePanMaxTouches, 1, "two-finger pinch must not drag (and possibly sort) the card")
        XCTAssertFalse(c.isZoomed)
    }

    func testCardShowsBadgeOnlyWhenTold() {
        XCTAssertTrue(card(deleteBlocked: false, badge: true).isICloudBadgeVisible, "showsICloudBadge: true must show the badge")
        XCTAssertFalse(card(deleteBlocked: false, badge: false).isICloudBadgeVisible)
    }

    private func toastCount(blocked: Bool, translation: CGSize, velocity: CGPoint) -> Int {
        let c = card(deleteBlocked: blocked)
        var toasts = 0
        c.onBlockedDelete = { toasts += 1 }
        c.recordDragForTest(translation)
        c.handleCancelledDrag(velocity: velocity)
        return toasts
    }

    func testLongLeftDragOnBlockedCardExplains() {
        XCTAssertEqual(toastCount(blocked: true, translation: CGSize(width: -200, height: 0), velocity: .zero), 1)
    }

    func testShortFastFlickOnBlockedCardExplains() {
        // -60pt is well under the commit threshold but a flick that short commits on a normal card.
        XCTAssertEqual(
            toastCount(blocked: true, translation: CGSize(width: -60, height: 0), velocity: CGPoint(x: -900, y: 0)), 1,
            "a short fast flick on a blocked card must show the toast, not cancel silently"
        )
        XCTAssertEqual(
            toastCount(blocked: true, translation: CGSize(width: -60, height: 0), velocity: .zero), 1,
            "a short slow drag past the attempt travel also counts as an attempt"
        )
    }

    func testNonDeleteGesturesOnBlockedCardStaySilent() {
        XCTAssertEqual(toastCount(blocked: true, translation: CGSize(width: -5, height: 0), velocity: .zero), 0, "a twitch is not an attempt")
        XCTAssertEqual(toastCount(blocked: true, translation: CGSize(width: 80, height: 0), velocity: CGPoint(x: 900, y: 0)), 0, "a rightward drag is keep, not delete")
        XCTAssertEqual(toastCount(blocked: true, translation: CGSize(width: -20, height: -300), velocity: CGPoint(x: 0, y: -900)), 0, "a vertical drag is not a delete attempt")
    }

    func testUnblockedCardNeverShowsTheToast() {
        XCTAssertEqual(toastCount(blocked: false, translation: CGSize(width: -200, height: 0), velocity: CGPoint(x: -900, y: 0)), 0)
    }

    /// A card showing its screen-width warm copy is the loaded card: the
    /// loaded-only filter counted it as on the phone, so it must never say
    /// "Downloading", whatever PhotoKit's local-only request answers after.
    func testScreenCopyCardIsLoadedAndNeverShowsDownloading() {
        var s = DeckCardImageState()
        s.beginWithScreenCopy()
        XCTAssertFalse(s.showsDownloading)
        s.apply(update(image: true, degraded: true, inCloud: false))
        XCTAssertFalse(s.showsDownloading, "a degraded local callback must not turn a warm card into 'Downloading'")
        s.apply(update(image: false, degraded: false, inCloud: true))
        XCTAssertFalse(s.showsICloudBadge, "no original on the phone is fine: the warm copy is the picture")
        XCTAssertFalse(s.deleteBlocked)
        XCTAssertEqual(s.quality, .full)
        s.begin(prefetched: true)
        XCTAssertTrue(s.showsDownloading, "the next card without a warm copy goes back to the normal fold")
    }

    func testScreenCopyCardAsksPhotoKitForLocalDataOnly() {
        XCTAssertFalse(ThumbnailLoader.opportunisticOptions(networkAllowed: false).isNetworkAccessAllowed)
    }

    // MARK: Loader options

    func testDeckLoadsOpportunisticallyWithNetworkAccess() {
        let o = ThumbnailLoader.opportunisticOptions()
        XCTAssertEqual(o.deliveryMode, .opportunistic, "highQualityFormat would leave an offline iCloud card blank instead of low-res")
        XCTAssertTrue(o.isNetworkAccessAllowed, "the full image must be able to follow from iCloud")
        XCTAssertEqual(o.resizeMode, .exact)
    }
}
