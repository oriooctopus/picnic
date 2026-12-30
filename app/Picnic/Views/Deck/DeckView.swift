import SwiftUI
import Photos
import AVFoundation

struct DeckView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var outfitLog: OutfitLogStore
    @Environment(\.dismiss) private var dismiss
    @StateObject var viewModel: DeckViewModel

    @State private var currentImage: UIImage?
    /// The photo of the card underneath, shown dimmed as the top card is
    /// thrown clear — the reference reveals the real next picture, not a grey
    /// placeholder.
    @State private var nextImage: UIImage?
    /// Which asset `nextImage` was fetched for. Exists purely so
    /// `loadCurrentImage()` can tell "the photo I'm about to show already
    /// sits in `nextImage`" apart from "nothing has been prefetched for this
    /// photo yet" — see that function's promotion step for why this is the
    /// real fix for the hideSorted/filmstrip-tap flicker (onAdvance's
    /// existing promotion only ever fires from advance(), which markForDelete/
    /// markKept skip whenever hideSorted has already removed the swiped
    /// asset — see DeckViewModel.markForDelete's guard comment).
    @State private var nextImageAssetID: String?
    /// Which card `currentImage` was set for by THIS card's load (promoted
    /// prefetch, warm cache, or a PhotoKit result). After a filmstrip jump
    /// `currentImage` can still hold the previous card's photo, which must not
    /// count as "the stand-in a degraded result has to beat"
    /// (see DeckCardImagePolicy.replacesShown).
    @State private var currentImageAssetID: String?
    /// What the current photo card shows (see DeckCardImagePolicy). Drives the
    /// "in iCloud" badge and whether a delete swipe is allowed.
    @State private var imageState = DeckCardImageState()
    @State private var showHidePopover = false
    /// Plain @State on purpose: it holds the object without subscribing to it,
    /// so a drag repaints the tint and labels but never this view's body (and
    /// therefore never the filmstrip). See DeckDragState.
    @State private var dragState = DeckDragState()
    /// One AVPlayer for the whole deck session, its item swapped per video
    /// card (see VideoPlaybackController's doc comment) — never a new
    /// AVPlayer per swiped card. Plain @State, same reasoning as
    /// `dragState`: this publishes a ~10Hz time update that must repaint
    /// only VideoTimeLabel/VideoControlBar, never this view's own body.
    @State private var videoController = VideoPlaybackController()
    /// Bumped by the video card's "tap to retry"; part of the load task's id so it re-runs.
    @State private var videoRetryNonce = 0
    /// Plain @State, same reasoning as dragState: holds the object without subscribing.
    @State private var prefetcher = DeckPrefetcher()
    /// Long-press the month title to reveal the frame-rate readout. Hidden by
    /// default so it never intrudes on normal use, but present in the ad-hoc
    /// build because the phone is the only place the stutter reproduces.
    @State private var showPerfHUD = false
    /// One presentation slot for both modals. Two `.fullScreenCover`
    /// modifiers on the same view silently collapse into one in SwiftUI —
    /// the Compare cover never presented while a live-photo cover was also
    /// attached here.
    @State private var presentation: DeckPresentation?
    /// True while VideoTrimBar replaces the video controls + action row.
    /// Only flips on enter/exit, so it's fine for this to rebuild the body.
    @State private var isTrimming = false
    @State private var trimError: String?
    /// Local assets whose optimistic trim or crop save is still running.
    /// Their scissors and crop buttons stay disabled until it finishes: a
    /// second edit started on the still-unedited card would pick a range or
    /// rect against the OLD version and then apply it to the freshly edited
    /// asset (a trim timeline that got shorter, a frame that got smaller).
    @State private var pendingEditIDs: Set<String> = []
    /// The subset of pendingEditIDs that are trims: while the current card is
    /// one, the action row gives way to a "Saving trim" row with Skip.
    @State private var pendingTrimIDs: Set<String> = []
    @State private var cropError: String?
    /// Transient note at the top of the deck: "Logged to Outfits | Review now",
    /// or the short failure note when Overland won't open.
    @State private var toast: DeckToast?
    /// Bumped when a swipe committed but the deck did not move (offline, only
    /// videos ahead): the flung card keeps its off-screen transform until told
    /// to come back, and would sit over the filmstrip swallowing taps.
    @State private var cardResetNonce = 0
    /// Bumped by the hanger button to throw the current card right (keep).
    @State private var cardKeepNonce = 0
    /// The crop Save whose auto-keep is in flight: set right before
    /// cardKeepNonce is bumped, consumed by the card's onKeep, so the keep's
    /// undo entry knows to revert the crop too.
    @State private var cropForNextKeep: CropUndo?
    @State private var toastDismissTask: Task<Void, Never>?

    enum DeckToast: Equatable {
        case logged(assetID: String)
        /// The filled hanger was tapped: Undo logs it again.
        case removed(assetID: String, takenAt: Date)
        case openFailed
        case deleteBlocked
        case skippedVideos(count: Int)
        case onlyVideosLeft
    }

    static let outfitLilac = Color(red: 201 / 255, green: 162 / 255, blue: 255 / 255)

    /// Every card — the live one and the dimmed peek underneath — renders at
    /// this fixed portrait ratio so the outline never changes shape between
    /// photos; landscape/square photos letterbox inside it instead. 4:5
    /// (width:height = 0.8) sits inside the 3:4–9:16 band, reads as a
    /// standard "portrait card" shape (matches common photo-app card ratios)
    /// and comfortably fits between the header and the bottom rows without
    /// clipping either.
    private let cardAspectRatio: CGFloat = 4.0 / 5.0

    enum DeckPresentation: Identifiable {
        // startAssetID: the deck card Compare was tapped from. Compare opens
        // on THAT member, not the group's first — tapping Compare on the
        // second burst photo used to land on the first one.
        case compare(CompareGroup, startAssetID: String)
        case livePhoto(PHLivePhoto)
        // The card's current image goes along as the crop canvas (a video's
        // poster frame); the asset is what gets edited.
        case crop(PHAsset, UIImage)

        var id: String {
            switch self {
            case .compare(let group, _): return "compare-\(group.id)"
            case .livePhoto: return "livePhoto"
            case .crop(let asset, _): return "crop-\(asset.localIdentifier)"
            }
        }
    }

    init(viewModel: DeckViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel)
    }

    private var dateTimeFormatter: DateFormatter {
        let f = DateFormatter()
        f.dateFormat = "MMM d, yyyy · h:mm a"
        return f
    }

    var body: some View {
        let _ = HangRecorder.shared.mark("deck.body")
        VStack(spacing: 0) {
            // Remote-album deck only: the persistent "ALBUM · Oliver!" strip
            // with the server's kept/left counter. The local deck never
            // shows it, so the two decks can't be confused.
            if viewModel.isRemote {
                RemoteDeckBanner(counts: viewModel.remoteCounts, pending: viewModel.remotePendingCount)
            }

            topBar

            ZStack {
                // The card underneath, dimmed. Revealed as the top card is
                // thrown aside, which is what gives the deck its depth in the
                // reference — previously this was a pair of flat grey
                // rectangles with no picture in them.
                if viewModel.currentIndex + 1 < viewModel.visibleItems.count {
                    DeckPeekCard(image: nextImage, dragState: dragState, cardAspectRatio: cardAspectRatio)
                }

                if let item = viewModel.currentItem {
                    DeckCard(
                        item: item,
                        image: currentImage,
                        // REMOTE GATE (Compare): groupByAssetID is built only
                        // from local PHAssets, so a remote id never matches
                        // and the pill never shows.
                        compareGroup: viewModel.groupByAssetID[item.id].flatMap {
                            appState.sortStore.isGroupResolved($0.id) ? nil : $0
                        },
                        onCompare: { presentation = .compare($0, startAssetID: item.id) },
                        onLongPress: { presentLivePhotoIfNeeded(item) },
                        // REMOTE GATE (iCloud badge / delete-block): both come
                        // from PhotoKit's low-res-vs-full quality tracking,
                        // which a URL image never goes through. Forcing them
                        // off also keeps the left swipe live: deleteBlocked
                        // would otherwise remove `.left` from the card.
                        showsICloudBadge: !viewModel.isRemote && imageState.showsICloudBadge,
                        showsDownloading: !viewModel.isRemote && imageState.showsDownloading && !viewModel.offlineOnly,
                        deleteBlocked: !viewModel.isRemote && imageState.deleteBlocked,
                        onBlockedDelete: { showToast(.deleteBlocked, seconds: 3) },
                        onDelete: { viewModel.markForDelete() },
                        onKeep: {
                            // Kept for the retry swipe when the save fails.
                            if viewModel.markKept(cropUndo: cropForNextKeep) { cropForNextKeep = nil }
                        },
                        onDismiss: { Task { await exitDeck() } },
                        dragState: dragState,
                        cardAspectRatio: cardAspectRatio,
                        videoController: videoController,
                        onVideoRetry: { videoRetryNonce += 1 },
                        isRemote: viewModel.isRemote,
                        resetNonce: cardResetNonce,
                        keepNonce: cardKeepNonce
                    )
                    .id(item.id)
                    // The photo itself is still assigned synchronously in
                    // onAdvance below (same run-loop turn as currentIndex
                    // moving — see advance()'s doc comment), so this never
                    // delays or flickers the wrong photo; it only eases the
                    // geometry of the newly-mounted card in from the peek
                    // card's own resting look (0.96 scale) up to full size,
                    // instead of popping straight to full size the instant
                    // the swipe commits.
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                } else if viewModel.isLoadingRemote {
                    ProgressView()
                        .tint(RemoteDeckStyle.accent)
                        .accessibilityIdentifier("deck.remoteLoading")
                } else {
                    emptyState
                }
            }
            .overlay { SwipeVerdictLabel(state: dragState, isRemote: viewModel.isRemote) }
            .frame(maxHeight: .infinity)
            // Gap below the two-line header so the card (and its stack-peek
            // layers) never overlaps the date/time subline (defect C1/C5).
            .padding(.top, 16)

            // Outside and below the card on purpose — see VideoControlBar's
            // doc comment: a scrub drag here must never compete with the
            // card's own swipe pan gesture.
            // The same VideoTrimBar serves both decks. Local: Save edits the
            // PHAsset. Remote (`remoteTrimTarget`): Save POSTs the range to
            // the server, which applies it when it downloads the kept video.
            if let asset = viewModel.currentItem?.phAsset, asset.mediaType == .video, isTrimming {
                VideoTrimBar(
                    controller: videoController,
                    onCancel: { endTrimming() },
                    onSave: { saveTrim(asset: asset, window: $0) }
                )
            } else if let item = remoteTrimTarget, isTrimming {
                VideoTrimBar(
                    controller: videoController,
                    initialWindow: viewModel.remoteTrim(for: item).map { $0.startSec...$0.endSec },
                    onCancel: { endTrimming() },
                    onSave: { saveRemoteTrim(item: item, window: $0) }
                )
            } else {
                if let item = viewModel.currentItem, item.isVideo {
                    VideoControlBar(controller: videoController, isEnabled: item.hasPlayableVideo)
                        .padding(.horizontal, 28)
                        .padding(.top, 10)
                }

                if let item = viewModel.currentItem, pendingTrimIDs.contains(item.id) {
                    trimPendingRow
                } else {
                    bottomActionsRow
                }
            }
            positionAndFilmstrip
            bottomControls
        }
        .background(DeckTintBackground(state: dragState, isRemote: viewModel.isRemote))
        .overlay(alignment: .topLeading) {
            if showPerfHUD {
                PerfHUD().padding(.leading, 12).padding(.top, 64)
            }
        }
        // Always mounted (invisible) so a UI test can read the numbers without
        // needing the HUD itself shown.
        .overlay(alignment: .topLeading) { PerfStatsProbe() }
        // Pixel size of the image the card holds, invisible, so test54/55 can
        // check the card really switched to the cropped picture after a save.
        .overlay(alignment: .topLeading) {
            // String(Int) not "\(Int)" interpolation: Text interpolation applies
            // locale grouping ("1,170x660"), which broke the test's parser.
            Text(currentImage.map { String(Int($0.size.width * $0.scale)) + "x" + String(Int($0.size.height * $0.scale)) } ?? "none")
                .font(.system(size: 1))
                .opacity(0.001)
                .accessibilityIdentifier("deck.imageSize")
        }
        .overlay(alignment: .top) { toastView }
        // Warm the whole month's thumbnails in the background, starting at
        // the card the user is on and wrapping around, once per deck open.
        //
        // The id includes the item count because a remote deck starts empty
        // and fills once the server answers: keyed on monthKey alone this
        // would run once against zero items and never warm anything.
        .task(id: "\(viewModel.monthKey)#\(viewModel.orderedItems.count)") {
            // Drop thumbnails for photos sorted more than a day ago first.
            WarmThumbCache.purge(assetIDs: appState.sortStore.assetIDsSorted(
                before: Date().addingTimeInterval(-WarmThumbCache.retention)))
            let items = viewModel.visibleItems
            let start = min(viewModel.currentIndex, items.count)
            await ThumbnailLoader.warmCache(for: Array(items[start...] + items[..<start]))
        }
        // Pull the next 150 UNSORTED photos (and 15 behind) down from iCloud so
        // swiping to them doesn't wait on the network, and so offline-only mode
        // always has swipes available. Windows over `prefetchSource`, not
        // `visibleItems`: offline-only hides the very items to be fetched.
        // Id includes the count because a remote deck fills in after open, and
        // the unsorted count because sorting a card changes the unsorted list
        // even when hideSorted is off and the visible list does not move.
        .task(id: "\(viewModel.currentIndex)#\(viewModel.visibleItems.count)#\(viewModel.unsortedCount)#\(viewModel.loadedOnly)") {
            prefetcher.onLocalAvailable = { [viewModel] id in viewModel.availability.markAvailable(id) }
            prefetcher.onRemoteAvailable = { [viewModel] id in viewModel.availability.markAvailable(id) }
            HangRecorder.shared.mark("deck.prefetch.start")
            defer { HangRecorder.shared.mark("deck.prefetch.end") }
            let source = viewModel.prefetchSource
            prefetcher.recenter(items: source.items, currentIndex: source.anchor, loadedOnly: viewModel.loadedOnly) { [viewModel] in
                viewModel.availability.isAvailable($0)
            }
        }
        // Finds out which cards are downloaded. Only worth its cost (a
        // screen-size decode per photo) while offline-only filters by it or the
        // popover that shows the ready count is open; cancelled when either
        // stops being true.
        .task(id: "\(viewModel.monthKey)#\(viewModel.orderedItems.count)#\(viewModel.offlineOnly)#\(viewModel.loadedOnly)#\(showHidePopover)") {
            guard viewModel.offlineOnly || viewModel.loadedOnly || showHidePopover else { return }
            await viewModel.probeAvailability()
        }
        // Remote deck: fetch the album (and its server-side decisions) once
        // on open (sending any swipes queued offline first; offline it opens
        // from the saved listing). Local decks have nothing to load. A failure
        // lands in viewModel.remoteError and shows in the alert below;
        // reopening the deck is the retry.
        .task {
            HangRecorder.shared.mark("deck.task")
            if viewModel.isRemote { await viewModel.loadRemote() }
        }
        .task(id: "\(viewModel.currentItem?.id ?? "")#\(videoRetryNonce)") {
            await loadCurrentImage()
        }
        // Swiping or tapping the filmstrip away mid-trim abandons the trim;
        // load(item:) for the next video already resets the loop window.
        .onChange(of: viewModel.currentItem?.id) { _, _ in
            isTrimming = false
        }
        // AppState refetches the library on every foreground; feed this
        // month's fresh assets into the open deck so photos taken while the
        // app was suspended show up without closing and reopening the deck.
        // onReceive rather than onChange over a derived id list: that would
        // rebuild the list on every body render, including swipe frames.
        .onReceive(appState.$monthBuckets) { buckets in
            guard !viewModel.isRemote,
                  let bucket = buckets.first(where: { $0.key == viewModel.monthKey }) else { return }
            viewModel.applyLibraryItems(bucket.assets.map(DeckItem.local))
        }
        // Frees the shared AVPlayer's current item when the deck itself
        // goes away — the other half of "no leaked AVPlayer" alongside
        // loadCurrentImage()'s per-card clear()/load() below.
        .onDisappear {
            HangRecorder.shared.mark("deck.onDisappear")
            videoController.clear()
            prefetcher.cancelAll()
        }
        // A modal covering the deck (Compare / a long-pressed live photo)
        // shouldn't leave a video still playing (and audible) underneath
        // it.
        .onChange(of: presentation?.id) { _, newValue in
            if newValue != nil {
                videoController.pause()
            } else {
                videoController.resume()
            }
        }
        .onAppear {
            HangRecorder.shared.mark("deck.onAppear")
            // Same run-loop turn as currentIndex advancing (see advance()'s
            // doc comment in DeckViewModel) — promotes the already-loaded
            // peek image into currentImage before the async .task above even
            // starts, so the new card never shows the outgoing photo. If the
            // prefetch hadn't finished (nextImage nil), currentImage clears
            // to the card's black background instead — a brief blank is
            // correct, a brief WRONG photo is the bug this fixes.
            viewModel.onAdvance = {
                // Offline video skipping can advance by more than one card,
                // while nextImage was prefetched for index+1: promote it only
                // when it belongs to the card now showing, else blank to the
                // card background (a wrong-photo flash is the bug above).
                let promotable = nextImage != nil && nextImageAssetID == viewModel.currentItem?.id
                currentImage = promotable ? nextImage : nil
                currentImageAssetID = promotable ? nextImageAssetID : nil
                imageState.begin(prefetched: promotable)
                nextImage = nil
                nextImageAssetID = nil
            }
            viewModel.onVideoSkip = { skip in
                switch skip {
                case .skipped(let count): showToast(.skippedVideos(count: count), seconds: Connectivity.skipToastSeconds)
                case .onlyVideosLeft:
                    cardResetNonce += 1
                    showToast(.onlyVideosLeft, seconds: Connectivity.skipToastSeconds)
                }
            }
        }
        .fullScreenCover(item: $presentation) { item in
            switch item {
            case .compare(let group, let startAssetID):
                CompareView(startAssetID: startAssetID, viewModel: CompareViewModel(
                    group: group,
                    photoLibrary: appState.photoLibrary,
                    onResolve: { toDelete, kept, groupID in
                        viewModel.resolveCompareGroup(toDelete: toDelete, keeping: kept, groupID: groupID)
                    }
                ))
            case .livePhoto(let livePhoto):
                LivePhotoPlayerView(livePhoto: livePhoto) { presentation = nil }
            case .crop(let asset, let image):
                CropView(
                    image: image,
                    pixelSize: CGSize(width: asset.pixelWidth, height: asset.pixelHeight),
                    onCancel: { presentation = nil },
                    onSave: { saveCrop(asset: asset, rect: $0) }
                )
            }
        }
        // The write to the phone failed, so nothing was decided: put the card
        // back where it was before the swipe threw it off screen.
        .onChange(of: viewModel.notSaved) { _, failed in
            if failed { cardResetNonce += 1 }
        }
        .alert("Not saved", isPresented: $viewModel.notSaved) { Button("OK") {} }
        .alert("Couldn't crop", isPresented: Binding(
            get: { cropError != nil },
            set: { if !$0 { cropError = nil } }
        )) {
            Button("OK") { cropError = nil }
        } message: {
            Text(cropError ?? "")
        }
        .alert("Couldn't trim", isPresented: Binding(
            get: { trimError != nil },
            set: { if !$0 { trimError = nil } }
        )) {
            Button("OK") { trimError = nil }
        } message: {
            Text(trimError ?? "")
        }
        // Remote deck failures: album load, or the current card's image.
        .alert("Remote album error", isPresented: Binding(
            get: { viewModel.remoteError != nil },
            set: { if !$0 { viewModel.remoteError = nil } }
        )) {
            Button("OK") { viewModel.remoteError = nil }
        } message: {
            Text(viewModel.remoteError ?? "")
        }
        .alert("Couldn't delete", isPresented: Binding(
            get: { viewModel.commitError != nil },
            set: { if !$0 { viewModel.commitError = nil } }
        )) {
            Button("OK") { viewModel.commitError = nil }
        } message: {
            Text(viewModel.commitError ?? "")
        }
    }

    /// DEVICE-ONLY BUG (never reproduces in the simulator, at any month size —
    /// see ThumbnailLoader.fullImage's `fromICloud` doc comment): this is the
    /// only place `currentImage`/`nextImage` get assigned outside
    /// `onAdvance`, and `onAdvance` only fires from `DeckViewModel.advance()`
    /// — which `markForDelete`/`markKept` skip whenever hideSorted has
    /// already filtered the swiped asset out (see their guard comments). So
    /// under hideSorted, `currentItem` changes identity with NO synchronous
    /// image promotion at all, and this function's own first `await` is the
    /// only thing standing between the swipe and a correct photo — on a
    /// simulator's local library that await resolves in the same run-loop
    /// tick and the gap is invisible; on a real phone with Optimize Storage
    /// on it's a genuine network round trip, during which the card keeps
    /// showing `currentImage`'s OLD value: the just-swiped photo, frozen on
    /// screen while the "N OF M" counter has already moved on. Two
    /// independent fixes live in this one function:
    ///
    /// A1 — promote an already-prefetched `nextImage` synchronously, before
    /// the first `await` below, whenever it was fetched for the asset we're
    /// about to show. This is exactly what happens whenever hideSorted drops
    /// the swiped photo (the new `currentItem` is the same one `nextImage`
    /// was prefetched for two lines below) or when the filmstrip is tapped
    /// one photo forward — both cases this closes identically. `advance()`'s
    /// own promotion (DeckView.onAppear's `onAdvance` closure) is untouched
    /// and keeps handling every other advance.
    ///
    /// A2 — `ThumbnailLoader.fullImage` wraps `PHImageManager.requestImage`
    /// in `withCheckedContinuation` with no cancellation handling, so a
    /// `.task(id:)` restart (this function's own caller) does NOT stop an
    /// in-flight fetch — the continuation still resumes, and the code below
    /// still runs, even though a newer invocation of this same function may
    /// already be running (or have already finished) for a different asset.
    /// Left ungated, whichever of two overlapping iCloud fetches happens to
    /// return LAST wins, regardless of which asset it was actually for —
    /// swipe A→B→C quickly enough and the card showing C can end up
    /// permanently displaying A. `loadingID`/`startIndex` are captured before
    /// the first `await` specifically so every assignment below can be
    /// gated against the LIVE `viewModel.currentItem` rather than the
    /// (necessarily still-equal-to-itself) local `asset` — and `nextIndex`
    /// is derived from the captured `startIndex`, not a fresh read of
    /// `viewModel.currentIndex`, so a stale invocation can't prefetch for a
    /// position that has since moved.
    private static func pixelCount(_ image: UIImage) -> CGFloat {
        image.size.width * image.scale * image.size.height * image.scale
    }

    private func loadCurrentImage() async {
        HangRecorder.shared.mark("deck.loadImage.start")
        defer { HangRecorder.shared.mark("deck.loadImage.end") }
        guard let item = viewModel.currentItem else {
            currentImage = nil; nextImage = nil; nextImageAssetID = nil
            videoController.clear()
            return
        }

        // A1: see this function's doc comment. Must run before any `await`
        // — the whole point is closing the gap between currentItem changing
        // and the first suspension point below, not just shortening it.
        imageState.begin(prefetched: false)
        if nextImageAssetID == item.id, let prefetched = nextImage {
            currentImage = prefetched
            currentImageAssetID = item.id
            imageState.begin(prefetched: true)  // the 600x800 prefetch: pixels, but not the final image
            nextImage = nil
            nextImageAssetID = nil
        }

        // A2: captured now, used for every gate below.
        let loadingID = item.id
        let startIndex = viewModel.currentIndex

        if case .remote(let remote) = item {
            // REMOTE GATE (image source): a remote card never goes through
            // PhotoKit/WarmThumbCache. Its poster is the server's cached
            // thumbnail, fetched by URL (in-memory NSCache in
            // ThumbnailLoader). The PhotoKit quality state is ignored for
            // remote cards (see the body's deleteBlocked gate). A remote
            // video with a cached file also streams from the server into the
            // shared controller, gated by card id exactly like a local video.
            if remote.videoURL != nil {
                // Poster + spinner now; the item is attached below but held
                // by the buffer gate (VideoBufferGate) until 15s are loaded.
                videoController.beginLoading(assetID: loadingID)
            } else {
                videoController.clear()
            }
            do {
                // Low-to-high resolution like a local card: the 512px thumb
                // paints at once (skipped when the display image is already
                // on disk, so a prefetched card never flashes the soft one),
                // then the card-size rendition swaps in. The thumb stays the
                // card's picture when the server has no display image yet.
                let displayURL = remote.displayURL
                if displayURL.map(RemoteDisplayCache.isCached) != true {
                    let thumb = try await ThumbnailLoader.remoteImage(url: remote.thumbnailURL)
                    if viewModel.currentItem?.id == loadingID { currentImage = thumb }
                }
                if let displayURL {
                    let sharp = try await RemoteDisplayCache.image(url: displayURL)
                    if viewModel.currentItem?.id == loadingID { currentImage = sharp }
                }
            } catch {
                // A cancelled load means the card changed and a newer task
                // owns the state; only a real failure is worth an alert.
                if Task.isCancelled || error is CancellationError { return }
                viewModel.remoteError = "Couldn't load photo: \(error)"
            }
            if Task.isCancelled { return }
            if let videoURL = remote.videoURL, viewModel.currentItem?.id == loadingID {
                let trim = viewModel.remoteTrim(for: item).map { $0.startSec...$0.endSec }
                var hold: TimeInterval = 0
                #if DEBUG
                if RemoteAlbumFixtures.holdLoad { hold = RemoteAlbumFixtures.holdLoadSeconds }
                #endif
                videoController.loadRemoteItem(AVPlayerItem(url: RemoteVideoCache.cachedFile(for: videoURL) ?? videoURL), for: loadingID, trim: trim, holdFor: hold)
            }
        } else if let asset = item.phAsset, asset.mediaType == .video {
            // Poster first, local data only so it shows at once, upgraded by a
            // network-allowed fetch that runs alongside the video item (never
            // queued behind an iCloud download). The poster stays on screen
            // until the video has a frame; a failed load keeps it and offers
            // retry instead of going black. Every async result is gated on
            // this card still being current (A2), and the controller gates
            // the item itself by asset id.
            // Video cards have their own load/retry UI; never delete-blocked.
            imageState.markVideo()
            videoController.beginLoading(assetID: loadingID)
            if let local = await ThumbnailLoader.localThumbnail(for: asset, targetSize: ThumbnailLoader.screenPixelSize),
               viewModel.currentItem?.id == loadingID {
                currentImage = local
            }
            async let upgraded = ThumbnailLoader.thumbnail(for: asset, targetSize: ThumbnailLoader.screenPixelSize)
            let controller = videoController
            let result = await VideoLoader.load(for: asset) { value in
                Task { @MainActor in controller.reportDownloadProgress(value, for: loadingID) }
            }
            switch result {
            case .item(let item): videoController.loadItem(item, for: loadingID)
            case .failed: videoController.failLoading(for: loadingID)
            }
            if let poster = await upgraded, viewModel.currentItem?.id == loadingID {
                currentImage = poster
            }
        } else if let asset = item.phAsset {
            // Not a video card: make sure nothing keeps playing/decoding
            // behind a plain photo.
            videoController.clear()
            await ThumbnailLoader.applySlowLoadDelayIfEnabled()
            // Pixels of the picture this card's own load has put up so far
            // (0 if what's on screen belongs to another card or is nothing).
            func shownPixels() -> CGFloat {
                guard currentImageAssetID == loadingID, let shown = currentImage else { return 0 }
                return Self.pixelCount(shown)
            }
            // Instant placeholder from the warm-up cache while PhotoKit loads,
            // when it is sharper than the promoted 600x800 peek (it is
            // screen-width now, see WarmThumbCache.targetSize).
            // The warm copy is screen-width, so it IS the loaded card: the
            // loaded-only / offline-only filters count it as on the phone, and
            // the card must not then sit on "Downloading" while iCloud sends an
            // original that looks no sharper. With it on screen, PhotoKit is
            // asked for local data only (a local original may still upgrade it).
            var hasScreenCopy = false
            if let cached = WarmThumbCache.image(for: loadingID) {
                // Only the swap depends on size: a small photo's copy is no
                // bigger than its peek, but still means the photo is here.
                if Self.pixelCount(cached) > shownPixels() {
                    currentImage = cached
                    currentImageAssetID = loadingID
                }
                imageState.beginWithScreenCopy()
                hasScreenCopy = true
            }
            // Low-res first, then full. A final result always replaces
            // currentImage; a degraded one only if it isn't a downgrade
            // (DeckCardImagePolicy.replacesShown). The stream ends on the final
            // result, and cancelling this task (the card changed) cancels the
            // PhotoKit request behind it.
            // Offline-only never asks iCloud: the filter promised the photo is
            // here, so if the local load has no full image that promise was
            // stale and the card is dropped below, not left "Downloading".
            let localOnly = viewModel.offlineOnly
            for await update in ThumbnailLoader.imageUpdates(
                for: asset, targetSize: ThumbnailLoader.screenPixelSize, networkAllowed: !hasScreenCopy && !localOnly
            ) {
                // A2 gate: only trust this fetch if it's still for the asset
                // actually on screen — see the doc comment above.
                guard viewModel.currentItem?.id == loadingID else { break }
                if let image = update.image, DeckCardImagePolicy.replacesShown(
                    newPixels: Self.pixelCount(image), shownPixels: shownPixels(), isDegraded: update.isDegraded
                ) {
                    currentImage = image
                    currentImageAssetID = loadingID
                }
                imageState.apply(update)
            }
            // Cancelled mid-load: the card changed and a new load owns the state.
            if Task.isCancelled { return }
            // The id check matters: after a card change imageState describes the
            // new card, and would hide the wrong photo.
            if localOnly, viewModel.currentItem?.id == loadingID, imageState.quality != .full { viewModel.availability.markMissing(loadingID) }
        }

        // The card behind is dimmed and partly covered, so it is fetched at a
        // fraction of the size — enough to read, cheap enough not to compete
        // with the card actually being dragged. Derived from `startIndex`
        // (captured above `await`), not a fresh `viewModel.currentIndex`
        // read — see A2 in the doc comment.
        let nextIndex = startIndex + 1
        guard viewModel.visibleItems.indices.contains(nextIndex) else {
            if viewModel.currentItem?.id == loadingID { nextImage = nil; nextImageAssetID = nil }
            return
        }
        let nextItem = viewModel.visibleItems[nextIndex]
        let fetchedNext = await ThumbnailLoader.bestAvailableImage(for: nextItem, targetSize: CGSize(width: 600, height: 800))
        // A2 gate, same reasoning as the currentImage assignment above.
        if viewModel.currentItem?.id == loadingID {
            nextImage = fetchedNext
            nextImageAssetID = nextItem.id
        }
    }

    /// Top-right X (and the quiet drag-to-dismiss below): dismiss immediately
    /// when nothing is pending; when swipes are pending, commit first (the
    /// existing PhotoKit batch delete + system confirm) and only dismiss once
    /// that commit succeeds or is declined (marks stay pending); only a real
    /// failure keeps the deck open with its alert.
    private func exitDeck() async {
        guard !viewModel.pendingDeleteIDs.isEmpty else {
            dismiss()
            return
        }
        if await viewModel.commitDeletions() != .failed {
            dismiss()
        }
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack {
            Button { viewModel.shuffle() } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(Color(white: 0.15)))
            }
            .accessibilityIdentifier("deck.shuffle")

            Spacer()

            VStack(spacing: 2) {
                Text(viewModel.title)
                    .font(.headline)
                    .foregroundStyle(.white)
                if let item = viewModel.currentItem, let date = item.creationDate {
                    Text(dateTimeFormatter.string(from: date).uppercased())
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .accessibilityIdentifier("deck.title")
            .onLongPressGesture(minimumDuration: 0.8) {
                showPerfHUD.toggle()
                if showPerfHUD { PerfMonitor.shared.start() } else { PerfMonitor.shared.stop() }
            }

            Spacer()

            ZStack(alignment: .topTrailing) {
                Button {
                    HangRecorder.shared.mark("deck.xTapped")
                    Task { await exitDeck() }
                } label: {
                    Group {
                        if viewModel.isCommitting {
                            ProgressView().tint(.white)
                                .accessibilityIdentifier("deck.commitSpinner")
                        } else {
                            Image(systemName: "xmark")
                                .font(.system(size: 23, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 52, height: 52)
                    .background(Circle().fill(Color(white: 0.15)))
                }
                .disabled(viewModel.isCommitting)
                .accessibilityIdentifier("deck.commit")

                if viewModel.pendingDeleteIDs.count > 0 {
                    Text("\(viewModel.pendingDeleteIDs.count)")
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .padding(4)
                        .background(Circle().fill(.red))
                        .offset(x: 9, y: -9)
                        .accessibilityIdentifier("deck.pendingCount")
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        // Beside shuffle, over the free space, so the title stays centred.
        .overlay(alignment: .leading) {
            NotBackedUpPill(journal: appState.journal, compact: true)
                .padding(.leading, 76)
                .padding(.top, 12)
        }
        .contentShape(Rectangle())
        // Swipe-down-from-the-top exits the deck, same recipe AND same
        // unconditional bare dismiss() as Compare's own header
        // drag-to-dismiss (CompareView.header) — deliberately NOT routed
        // through exitDeck()'s commit-gated path. A quiet gesture-based
        // escape shouldn't ambush the user with PhotoKit's real delete
        // confirmation the way the X button legitimately does; anything
        // still pending stays pending (it's persisted — see
        // pendingDeleteIDs' relaunch fix) and waits for an explicit X tap.
        // Scoped to the top bar only so it can't compete with the card's
        // own left/right swipe or the filmstrip's horizontal scroll below.
        //
        // .highPriorityGesture, not .gesture: the title text underneath
        // carries its own .onLongPressGesture (perf HUD toggle), and a
        // plain child gesture wins touch priority over an ancestor's by
        // default in SwiftUI — a drag starting right on the title never
        // reached this one at all. minimumDistance: 20 means a stationary
        // tap/long-press still never trips this gesture's recognition, so
        // raising its priority doesn't block the buttons or the long-press.
        .highPriorityGesture(
            DragGesture(minimumDistance: 20)
                .onEnded { value in
                    HangRecorder.shared.mark("deck.topDrag.ended dy=\(Int(value.translation.height))")
                    if value.translation.height > 60 && abs(value.translation.width) < 60 {
                        dismiss()
                    }
                }
        )
    }

    /// The current card when it is a remote video with a cached file: the
    /// only remote card the trim bar can edit (it needs the player's duration).
    private var remoteTrimTarget: DeckItem? {
        guard let item = viewModel.currentItem, item.isRemote, item.hasPlayableVideo, item.isVideo else { return nil }
        return item
    }

    /// Leaves trim mode. The loop window goes back to the SAVED remote trim
    /// (nil for a local video, whose trim is baked into the asset), not
    /// blindly to nil, so Cancel on a trimmed remote video keeps previewing
    /// the range that is actually saved.
    private func endTrimming() {
        let saved = viewModel.currentItem.flatMap { viewModel.remoteTrim(for: $0) }
        videoController.setLoopWindow(saved.map { $0.startSec...$0.endSec })
        isTrimming = false
    }

    /// Remote Save, optimistic: close the bar and loop exactly the kept range
    /// right away, POST in the background. The cached playback file is
    /// untouched (the cut happens at download). On a server refusal the view
    /// model rolls its override back and raises the alert; the preview drops
    /// back to the saved range unless the user already moved on or reopened
    /// the trim bar (whose own drag owns the loop window then).
    private func saveRemoteTrim(item: DeckItem, window: ClosedRange<Double>) {
        let trim = RemoteTrim(startSec: window.lowerBound, endSec: window.upperBound)
        videoController.setLoopWindow(window)
        isTrimming = false
        Task {
            guard !(await viewModel.saveRemoteTrim(trim, on: item)) else { return }
            if viewModel.currentItem?.id == item.id, !isTrimming { endTrimming() }
        }
    }

    /// Local Save, optimistic: close the bar and loop the kept range at once
    /// so the user can swipe on, while the slow part (iCloud original
    /// download, export, iOS's "Allow Picnic to modify" prompt, which still
    /// pops up whenever the export finishes) runs in the background. When it
    /// succeeds and the video is still on screen, the player reloads the
    /// edited asset; on failure or a declined prompt the preview reverts to
    /// the whole clip.
    private func saveTrim(asset: PHAsset, window: ClosedRange<Double>) {
        let id = asset.localIdentifier
        videoController.setLoopWindow(window)
        isTrimming = false
        pendingEditIDs.insert(id)
        pendingTrimIDs.insert(id)
        Task {
            // Removed only after the reload below, so the scissors never
            // re-enable on the stale untrimmed player.
            defer {
                pendingEditIDs.remove(id)
                pendingTrimIDs.remove(id)
            }
            #if DEBUG
            // `--slow-trim-save` (test51): on the simulator the whole commit
            // finishes in under a second, so without this a blocking save
            // would pass the test's "closed immediately" check too.
            if ProcessInfo.processInfo.arguments.contains("--slow-trim-save") {
                try? await Task.sleep(for: .seconds(6))
            }
            #endif
            let saved = await commitTrim(asset: asset, window: window)
            guard viewModel.currentItem?.id == id, !isTrimming else { return }
            guard saved else {
                videoController.setLoopWindow(nil)
                return
            }
            // requestPlayerItem resolves the asset's current version by
            // identifier, so this returns the just-saved trimmed render
            // (test51 checks the reloaded length).
            if let item = await VideoLoader.playerItem(for: asset),
               viewModel.currentItem?.id == id {
                videoController.load(item: item)
            }
        }
    }

    /// Writes the trim to Photos and queues the Google Photos replacement.
    /// False on failure (alerted via `trimError`) or when the user declines
    /// iOS's modify-permission prompt — that decline is a choice, not an
    /// error, so it gets no alert.
    private func commitTrim(asset: PHAsset, window: ClosedRange<Double>) async -> Bool {
        let range = CMTimeRange(
            start: CMTime(seconds: window.lowerBound, preferredTimescale: 600),
            end: CMTime(seconds: window.upperBound, preferredTimescale: 600)
        )
        let staged = appState.trimReplace.stagingURL()
        let adjustment: Data
        do {
            adjustment = try await VideoTrimmer.trim(asset: asset, to: range, stagedCopy: staged)
        } catch let error as PHPhotosError where error.code == .userCancelled {
            return false
        } catch {
            trimError = error.localizedDescription
            return false
        }
        // The edit is committed: queue the trimmed file for the server so Google
        // Photos swaps it in (it never re-uploads edits itself). A failure here is
        // surfaced, not swallowed, but the Photos edit itself already succeeded.
        do {
            try appState.trimReplace.enqueue(
                TrimReplaceStore.entry(id: TrimReplaceStore.replaceID(localID: asset.localIdentifier, adjustmentData: adjustment), asset: asset),
                stagedFile: staged
            )
            appState.trimReplace.scheduleDrain()
        } catch {
            trimError = "Trimmed, but couldn't queue the Google Photos update: \(error.localizedDescription)"
        }
        return true
    }

    /// Opens CropView on the current card. The asset is re-fetched so the
    /// size readout reflects any edit saved since the deck loaded it (a
    /// PHAsset object's pixelWidth/Height are a snapshot). The canvas is the
    /// image already on the card: aspect-correct and loaded, so the editor
    /// opens instantly, and Save sends unit coordinates, so its resolution
    /// doesn't limit the output.
    private func openCrop() {
        guard let stale = viewModel.currentItem?.phAsset, let image = currentImage,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [stale.localIdentifier], options: nil).firstObject
        else { return }
        presentation = .crop(asset, image)
    }

    /// Optimistic like saveTrim: close the editor and swipe the card right
    /// (a photo worth cropping is a keeper, same as the hanger's log-and-keep)
    /// at once, and let the slow part (iCloud original download, video
    /// re-encode, iOS's "Allow Picnic to modify" prompt) run in the
    /// background. The keep's undo entry carries the save, so the deck's undo
    /// button brings the card back AND reverts the crop.
    private func saveCrop(asset: PHAsset, rect: CGRect) {
        let id = asset.localIdentifier
        presentation = nil
        pendingEditIDs.insert(id)
        let save = Task { () -> MediaCropper.Restore? in
            defer { pendingEditIDs.remove(id) }
            let restore: MediaCropper.Restore
            do {
                restore = try await MediaCropper.crop(asset: asset, to: rect)
            } catch let error as PHPhotosError where error.code == .userCancelled {
                // Declining iOS's modify prompt is a choice, not an error.
                return nil
            } catch {
                cropError = error.localizedDescription
                return nil
            }
            reloadEdited(id)
            return restore
        }
        cropForNextKeep = CropUndo(assetID: id, save: save)
        cardKeepNonce += 1
    }

    /// Undo of a crop-keep: the deck already brought the card back; this
    /// waits for the crop save (it may still be running) and reverts it.
    private func undoCrop(_ cropUndo: CropUndo) {
        let id = cropUndo.assetID
        pendingEditIDs.insert(id)
        Task {
            defer { pendingEditIDs.remove(id) }
            guard let restore = await cropUndo.save.value,
                  let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
            else { return }
            do {
                try await MediaCropper.undo(restore, asset: asset)
            } catch let error as PHPhotosError where error.code == .userCancelled {
                return
            } catch {
                cropError = "Couldn't undo the crop: \(error.localizedDescription)"
                return
            }
            reloadEdited(id)
        }
    }

    /// After a crop or its undo: PhotoKit resolves the asset's current
    /// version by identifier, but the deck's PHAsset object is a snapshot and
    /// the warm-up cache holds the old picture, so both are refreshed; if the
    /// card is on screen, re-run its load (videoRetryNonce is part of the
    /// load task's id).
    private func reloadEdited(_ id: String) {
        // The warm-up cache would otherwise keep serving the old placeholder
        // for this photo until its 24h purge.
        WarmThumbCache.purge(assetIDs: [id])
        if let edited = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject {
            viewModel.replaceAsset(edited)
        }
        if viewModel.currentItem?.id == id { videoRetryNonce += 1 }
    }

    private func presentLivePhotoIfNeeded(_ item: DeckItem) {
        // REMOTE GATE (Live Photo): a remote item has no PHAsset, and the
        // server only caches a still thumbnail, so long-press does nothing.
        guard let asset = item.phAsset, asset.mediaSubtypes.contains(.photoLive) else { return }
        Task {
            guard let loaded = await LivePhotoLoader.load(asset: asset) else { return }
            presentation = .livePhoto(loaded)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            switch DeckEmptyState.kind(
                itemsExist: !viewModel.orderedItems.isEmpty, unsortedCount: viewModel.unsortedCount,
                loadedOnly: viewModel.loadedOnly, offlineOnly: viewModel.offlineOnly,
                isProbing: viewModel.availability.isProbing, isOnline: Connectivity.shared.isOnline) {
            case .loading:
                // Loaded-only emptied the deck: cards are on their way (probe or
                // prefetch running), not missing.
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
                    .scaleEffect(1.4)
                Text("Loading")
                    .foregroundStyle(.white)
                    .accessibilityIdentifier("deck.loadingEmpty")
            case .downloadsMissing:
                // Offline-only emptied the deck: "All sorted" would be a lie,
                // the photos are merely not downloaded (or still being checked).
                Image(systemName: viewModel.availability.isProbing ? "arrow.triangle.2.circlepath.icloud" : "icloud.slash")
                    .font(.system(size: 44))
                    .foregroundStyle(.white.opacity(0.7))
                Text(viewModel.availability.isProbing ? "Checking what's downloaded" : "No downloaded photos")
                    .foregroundStyle(.white)
                    .accessibilityIdentifier("deck.offlineEmpty")
            case .allSorted:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.green)
                Text("All sorted for \(viewModel.title)")
                    .foregroundStyle(.white)
            }
        }
    }

    // MARK: Bottom rows

    @ViewBuilder
    private var bottomActionsRow: some View {
        if viewModel.isRemote {
            // REMOTE GATE (favorite, outfit log, share): all three need a
            // PHAsset (PhotoKit favorite flag, outfit import by local id,
            // share of the original file). Only trim exists remotely, as a
            // lone scissors button on a playable video. Otherwise an empty
            // spacer of the same height (22pt icons + 16pt padding each
            // side) so the layout does not jump.
            if remoteTrimTarget != nil {
                Button { isTrimming = true } label: {
                    Image(systemName: "scissors").foregroundStyle(.white)
                        .font(.system(size: 22))
                        .padding(.vertical, 16)
                }
                .accessibilityIdentifier("deck.trim")
            } else {
                Color.clear.frame(height: 22 + 32)
            }
        } else {
            localActionsRow
        }
    }

    /// Replaces the action row while the current video's trim is saving.
    /// Skip moves on without sorting it; the save keeps running, and the
    /// card comes back trimmed the next time the deck opens.
    private var trimPendingRow: some View {
        HStack(spacing: 10) {
            ProgressView().tint(.white)
            Text("Saving trim…")
                .foregroundStyle(.white.opacity(0.8))
            Spacer()
            Button("Skip") { viewModel.skip() }
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color(white: 0.2)))
                .accessibilityIdentifier("deck.trimSkip")
        }
        .frame(height: 22)
        .padding(.horizontal, 28)
        .padding(.vertical, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deck.trimPending")
    }

    private var localActionsRow: some View {
        HStack(spacing: 56) {
            Button {
                guard let item = viewModel.currentItem, item.phAsset != nil else { return }
                Task { await viewModel.toggleFavorite(item) }
            } label: {
                let isFav = viewModel.currentItem.map { viewModel.isFavorite($0) } ?? false
                Image(systemName: isFav ? "heart.fill" : "heart")
                    .foregroundStyle(isFav ? .red : .white)
            }
            outfitButton
            Button {
                guard let asset = viewModel.currentItem?.phAsset else { return }
                ShareSheetPresenter.present(asset: asset)
            } label: {
                Image(systemName: "square.and.arrow.up").foregroundStyle(.white)
            }
            .accessibilityIdentifier("deck.share")
            if viewModel.currentItem?.phAsset?.mediaType == .video {
                let trimPending = viewModel.currentItem.map { pendingEditIDs.contains($0.id) } ?? false
                Button { isTrimming = true } label: {
                    Image(systemName: "scissors").foregroundStyle(.white.opacity(trimPending ? 0.35 : 1))
                }
                .disabled(trimPending)
                .accessibilityIdentifier("deck.trim")
            }
            let editPending = viewModel.currentItem.map { pendingEditIDs.contains($0.id) } ?? false
            Button { openCrop() } label: {
                Image(systemName: "crop").foregroundStyle(.white.opacity(editPending || currentImage == nil ? 0.35 : 1))
            }
            .disabled(editPending || currentImage == nil)
            .accessibilityIdentifier("deck.crop")
        }
        .font(.system(size: 22))
        .padding(.vertical, 16)
    }

    /// One-tap "Log as outfit": logs the photo, then swipes it right (keep).
    /// The hanger is lilac on an already-logged photo (e.g. after undo), and
    /// tapping that removes it from Outfits, with Undo on the toast (the
    /// DELETE waits out OutfitLogStore.removeGrace). Photos only.
    private var outfitButton: some View {
        // Only reachable from localActionsRow, so the item is always local.
        let asset = viewModel.currentItem?.phAsset
        let isVideo = asset?.mediaType == .video
        let isLogged = asset.map { outfitLog.isLogged($0) } ?? false
        return Button {
            guard let asset else { return }
            if isLogged {
                guard outfitLog.unlog(assetID: asset.localIdentifier) else {
                    viewModel.notSaved = true
                    return
                }
                showToast(.removed(assetID: asset.localIdentifier, takenAt: asset.creationDate ?? Date()), seconds: 4)
            } else {
                guard outfitLog.log(assetID: asset.localIdentifier, takenAt: asset.creationDate ?? Date()) else {
                    viewModel.notSaved = true
                    return
                }
                showToast(.logged(assetID: asset.localIdentifier), seconds: 4)
                // Logging an outfit implies keeping the photo: swipe it right.
                cardKeepNonce += 1
            }
        } label: {
            Image(systemName: "hanger")
                .foregroundStyle(isVideo ? .white.opacity(0.3) : (isLogged ? Self.outfitLilac : .white))
        }
        .disabled(isVideo)
        .accessibilityIdentifier("deck.logOutfit")
        .accessibilityValue(isLogged ? "logged" : "not logged")
    }

    private func showToast(_ new: DeckToast, seconds: Double) {
        toastDismissTask?.cancel()
        withAnimation { toast = new }
        toastDismissTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            withAnimation { toast = nil }
        }
    }

    private func openReview(assetID: String) {
        Task {
            let opened = await UIApplication.shared.open(OutfitReview.url(forAssetID: assetID))
            if !opened { showToast(.openFailed, seconds: 3) }
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast {
            HStack(spacing: 12) {
                switch toast {
                case .logged(let assetID):
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color(red: 60 / 255, green: 230 / 255, blue: 176 / 255))
                    Text("Logged to Outfits").foregroundStyle(Color(red: 240 / 255, green: 234 / 255, blue: 251 / 255))
                    Rectangle().fill(.white.opacity(0.25)).frame(width: 1, height: 18)
                    Button { openReview(assetID: assetID) } label: {
                        Text("Review now").fontWeight(.bold).foregroundStyle(Self.outfitLilac)
                    }
                    .accessibilityIdentifier("deck.outfitToast.review")
                case .removed(let assetID, let takenAt):
                    Text("Removed from Outfits").foregroundStyle(Color(red: 240 / 255, green: 234 / 255, blue: 251 / 255))
                    Rectangle().fill(.white.opacity(0.25)).frame(width: 1, height: 18)
                    Button {
                        if !outfitLog.log(assetID: assetID, takenAt: takenAt) { viewModel.notSaved = true }
                        toastDismissTask?.cancel()
                        withAnimation { self.toast = nil }
                    } label: {
                        Text("Undo").fontWeight(.bold).foregroundStyle(Self.outfitLilac)
                    }
                    .accessibilityIdentifier("deck.outfitToast.undo")
                case .openFailed:
                    Text("Couldn't open Overland").foregroundStyle(Color(red: 240 / 255, green: 234 / 255, blue: 251 / 255))
                case .deleteBlocked:
                    Text(DeckCardImagePolicy.blockedDeleteMessage).foregroundStyle(Color(red: 240 / 255, green: 234 / 255, blue: 251 / 255))
                case .skippedVideos(let count):
                    Text(count == 1
                         ? "Skipped video, saved for when you're online"
                         : "Skipped \(count) videos, saved for when you're online")
                        .foregroundStyle(Color(red: 240 / 255, green: 234 / 255, blue: 251 / 255))
                        .accessibilityIdentifier("deck.skipToast")
                case .onlyVideosLeft:
                    Text("Only videos left, they'll wait until you're online")
                        .foregroundStyle(Color(red: 240 / 255, green: 234 / 255, blue: 251 / 255))
                        .accessibilityIdentifier("deck.skipToast")
                }
            }
            .font(.system(size: 15, weight: .semibold))
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .background(Capsule().fill(Color(red: 30 / 255, green: 22 / 255, blue: 48 / 255).opacity(0.92)))
            .overlay(Capsule().stroke(Self.outfitLilac.opacity(0.5), lineWidth: 1))
            .padding(.top, 60)
            .transition(.opacity)
        }
    }

    private var positionAndFilmstrip: some View {
        VStack(spacing: 6) {
            FilmstripView(
                items: viewModel.visibleItems,
                currentIndex: viewModel.currentIndex,
                isRejected: { viewModel.isRejected($0) },
                isKept: { viewModel.isKept($0) }
            ) { index in
                viewModel.currentIndex = index
            }
            if !viewModel.visibleItems.isEmpty {
                Text("\(viewModel.currentIndex + 1) OF \(viewModel.visibleItems.count)")
                    .font(.caption2.bold())
                    .foregroundStyle(.white.opacity(0.6))
                    .accessibilityIdentifier("deck.position")
            }
        }
    }

    private var bottomControls: some View {
        HStack {
            Button {
                if let cropUndo = viewModel.undo()?.cropUndo { undoCrop(cropUndo) }
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color(white: 0.15)))
            }
            .disabled(viewModel.undoStack.isEmpty)
            .accessibilityIdentifier("deck.undo")

            Spacer()

            Button { showHidePopover = true } label: {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color(white: 0.15)))
            }
            .accessibilityIdentifier("deck.filter")
            .popover(isPresented: $showHidePopover) {
                // REMOTE GATE (mark sorted till here): hidden for a remote deck,
                // where it would mass-keep (= queue downloads for) everything
                // before the current card. markSortedUpToCurrent also no-ops
                // for remote as a second line of defense.
                HideSortedPopover(hideSorted: $viewModel.hideSorted, hideScreenshots: $viewModel.hideScreenshots, offlineOnly: $viewModel.offlineOnly,
                                  loadedOnly: $viewModel.loadedOnly,
                                  newestFirst: $viewModel.newestFirst,
                                  offlineReadyAhead: viewModel.offlineReadyAhead, markSortedToHere: {
                    viewModel.markSortedUpToCurrent()
                    showHidePopover = false
                }, showsMarkSortedToHere: !viewModel.isRemote)
                    .presentationCompactAdaptation(.popover)
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 16)
    }
}

/// The swipeable card. Drag/offset/rotation/spring-back and the swipe commit
/// decision are now owned entirely by Shuffle's `SwipeCard` (see
/// `PicnicSwipeCard`), reached through a `UIViewRepresentable`. This struct
/// is just the SwiftUI-side wiring: closures in, a live translation reading
/// out to `dragState` so `DeckTintBackground`/`SwipeVerdictLabel` keep
/// tracking the drag exactly as before.
private struct DeckCard: View {
    let item: DeckItem
    let image: UIImage?
    /// Already filtered for group-resolved by the caller; non-nil means show
    /// the pill.
    let compareGroup: CompareGroup?
    let onCompare: (CompareGroup) -> Void
    let onLongPress: () -> Void
    let showsICloudBadge: Bool
    let showsDownloading: Bool
    let deleteBlocked: Bool
    let onBlockedDelete: () -> Void
    let onDelete: () -> Void
    let onKeep: () -> Void
    let onDismiss: () -> Void
    /// Shared so the tint and the verdict labels track the same drag. Held as
    /// @ObservedObject here because this view genuinely must repaint per
    /// frame; DeckView deliberately does not observe it.
    @ObservedObject var dragState: DeckDragState
    let cardAspectRatio: CGFloat
    /// Plain `let`, not `@ObservedObject`: this view must NOT resubscribe
    /// to the controller's ~10Hz time updates (that's VideoTimeLabel's job,
    /// added as a separate observing view below) — only asset.mediaType
    /// switching what's passed to `ShuffleCardRepresentable` is read here.
    let videoController: VideoPlaybackController
    let onVideoRetry: () -> Void
    /// Draws the remote-album accent frame on the card (RemoteDeckStyle).
    let isRemote: Bool
    var resetNonce = 0
    var keepNonce = 0

    var body: some View {
        // Same order as the dimmed peek card below it (aspectRatio, THEN
        // padding): fitting the ratio first and padding second means the
        // 20pt margin comes out of the box the ratio was computed against,
        // so the UIKit representable actually ends up sized/shaped like the
        // 4:5 card. Doing it the other way — padding applied inside this
        // view's body while `.aspectRatio` sat on the call site outside —
        // let the representable size itself off the full, unpadded deck
        // width, so the photo (and its black letterbox) spilled past the
        // card's own rounded rect and the dimmed peek card showed through
        // above/below instead of being covered by opaque black.
        // REMOTE GATE (Live Photo flag): nil phAsset means no Live Photo.
        // A remote video is playable only when the server has the file.
        let isVideo = item.hasPlayableVideo
        ShuffleCardRepresentable(
            image: image,
            isLivePhoto: item.phAsset?.mediaSubtypes.contains(.photoLive) ?? false,
            compareCount: compareGroup?.assets.count,
            cardAspectRatio: cardAspectRatio,
            videoPlayer: isVideo ? videoController.player : nil,
            onCompare: { if let compareGroup { onCompare(compareGroup) } },
            onLongPress: onLongPress,
            showsICloudBadge: showsICloudBadge,
            showsDownloading: showsDownloading,
            deleteBlocked: deleteBlocked,
            onBlockedDelete: onBlockedDelete,
            onDelete: onDelete,
            onKeep: onKeep,
            onDismiss: onDismiss,
            onTranslationChange: { dragState.translation = $0 },
            isRemote: isRemote,
            resetNonce: resetNonce,
            keepNonce: keepNonce
        )
        .aspectRatio(cardAspectRatio, contentMode: .fit)
        // 8pt, not 20pt: the reference app runs its card almost edge to edge
        // (~9pt margin each side). `.aspectRatio(fit)` inside this
        // `maxHeight: .infinity` ZStack already picks whichever of the
        // width- or height-derived box is smaller on its own — no extra
        // GeometryReader math needed, shrinking this padding is enough to
        // let the box grow.
        .padding(.horizontal, 8)
        .overlay(alignment: .bottomLeading) {
            if isVideo {
                VideoTimeLabel(controller: videoController)
            }
        }
        .overlay {
            if isVideo {
                VideoLoadOverlay(controller: videoController, onRetry: onVideoRetry)
            }
        }
    }
}

/// Bridges `PicnicSwipeCard` (UIKit) into the SwiftUI tree. Live-photo badge
/// and Compare pill live as real subviews of the UIKit card itself (see
/// `PicnicSwipeCard`) so they ride along with Shuffle's own transform —
/// nothing here needs to re-derive an offset for them.
private struct ShuffleCardRepresentable: UIViewRepresentable {
    let image: UIImage?
    let isLivePhoto: Bool
    let compareCount: Int?
    let cardAspectRatio: CGFloat
    let videoPlayer: AVPlayer?
    let onCompare: () -> Void
    let onLongPress: () -> Void
    let showsICloudBadge: Bool
    let showsDownloading: Bool
    let deleteBlocked: Bool
    let onBlockedDelete: () -> Void
    let onDelete: () -> Void
    let onKeep: () -> Void
    let onDismiss: () -> Void
    let onTranslationChange: (CGSize) -> Void
    let isRemote: Bool
    var resetNonce = 0
    var keepNonce = 0

    func makeUIView(context: Context) -> PicnicSwipeCard {
        let card = PicnicSwipeCard()
        // Load-bearing: without this the next card mounts with 0 != keepNonce
        // and updateUIView would swipe it away too.
        card.lastKeepNonce = keepNonce
        return card
    }

    func updateUIView(_ card: PicnicSwipeCard, context: Context) {
        card.configure(
            image: image, isLivePhoto: isLivePhoto, compareCount: compareCount, videoPlayer: videoPlayer,
            showsICloudBadge: showsICloudBadge, showsDownloading: showsDownloading,
            deleteBlocked: deleteBlocked, isRemote: isRemote
        )
        card.onBlockedDelete = onBlockedDelete
        card.onCompare = onCompare
        card.onLongPress = onLongPress
        card.onDelete = onDelete
        card.onKeep = onKeep
        card.onDismiss = onDismiss
        card.onTranslationChange = onTranslationChange
        if card.lastResetNonce != resetNonce {
            card.lastResetNonce = resetNonce
            card.snapBackAfterUncommittedSwipe()
        }
        if card.lastKeepNonce != keepNonce {
            card.lastKeepNonce = keepNonce
            // Next turn: onKeep mutates the view model, which SwiftUI forbids
            // from inside a view update.
            DispatchQueue.main.async { card.forceKeep() }
        }
    }

    /// A plain `UIViewRepresentable` reports no size preference of its own,
    /// so the ancestor `.aspectRatio(cardAspectRatio, contentMode: .fit)`
    /// (DeckCard.body above) can't reason about this view's flexibility and
    /// just hands it the full proposed width from the outer `ZStack` —
    /// which is how the top card ended up rendering wider than both its own
    /// 4:5 box and the correctly-boxed peek card behind it (ff5bcca only
    /// reordered the modifiers; it never gave the representable a size
    /// preference to negotiate with). Deriving a fitted size straight from
    /// the proposal using the same `cardAspectRatio` the peek card is
    /// boxed to is what makes both cards agree on one box.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PicnicSwipeCard, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height, width > 0, height > 0 else { return nil }
        if width / height > cardAspectRatio {
            return CGSize(width: height * cardAspectRatio, height: height)
        } else {
            return CGSize(width: width, height: width / cardAspectRatio)
        }
    }
}
