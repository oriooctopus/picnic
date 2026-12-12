import SwiftUI
import Photos

struct FilmstripView: View {
    let items: [DeckItem]
    let currentIndex: Int
    let pendingDeleteIDs: Set<String>
    let isKept: (DeckItem) -> Bool
    let onSelect: (Int) -> Void

    /// What the strip's scroll position has to follow: WHICH photo is
    /// current, and HOW MANY cells the strip is made of. Both halves matter
    /// and neither implies the other — see the `.onChange(of: scrollAnchor)`
    /// below.
    ///
    /// `assetID` is nil when `currentIndex` is out of range (e.g. the deck
    /// just emptied).
    private struct ScrollAnchor: Equatable {
        let assetID: String?
        let count: Int
    }

    private var scrollAnchor: ScrollAnchor {
        ScrollAnchor(
            assetID: items.indices.contains(currentIndex) ? items[currentIndex].id : nil,
            count: items.count
        )
    }

    /// Set when the user drags the strip by hand, cleared on the next
    /// navigation. While set, a count-only change (a remote album's
    /// background downloads growing the loaded-only list every few seconds)
    /// leaves the strip where the user scrolled it instead of yanking it
    /// back to the current photo.
    @State private var userBrowsed = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                // Lazy, not a plain HStack: a plain one builds a thumbnail view
                // for every asset in the month the moment the deck opens, and
                // fires every thumbnail fetch at once. On a real month of a few
                // hundred photos that alone made swiping stutter.
                LazyHStack(spacing: 6) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        FilmstripThumbnail(
                            item: item,
                            isCurrent: index == currentIndex,
                            isPendingDelete: pendingDeleteIDs.contains(item.id),
                            isKept: isKept(item),
                            onTap: { onSelect(index) }
                        )
                        // NOT .id(index): SwiftUI already keys each cell's
                        // *identity* on localIdentifier via the ForEach
                        // above (that's what lets FilmstripThumbnail own a
                        // stable @State image — see its doc comment below).
                        // .id(index) used to override that identity back to
                        // raw array position, so removing any item (e.g. a
                        // hideSorted-triggered filter) shifted every later
                        // cell's index, and SwiftUI read that as "this is a
                        // brand new view" for every shifted cell — tearing
                        // it down and rebuilding it with `image` reset to
                        // nil. That's what read as blank gray thumbnails
                        // until each cell's `.task` re-fetched. Scroll-to-
                        // current below now looks up the id by asset
                        // identifier instead, so nothing needs the index
                        // as an id anymore.
                        .id(item.id)
                        .accessibilityIdentifier("filmstrip.thumb.\(index)")
                    }
                }
                .padding(.horizontal, 12)
                // When the strip's content is narrower than the available
                // width (few thumbnails, or scrolled to the very start/end),
                // a horizontal ScrollView leaves it flush against the
                // leading edge by default (defect C4). Growing this wrapper
                // to fill the ScrollView's width and centering the HStack
                // within it fixes that for the narrow case while leaving
                // normal leading-aligned scroll behavior intact once the
                // content overflows.
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .frame(height: 36)
            .onUserScroll { userBrowsed = true }
            .onAppear {
                // Without this, the strip sits at its natural leading-edge
                // scroll position (current thumbnail flush left, half cut
                // off by the frame) until currentIndex first changes — the
                // .onChange below never fires on initial load since nothing
                // has changed yet. Scrolls by asset identifier, matching the
                // .id() each cell now carries above — currentIndex is only
                // used to look up which asset that is.
                if items.indices.contains(currentIndex) {
                    proxy.scrollTo(items[currentIndex].id, anchor: .center)
                }
            }
            // Keyed on the current asset's IDENTITY, not its numeric index,
            // AND on the strip's length. Each half fixes a distinct way the
            // scroll offset used to be left stranded:
            //
            // IDENTITY (device-only bug; see DeckView.loadCurrentImage's doc
            // comment for the sibling half of this same report): under
            // hideSorted, the swiped asset is removed from `assets` and the
            // NEXT asset slides into the same numeric slot, so `currentIndex`
            // itself often never changes value across an entire sorting
            // session — an `.onChange(of: currentIndex)` then never fires at
            // all, and `proxy.scrollTo` never runs again after the very first
            // `.onAppear` scroll. Meanwhile every cell after the removed one
            // shifts one slot left (still keyed by asset id — see the
            // ForEach's own doc comment above) while the scroll offset stays
            // put, so the current-cell border visibly walks toward the
            // leading edge, one cell per swipe, for the rest of the session.
            //
            // COUNT: the exact mirror image, and the owner's "unhiding sends
            // the bar back to the beginning" report. Toggling hideSorted OFF
            // deliberately keeps the deck on the same photo
            // (DeckViewModel.reanchorCurrentIndex), so `assetID` alone does
            // NOT change — while every previously-filtered sorted photo is
            // re-inserted around it, most of them BEFORE it. The identity
            // half stays silent, the stale content offset survives, and
            // because the list grew ahead of the current cell that offset now
            // points near the strip's start instead of at the current photo.
            // `count` changes on any such re-composition, so this fires and
            // re-centers.
            //
            // Animated only when the current photo actually changed (a
            // navigation — a swipe or a filmstrip tap, including the
            // hideSorted swipes where the count moves too). A pure
            // re-composition under a stationary photo is a filter toggle:
            // there the strip should just already be where it belongs, so it
            // re-centers without animating rather than visibly sliding.
            .onChange(of: scrollAnchor) { oldValue, newValue in
                guard let assetID = newValue.assetID else { return }
                if oldValue.assetID != newValue.assetID {
                    userBrowsed = false
                    withAnimation { proxy.scrollTo(assetID, anchor: .center) }
                } else if !userBrowsed {
                    proxy.scrollTo(assetID, anchor: .center)
                }
            }
        }
    }
}

private extension View {
    /// Fires when the user starts dragging this scroll view. iOS 17 has no
    /// scroll-phase API, so there the strip keeps its old always-re-center
    /// behavior.
    @ViewBuilder
    func onUserScroll(_ action: @escaping () -> Void) -> some View {
        if #available(iOS 18.0, *) {
            onScrollPhaseChange { _, phase in
                if phase == .interacting { action() }
            }
        } else {
            self
        }
    }
}

/// One filmstrip cell, owning its own loaded image. Previously every cell wrote
/// into a single dictionary held by FilmstripView, so each finished fetch
/// invalidated the strip and rebuilt every other cell — N loads costing N
/// rebuilds of N views. Keeping the image here means a finished load repaints
/// only the cell it belongs to.
private struct FilmstripThumbnail: View {
    let item: DeckItem
    let isCurrent: Bool
    let isPendingDelete: Bool
    let isKept: Bool
    let onTap: () -> Void

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(white: 0.15))
            if let image {
                // `.aspectRatio(contentMode: .fill)` deliberately reports an
                // ideal LAYOUT size bigger than its proposed size when the
                // source aspect ratio doesn't match (that's how "fill" then
                // relies on an ancestor clip to work at all) — for the
                // 900x500 landscape source that's 65.33x36, not 24x36. The
                // outer ZStack's `.frame(24,36).clipShape(...)` already
                // clips what's RENDERED, but accessibility's merged-element
                // geometry (`.accessibilityElement(children: .ignore)`
                // below) is the union of descendants' own reported layout
                // frames, which isn't affected by an ancestor's clip. Giving
                // the Image its own `.frame(24,36).clipped()` makes ITS
                // reported frame 24x36 too, so the union — and therefore
                // XCUITest's read of the cell — matches what's on screen.
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 24, height: 36)
                    .clipped()
            }
            if item.isVideo {
                Image(systemName: "play.fill")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.8), radius: 1.5)
                    .padding(3)
                    .frame(width: 24, height: 36, alignment: .bottomLeading)
            }
            if isPendingDelete {
                RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.35))
                Image(systemName: "xmark").font(.caption.bold()).foregroundStyle(.white)
            } else if isKept {
                RoundedRectangle(cornerRadius: 8).fill(Color.green.opacity(0.35))
                Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white)
            }
        }
        // Matches the reference app: every thumbnail is the same size —
        // unlike the old 40pt/48pt jump, nothing enlarges on selection here,
        // only the stroke below marks which one is current.
        .frame(width: 24, height: 36)
        // Clip AFTER the frame, on the ZStack itself — not on the Image
        // while it's still unconstrained. An aspect-fill landscape source
        // lays out wider than this 24pt frame; clipping the Image alone
        // clips its own oversized bounds, not the 24x36 box, so the
        // overflow bled into neighbouring thumbnails in the filmstrip.
        // Clipping the already-framed ZStack trims whatever overflows it,
        // for any source aspect ratio.
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            // .strokeBorder draws entirely inside the shape's bounds (unlike
            // .stroke, which centres the line ON the edge and bleeds half its
            // width outside the frame) — a 2pt .stroke was eating 1pt of the
            // gap to each neighbour on every side, which is what read as the
            // thumbnails overlapping.
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(isCurrent ? Color.white : .clear, lineWidth: 2)
        )
        // Without this, SwiftUI's automatic accessibility synthesis attaches
        // the .accessibilityIdentifier applied at the call site to an
        // auto-generated element inside this view's tree (the Image), whose
        // layout frame is its pre-clip, aspect-filled size — not this ZStack's
        // clipped 24x36 frame. Making the ZStack a single opaque accessibility
        // element means XCUITest reads its own (post-clip) frame instead.
        .accessibilityElement(children: .ignore)
        // Exposes badge state for UI tests without touching geometry: this
        // repo's own precedent (check_filmstrip_overlap.py's doc comment)
        // is that XCUITest's reported AX *frames* stop tracking real
        // rendered geometry, so a test can never trust "is the red X badge
        // actually drawn" from a frame read. accessibilityValue carries no
        // geometry at all — it's a plain string the cell reports on demand —
        // so it's safe to assert on for "is this cell pending/kept/plain"
        // the same way `pendingBadge.label` already is for the numeric
        // count above it.
        .accessibilityValue(isPendingDelete ? "pending" : (isKept ? "kept" : "unsorted"))
        .onTapGesture { onTap() }
        .task {
            if image == nil {
                switch item {
                case .local(let asset):
                    // Local cached thumbnail first, then the network-allowed
                    // one. `thumbnail` is highQualityFormat: one callback, only
                    // after any iCloud fetch. On a cold app open that request
                    // queues behind DeckPrefetcher's iCloud downloads and the
                    // month warm-up, so with it alone every cell stayed gray
                    // for a long time (owner's report, Dec 2026). PhotoKit
                    // keeps a small local thumbnail for every asset, so the
                    // local-only request answers at once.
                    let size = CGSize(width: 72, height: 72)
                    if let local = await ThumbnailLoader.localThumbnail(for: asset, targetSize: size) {
                        image = local
                    }
                    if let full = await ThumbnailLoader.thumbnail(for: asset, targetSize: size) {
                        image = full
                    }
                case .remote(let remote):
                    // Retries until it loads: one failed fetch (a timeout on
                    // a weak connection) used to leave the cell gray for good.
                    // The task is cancelled when the cell scrolls away, which
                    // ends the loop. Errors for the current card are surfaced
                    // by DeckView, so none are shown here.
                    // The display JPEG on disk first (RemoteAlbumKeeper and the deck
                    // prefetch put it there): a 72px thumbnail from it needs no
                    // network, so cells are not gray after a reopen while the 60-entry
                    // in-memory thumbnail cache is cold. Decoded off the main thread.
                    if let displayURL = remote.displayURL {
                        image = await Task.detached(priority: .userInitiated) {
                            RemoteDisplayCache.thumbnail(for: displayURL, maxPixel: 72)
                        }.value
                    }
                    while image == nil, !Task.isCancelled {
                        if let loaded = try? await ThumbnailLoader.remoteImage(url: remote.thumbnailURL) {
                            image = loaded
                        } else {
                            try? await Task.sleep(for: .seconds(3))
                        }
                    }
                }
            }
        }
    }
}
