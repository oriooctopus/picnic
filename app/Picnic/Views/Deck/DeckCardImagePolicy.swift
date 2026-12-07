import Foundation

/// What a photo card is showing and what that allows, as pure values so the
/// decisions are unit-testable without PhotoKit. The deck loads each photo
/// opportunistically (cached low-res first, then the full image), and an
/// iCloud-only photo on a phone without signal may never get past low-res, or
/// get no pixels at all.
enum DeckCardImagePolicy {
    /// ASSUMPTION (flip here): with NO image at all (nothing cached locally and
    /// iCloud unreachable) the card is still swipeable for keep, but a delete
    /// swipe is blocked with a short explanation, because deleting a photo the
    /// user cannot see is a blind destructive action. Set to false to allow
    /// delete swipes on such cards.
    static let blockDeleteWithoutLocalImage = true

    enum Quality: Equatable {
        /// No result from PhotoKit yet. Deletes stay allowed so a card that is
        /// merely slow to load is never locked.
        case loading
        /// PhotoKit finished and had no pixels to show.
        case none
        /// Pixels on screen, but only the cached low-res/degraded version.
        case partial
        case full

        var hasPixels: Bool { self == .partial || self == .full }
    }

    /// Folds one PhotoKit callback into the card's quality. A final nil result
    /// after a low-res image was already shown (the iCloud download failed)
    /// keeps the low-res image on screen, so it stays `.partial`.
    static func next(after current: Quality, hasImage: Bool, isDegraded: Bool) -> Quality {
        if hasImage { return isDegraded ? .partial : .full }
        if isDegraded { return current }
        return current.hasPixels ? current : .none
    }

    /// The small "in iCloud" badge: only while the low-res stand-in is what is
    /// shown and PhotoKit says the real image lives in iCloud.
    static func showsICloudBadge(quality: Quality, isInCloud: Bool) -> Bool {
        quality == .partial && isInCloud
    }

    /// Whether a PhotoKit result should replace the stand-in already on this
    /// card (`shownPixels` = width x height in pixels, 0 when the card has no
    /// picture of its own yet). A final result always wins. A DEGRADED one
    /// replaces only an equal-or-smaller picture: PhotoKit's first opportunistic
    /// callback for an iCloud photo can be far smaller than the warm-cache or
    /// prefetched stand-in, and before this guard it overwrote that sharper
    /// image, leaving the card super low-res until (or, if the iCloud download
    /// failed, forever after) the full image arrived.
    static func replacesShown(newPixels: CGFloat, shownPixels: CGFloat, isDegraded: Bool) -> Bool {
        !isDegraded || newPixels >= shownPixels
    }

    static func deleteBlocked(quality: Quality) -> Bool {
        blockDeleteWithoutLocalImage && quality == .none
    }

    /// Compare's delete gate: only a member with pixels on screen may be cued
    /// for delete (`.loading` is NOT enough here, see CompareResolutionPlan).
    static func compareDeleteAllowed(quality: Quality) -> Bool {
        !blockDeleteWithoutLocalImage || quality.hasPixels
    }

    static let blockedDeleteMessage = "Not downloaded yet. Go online to delete this photo."
}

/// What the current deck card knows about its image: the fold of every PhotoKit
/// callback, and the two things the card derives from it. DeckView owns one and
/// passes `showsICloudBadge` / `deleteBlocked` straight to the card, so the
/// wiring from loader updates to card flags is testable without a view.
struct DeckCardImageState: Equatable {
    private(set) var quality: DeckCardImagePolicy.Quality = .loading
    private(set) var isInCloud = false
    /// PhotoKit's final callback has arrived. Until then a `.partial` card is
    /// mid-download: PhotoKit only sets `isInCloud` once a download FAILS, so
    /// without this a slow iCloud download looked exactly like a permanently
    /// blurry photo, with no badge and no spinner.
    private(set) var isFinal = false
    /// The card is showing its WarmThumbCache copy. That copy is screen-width
    /// (WarmThumbCache.targetSize), i.e. the same sharpness as the full card,
    /// and it is what the loaded-only / offline-only filters count as "on the
    /// phone". So the card is loaded: no "Downloading" badge, no iCloud badge,
    /// and later PhotoKit callbacks cannot demote it. Before this, a warm-only
    /// card began as `.partial` and asked iCloud for the original, so a month
    /// opened under the offline filter showed "Downloading" on its first card
    /// (phone, 2026-12-07).
    private(set) var hasScreenCopy = false

    /// A new card became current. A prefetched stand-in is pixels on screen, but
    /// not the final image.
    mutating func begin(prefetched: Bool) {
        quality = prefetched ? .partial : .loading
        isInCloud = false
        isFinal = false
        hasScreenCopy = false
    }

    /// A new card became current with its screen-width warm copy on screen
    /// (see `hasScreenCopy`).
    mutating func beginWithScreenCopy() {
        quality = .full
        isInCloud = false
        isFinal = true
        hasScreenCopy = true
    }

    /// Video cards have their own load/retry UI and are never delete-blocked.
    mutating func markVideo() { quality = .full; isFinal = true }

    mutating func apply(_ update: DeckImageUpdate) {
        // The warm copy already is the loaded card; a local-only upgrade may
        // still swap sharper pixels in (DeckView), but never changes the flags.
        if hasScreenCopy { return }
        quality = DeckCardImagePolicy.next(after: quality, hasImage: update.image != nil, isDegraded: update.isDegraded)
        isInCloud = update.isInCloud
        // Same rule as ThumbnailLoader.imageUpdates: a degraded image is
        // followed by another callback, anything else ends the request.
        if !(update.isDegraded && update.image != nil) { isFinal = true }
    }

    /// A low-res stand-in is on screen and the full image is still on its way.
    var showsDownloading: Bool { quality == .partial && !isFinal }

    var showsICloudBadge: Bool {
        !showsDownloading && DeckCardImagePolicy.showsICloudBadge(quality: quality, isInCloud: isInCloud)
    }
    var deleteBlocked: Bool { DeckCardImagePolicy.deleteBlocked(quality: quality) }
}
