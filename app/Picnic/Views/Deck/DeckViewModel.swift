import SwiftUI
import Photos
import Combine

/// One reversible batch of SortState writes, plus (optionally) the Compare
/// group those writes resolved. A plain swipe (markForDelete/markKept)
/// always pushes a one-element `changes` array, so its own undo behavior is
/// unchanged from before this became a batch type. Compare's confirm is the
/// reason this is a batch at all: it can cue 4+ photos for delete (plus mark
/// one kept) in a single confirm tap, and the old shape — one assetID, one
/// previousState — could only ever describe ONE of those writes. That's why
/// a Compare confirm used to record no undo entry whatsoever (see
/// `markPendingDelete`'s old doc comment, since replaced by
/// `resolveCompareGroup` below): there was no way to push "reverse these 5
/// writes as a unit" onto a stack shaped for exactly 1. `compareGroupID` is
/// nil for a swipe (nothing to un-resolve) and carries the group's id when
/// the batch came from Compare, so `undo()` knows to also call
/// `SortStore.unresolveGroup` and let Compare offer that group again.
struct UndoEntry {
    let id = UUID()
    struct Change {
        let assetID: String
        let previousState: SortState
    }
    let changes: [Change]
    let compareGroupID: String?
    /// Set when this keep came from a crop Save (DeckView auto-keeps a
    /// cropped photo), so undoing the keep also reverts the crop in Photos.
    var cropUndo: CropUndo? = nil
}

/// A crop Save running (or finished) in the background, carried on the undo
/// entry of the keep it triggered. `save` yields how to revert the crop, or
/// nil when nothing was saved (failed, or iOS's modify prompt declined).
/// Undo awaits it, so an undo tapped before the save finished still reverts.
final class CropUndo {
    let assetID: String
    let save: Task<MediaCropper.Restore?, Never>

    init(assetID: String, save: Task<MediaCropper.Restore?, Never>) {
        self.assetID = assetID
        self.save = save
    }
}

@MainActor
final class DeckViewModel: ObservableObject {
    /// SortStore month key and the title shown in the deck header. Local deck:
    /// the month's own key/title. Remote deck: "remote:<albumId>" (never a My
    /// Life month, see SortStore.setState) and the album's name.
    let monthKey: String
    let title: String
    private let sortStore: SortStore
    /// REMOTE GATE: nil for a remote-album deck. Delete and mirror-queue work
    /// is structurally unreachable there — `commitDeletions` and
    /// `toggleFavorite` need these, and a remote deck has none to give them.
    private let photoLibrary: PhotoLibraryService?
    private let mirrorQueue: MirrorQueueStore?
    /// Non-nil exactly when this deck triages a remote Google Photos album.
    private let remote: RemoteAlbumService?
    var isRemote: Bool { remote != nil }

    /// Remote only: the server's own totals (GET /album/:id, then every
    /// POST .../decision response). The "N kept · M left" counter reads this,
    /// never SortStore, because the server is the source of truth.
    @Published private(set) var remoteCounts: RemoteAlbumCounts?
    /// Remote only: last load/decision failure, shown as an alert.
    @Published var remoteError: String?
    /// Remote only: true until the first listing arrives (or fails).
    @Published private(set) var isLoadingRemote = false
    /// Remote only: swipes saved on the phone that the server has not
    /// received yet (made offline). Shown in the banner so it's clear they
    /// still need a connection to count.
    @Published private(set) var remotePendingCount = 0
    /// Remote only: re-sends queued swipes each time the network comes back.
    private var reconnectObserver: AnyCancellable?

    @Published var orderedItems: [DeckItem] { didSet { refresh(follow: nil) } }
    /// Persisted directly via UserDefaults rather than @AppStorage: this
    /// class is a plain ObservableObject (not a View), and @AppStorage's
    /// dynamic-property machinery only works when hosted inside SwiftUI's
    /// View update cycle.
    static let hideSortedDefaultsKey = "deck.hideSorted"
    @Published var hideSorted = UserDefaults.standard.bool(forKey: DeckViewModel.hideSortedDefaultsKey) {
        didSet {
            UserDefaults.standard.set(hideSorted, forKey: DeckViewModel.hideSortedDefaultsKey)
            // Read before refresh: visibleItems/currentIndex still reflect
            // the pre-toggle list at this point in didSet — refresh() is
            // what overwrites them, so the read has to happen first.
            refresh(follow: currentItem?.id)
        }
    }
    static let hideScreenshotsDefaultsKey = "deck.hideScreenshots"
    @Published var hideScreenshots = UserDefaults.standard.bool(forKey: DeckViewModel.hideScreenshotsDefaultsKey) {
        didSet {
            UserDefaults.standard.set(hideScreenshots, forKey: DeckViewModel.hideScreenshotsDefaultsKey)
            refresh(follow: currentItem?.id ?? lastAnchorID)
        }
    }
    /// Pure so it can be unit-tested without a PHAsset. Remote items have no
    /// subtypes and are never screenshots.
    nonisolated static func isShown(subtypes: PHAssetMediaSubtype, hideScreenshots: Bool) -> Bool {
        !(hideScreenshots && subtypes.contains(.photoScreenshot))
    }
    /// Offline-only mode: the deck steps through ONLY items whose full-quality
    /// image is already on this phone (see `LocalAvailability`). Persisted the
    /// same way and for the same reason as `hideSorted`.
    static let offlineOnlyDefaultsKey = "deck.offlineOnly"
    @Published var offlineOnly = UserDefaults.standard.bool(forKey: DeckViewModel.offlineOnlyDefaultsKey) {
        didSet {
            UserDefaults.standard.set(offlineOnly, forKey: DeckViewModel.offlineOnlyDefaultsKey)
            // Same read-before-refresh ordering as hideSorted. Falls back to
            // the last known anchor so toggling on while the current card
            // itself is hidden still lands on the next remaining one.
            refresh(follow: currentItem?.id ?? lastAnchorID)
        }
    }
    /// Loaded-only mode (default ON): local cards whose media is not on the
    /// phone yet are skipped, so the deck never sits on "Downloading from
    /// iCloud". The prefetcher pulls photos and videos ahead so cards turn up.
    /// Remote-album items are exempt: remote videos stream and are never
    /// "available". Unset key means on.
    static let loadedOnlyDefaultsKey = "deck.loadedOnly"
    @Published var loadedOnly = UserDefaults.standard.object(forKey: DeckViewModel.loadedOnlyDefaultsKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(loadedOnly, forKey: DeckViewModel.loadedOnlyDefaultsKey)
            refresh(follow: currentItem?.id ?? lastAnchorID)
        }
    }
    /// Newest-first: the deck walks the month from its latest photo back to
    /// its earliest instead of the default oldest-first. Implemented by
    /// reversing `orderedItems` itself rather than only `visibleItems`, so
    /// every "ahead of the current card" notion (prefetch window, offline
    /// ready count, "Mark sorted till here", reanchoring) follows the order
    /// the user is actually swiping in. Persisted the same way as `hideSorted`.
    static let newestFirstDefaultsKey = "deck.newestFirst"
    @Published var newestFirst = UserDefaults.standard.bool(forKey: DeckViewModel.newestFirstDefaultsKey) {
        didSet {
            UserDefaults.standard.set(newestFirst, forKey: DeckViewModel.newestFirstDefaultsKey)
            orderedItems.reverse()
            // Toggling the order jumps to the START of the new order (the
            // newest photo for newest-first, the oldest otherwise). It used to
            // stay on the current card, which left the user swiping all the
            // way back to reach the newest photos they flipped the order for.
            // Following orderedItems.first (not just currentIndex = 0) also
            // covers a newest photo hidden by a filter: reanchor lands on the
            // first visible card after it in the new order.
            refresh(follow: orderedItems.first?.id)
        }
    }
    /// What is downloaded, as far as probing and prefetching have found out.
    /// Owned here (not by the view) so `refresh` can read it and so unit tests
    /// can inject answers with `availability.markAvailable`.
    let availability = LocalAvailability()
    /// The last card the deck was actually pointing at. When offline-only
    /// empties the deck `currentItem` is nil, and without this the first item
    /// that probing then confirms would be wherever index 0 falls, not near
    /// the card the user was on.
    private var lastAnchorID: String?
    @Published var currentIndex = 0
    /// Trims saved this session, by DeckItem id. The server listing is the
    /// source of truth (`RemoteAlbumItem.trim`), but the in-memory items are
    /// immutable snapshots, so a save is overlaid here until the next
    /// `loadRemote` replaces the snapshot (which then already carries it).
    private var remoteTrimOverrides: [String: RemoteTrim] = [:]
    /// Swipe-left cues — a CUE ONLY. Nothing is deleted until commitDeletions()
    /// runs, which is only reachable from the explicit X-button tap.
    /// `private(set)`, not independently mutated: every write used to be a
    /// direct `.insert`/`.remove`/`.removeAll` at each call site, which is
    /// how this drifted out of sync with SortStore (the actual persisted
    /// source — see `marks` and `refresh(follow:)` below, which is now the
    /// only place this Set is written). Still a stored Set, not a computed
    /// property: DeckView's body reads `.count` on every render, and a
    /// per-render rebuild over hundreds of assets is exactly the cost
    /// `visibleItems` below already exists to avoid.
    @Published private(set) var pendingDeleteIDs: Set<String> = []
    @Published var undoStack: [UndoEntry] = []
    @Published var favoritedOverrides: [String: Bool] = [:]
    @Published var isCommitting = false
    @Published var commitError: String?

    /// Fired synchronously, in the same call as `currentIndex` moving forward
    /// (by one, or more when offline skipping passes videos; see `advance()`), so the view can promote its already
    /// -loaded next-image into current-image before any async reload runs.
    /// Without this the new card mounts showing the OLD `currentImage` until
    /// `loadCurrentImage()`'s await returns — a ~0.1s flicker of the wrong
    /// photo.
    var onAdvance: (() -> Void)?

    /// What the offline video-skip did, for the view to toast.
    enum VideoSkip: Equatable {
        case skipped(count: Int)
        case onlyVideosLeft
    }
    /// Fired when an offline swipe passed over video cards (or found only
    /// videos ahead). Never fires online.
    var onVideoSkip: ((VideoSkip) -> Void)?
    /// Videos are left alone offline (big iCloud downloads that can't
    /// complete), so natural advancement and "mark sorted up to here" bypass
    /// them. A closure rather than a direct singleton read so tests can pin it.
    var isOffline: () -> Bool = { !Connectivity.shared.isOnline }

    private func isVideo(_ item: DeckItem) -> Bool {
        // Remote items have no phAsset and are never videos.
        item.phAsset?.mediaType == .video
    }

    /// `knownOnDevice`: ids the caller already knows are on the phone (the My
    /// Life grid passes the same set its offline counts come from), so offline
    /// mode shows them on the first frame instead of waiting on the probe.
    init(month: MonthBucket, sortStore: SortStore, photoLibrary: PhotoLibraryService, mirrorQueue: MirrorQueueStore,
         knownOnDevice: Set<String> = []) {
        self.monthKey = month.key
        self.title = month.title
        self.sortStore = sortStore
        self.photoLibrary = photoLibrary
        self.mirrorQueue = mirrorQueue
        self.remote = nil
        // MonthBucket assets are oldest-first (PhotoLibraryService fetches
        // ascending by creationDate). Reads the default directly because
        // `self.newestFirst` can't be read before every stored property is
        // initialized, and orderedItems is one of them.
        let items = month.assets.map(DeckItem.local)
        let newestFirst = UserDefaults.standard.bool(forKey: Self.newestFirstDefaultsKey)
        self.orderedItems = newestFirst ? items.reversed() : items
        wireAvailability()
        // Before the first refresh, so offline-only's first visible list already has them.
        availability.seed(knownOnDevice)
        // didSet doesn't fire for assignments inside init, so seed it here.
        // This is also what makes pendingDeleteIDs (and every other mark)
        // survive relaunch for free: refresh() derives them from
        // sortStore.state(for:), which is backed by SwiftData, not from any
        // separately-seeded in-memory state that could fall out of sync
        // with it the way pendingDeleteIDs used to before this redesign.
        refresh(follow: nil)
    }

    /// Remote-album deck. Starts empty (`isLoadingRemote`) until `loadRemote()`
    /// delivers the listing; no PhotoLibraryService / MirrorQueueStore is
    /// accepted at all (see the REMOTE GATE note on those properties).
    init(remoteAlbum: RemoteAlbumService, title: String, sortStore: SortStore) {
        self.monthKey = SortStore.remoteMonthKeyPrefix + remoteAlbum.albumId
        self.title = title
        self.sortStore = sortStore
        self.photoLibrary = nil
        self.mirrorQueue = nil
        self.remote = remoteAlbum
        self.orderedItems = []
        self.isLoadingRemote = true
        wireAvailability()
        refresh(follow: nil)
        // dropFirst: the current value is replayed on subscribe, and the
        // deck's own loadRemote() already flushes on open.
        reconnectObserver = Connectivity.shared.$epoch.dropFirst().sink { [weak self] _ in
            Task { await self?.flushRemotePending() }
        }
    }

    private func wireAvailability() {
        availability.onChange = { [weak self] in self?.availabilityChanged() }
    }

    /// How long availability events are batched before the deck re-derives.
    /// A guess, not a measurement. Without it every finished prefetch ran a
    /// full-month refresh on the main thread, and each refresh changed the
    /// visible count, which re-centered the prefetcher, which finished more
    /// downloads: a feedback loop that starved the main thread (deck could not
    /// be dismissed). Tests shorten it.
    static var availabilityCoalesceInterval: Duration = .milliseconds(250)
    private var availabilityRefreshTask: Task<Void, Never>?
    #if DEBUG
    private(set) var refreshCount = 0
    private(set) var groupsComputeCount = 0
    #endif

    /// The set of downloaded items grew (probe flush or finished prefetch).
    /// Re-derive the visible list only when offline-only is filtering by it;
    /// otherwise just republish so the "N ready offline" count updates.
    /// Coalesced: at most one pass per `availabilityCoalesceInterval`, with
    /// `follow` resolved when the pass runs so the deck stays on the card the
    /// user is looking at while items appear around it.
    private func availabilityChanged() {
        guard availabilityRefreshTask == nil else { return }
        availabilityRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: Self.availabilityCoalesceInterval)
            guard let self else { return }
            availabilityRefreshTask = nil
            if offlineOnly || loadedOnly {
                refresh(follow: currentItem?.id ?? lastAnchorID)
            } else {
                objectWillChange.send()
            }
        }
    }

    /// Seeds known on-device ids after init (remote decks, tests) and
    /// re-derives at once, without the coalesced wait a probe answer takes.
    func seedAvailable(_ ids: Set<String>) {
        availability.seed(ids)
        refresh(follow: currentItem?.id ?? lastAnchorID)
    }

    /// Probes every item for local availability, nearest the current card
    /// first. Long-running and cancellable; the view runs it only while
    /// offline-only is on or the filter popover (which shows the ready count)
    /// is open, since each probe decodes a screen-size image.
    func probeAvailability() async {
        HangRecorder.shared.mark("deck.probeAvailability")
        let anchor = currentItem.flatMap { item in orderedItems.firstIndex { $0.id == item.id } } ?? 0
        await availability.probe(items: orderedItems, startIndex: anchor, reportMonthKey: remote == nil ? monthKey : nil,
                                     deckContext: { [weak self] in self?.probeDeckContext() })
    }

    /// Diagnostic snapshot for the offline-probe report (see ProbeDeckContext).
    private func probeDeckContext() -> ProbeDeckContext {
        var unsorted = 0, sorted = 0, screenshots = 0, videos = 0, unsortedNonShot = 0
        for item in orderedItems where availability.isAvailable(item.id) {
            let isUnsorted = (marks[item.id] ?? .unsorted) == .unsorted
            let isShot = item.phAsset?.mediaSubtypes.contains(.photoScreenshot) ?? false
            if isUnsorted { unsorted += 1 } else { sorted += 1 }
            if isShot { screenshots += 1 }
            if item.phAsset?.mediaType == .video { videos += 1 }
            if isUnsorted && !isShot { unsortedNonShot += 1 }
        }
        return ProbeDeckContext(
            orderedCount: orderedItems.count, visibleCount: visibleItems.count, currentIndex: currentIndex,
            hideSorted: hideSorted, hideScreenshots: hideScreenshots, offlineOnly: offlineOnly, loadedOnly: loadedOnly,
            availableUnsorted: unsorted, availableSorted: sorted, availableScreenshots: screenshots,
            availableVideos: videos, availableUnsortedNonScreenshot: unsortedNonShot)
    }

    /// Unsorted, downloaded items after the current card in month order: the
    /// swipes the user could do right now with no network. Counts from the
    /// last known anchor when the current card is hidden by the filter.
    var offlineReadyAhead: Int {
        let anchorID = currentItem?.id ?? lastAnchorID
        let start = anchorID.flatMap { id in orderedItems.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0
        return orderedItems[start...].reduce(0) { count, item in
            (marks[item.id] ?? .unsorted) == .unsorted && availability.isAvailable(item.id) ? count + 1 : count
        }
    }

    /// What `DeckPrefetcher` should window over: the month's UNSORTED items in
    /// month order, plus the position of the current card in that list. NOT
    /// `visibleItems`: with offline-only on, that list drops exactly the
    /// undownloaded items the prefetcher exists to fetch. `anchor` is the
    /// current card's index, or, when the current card is itself sorted (or
    /// absent), the index of the last unsorted item before it (-1 if none) so
    /// the window still starts at the first unsorted item after it.
    var prefetchSource: (items: [DeckItem], anchor: Int) {
        let anchorID = currentItem?.id ?? lastAnchorID
        let anchorOrdered = anchorID.flatMap { id in orderedItems.firstIndex { $0.id == id } } ?? 0
        var items: [DeckItem] = []
        var anchor = -1
        for (i, item) in orderedItems.enumerated() where (marks[item.id] ?? .unsorted) == .unsorted {
            if i <= anchorOrdered { anchor = items.count }
            items.append(item)
        }
        return (items, anchor)
    }

    /// Opens on the first undecided item so a resumed triage continues where
    /// it left off. Failure is surfaced via `remoteError`, not retried.
    ///
    /// Stale-while-revalidate: when a listing was saved, the deck shows it
    /// FIRST (before the flush and the fetch), so a weak connection never
    /// leaves the deck empty behind a spinner. Without it `orderedItems` stays
    /// empty until the fetch's 30s timeout, so the ready-offline count reads 0
    /// and the prefetcher has nothing to window over even though the disk
    /// cache already holds the images. The server's answer then replaces it,
    /// keeping the card the user is on (they may have swiped during the fetch).
    ///
    /// Offline: queued swipes are sent first (so the listing already includes
    /// them). With the server unreachable the deck stays on the saved
    /// listing. That listing predates swipes made since it was saved,
    /// so there SortStore wins over the listing's decision (SortStore holds
    /// every swipe made on this phone, sent or queued) and the counter is
    /// recounted from the merged states. Online, swipes still queued (flush
    /// stopped partway) are laid over the server's states and counts, or the
    /// deck would show them undecided again until they're sent.
    func loadRemote() async {
        guard let remote else { return }
        HangRecorder.shared.mark("loadRemote.start")
        isLoadingRemote = true
        defer { isLoadingRemote = false; HangRecorder.shared.mark("loadRemote.end") }
        do {
            let cached = try remote.cachedSnapshot()
            var landedOn: String?
            if let cached {
                try applyRemote(cached, isCached: true, keepCurrentCard: false)
                landedOn = currentItem?.id
                isLoadingRemote = false
            }
            await flushRemotePending()
            HangRecorder.shared.mark("loadRemote.flushed")
            let (snapshot, isCached) = try await remote.load()
            HangRecorder.shared.mark("loadRemote.loaded \(snapshot.items.count) cached=\(isCached)")
            // Unreachable: load() handed back the same saved listing we are
            // already showing, so re-applying would only reset the user's card.
            if isCached && cached != nil { return }
            // Only a card the user moved to during the fetch is kept. Still on the
            // card the saved listing landed on, the server answer re-lands on the
            // first undecided item, which is where a rejected swipe resurfaces.
            try applyRemote(snapshot, isCached: isCached,
                            keepCurrentCard: cached != nil && currentItem?.id != landedOn)
        } catch {
            remoteError = "\(error)"
        }
    }

    /// Makes `snapshot` the deck. The server is the source of truth: every
    /// item's SortStore entry is OVERWRITTEN from the server's decision
    /// (including back to .unsorted), so a stale local cache (e.g. the album
    /// was reset server-side) can never hide an undecided item. A saved
    /// (`isCached`) listing is the exception, see `loadRemote`.
    /// `keepCurrentCard`: stay on the card being viewed if the listing still
    /// has it, instead of jumping to the first undecided one.
    private func applyRemote(_ snapshot: RemoteAlbumSnapshot, isCached: Bool, keepCurrentCard: Bool) throws {
        guard let remote else { return }
        let viewing = keepCurrentCard ? currentItem?.id : nil
        var counts = snapshot.counts
        if isCached {
            var keep = 0, skip = 0
            var seeds: [(id: String, state: SortState)] = []
            for item in snapshot.items {
                let local = sortStore.state(forID: item.id)
                let state = local == .unsorted ? Self.sortState(item.decision) : local
                seeds.append((item.id, state))
                if state == .kept { keep += 1 } else if state == .skipped { skip += 1 }
            }
            // One batched write, not setState per item: see seedStates.
            sortStore.seedStates(seeds, monthKey: monthKey)
            counts = RemoteAlbumCounts(total: snapshot.items.count, keep: keep, skip: skip,
                                       undecided: snapshot.items.count - keep - skip,
                                       downloaded: snapshot.counts.downloaded)
        } else {
            // Server states, then still-queued swipes on top (later pairs
            // win in seedStates). One batched write: see seedStates.
            var seeds = snapshot.items.map { (id: $0.id, state: Self.sortState($0.decision)) }
            let byKey = Dictionary(uniqueKeysWithValues: snapshot.items.map { ($0.mediaKey, $0) })
            for entry in try remote.pending() {
                guard let item = byKey[entry.mediaKey] else { continue }
                seeds.append((item.id, Self.sortState(entry.decision)))
                counts = counts.applying(entry.decision, replacing: item.decision)
            }
            sortStore.seedStates(seeds, monthKey: monthKey)
        }
        HangRecorder.shared.mark("loadRemote.seeded")
        remoteCounts = counts
        remoteTrimOverrides = [:]
        // orderedItems' didSet runs refresh(), which rebuilds visibleItems
        // (honoring hideSorted); the index below is into THAT list.
        let items = snapshot.items.map(DeckItem.remote)
        orderedItems = newestFirst ? items.reversed() : items
        currentIndex = viewing.flatMap { id in visibleItems.firstIndex { $0.id == id } }
            ?? visibleItems.firstIndex { sortStore.state(forID: $0.id) == .unsorted } ?? 0
    }

    private static func remoteDecision(_ state: SortState) -> RemoteDecision? {
        switch state {
        case .kept: return .keep
        case .skipped: return .skip
        default: return nil
        }
    }

    private static func sortState(_ decision: RemoteDecision?) -> SortState {
        switch decision {
        case .keep: return .kept
        case .skip: return .skipped
        case nil: return .unsorted
        }
    }

    /// Sends swipes queued while offline (on open, on every reconnect, and
    /// after any online swipe succeeds, which covers a server that was down
    /// while the phone stayed online: no reconnect event fires for that).
    /// Once the queue is empty the server's counts replace the local
    /// estimate (while some are still queued, the server's counts would
    /// leave those out). If the server rejected any, the listing is reloaded
    /// so their states and the counter come back from server truth, with the
    /// error shown, the same outcome as a failed online swipe.
    func flushRemotePending() async {
        guard let remote, !isFlushingRemote else { return }
        // Guards against the open-time flush and a reconnect flush running
        // at once and POSTing the same entry twice.
        isFlushingRemote = true
        defer { isFlushingRemote = false }
        var rejectedMessages: [String] = []
        do {
            guard try !remote.pending().isEmpty else { return remotePendingCount = 0 }
            let (counts, rejected) = try await remote.flushPending()
            let after = try remote.pending()
            remotePendingCount = after.count
            if let counts, after.isEmpty { remoteCounts = counts }
            rejectedMessages = rejected.map(\.message)
        } catch {
            remoteError = "Couldn't send saved swipes: \(error)"
        }
        guard !rejectedMessages.isEmpty else { return }
        isFlushingRemote = false  // loadRemote flushes again (now without the rejected ones)
        await loadRemote()
        remoteError = rejectedMessages.joined(separator: "\n")
    }
    private var isFlushingRemote = false

    /// The saved kept-range of a remote video (this session's save, else the
    /// server's), nil when untrimmed or not a remote video.
    func remoteTrim(for item: DeckItem) -> RemoteTrim? {
        remoteTrimOverrides[item.id] ?? item.remoteItem?.trim
    }

    /// Optimistically remembers a remote video's kept range, then POSTs it.
    /// The override is set BEFORE the await so reopening the trim bar while
    /// the request is in flight already shows the new range. If the server
    /// refuses, the override rolls back to what was saved before (not nil: an
    /// earlier successful trim this session must survive a later failed one),
    /// the error goes to `remoteError`, and false tells the deck to drop its
    /// preview back to the saved range.
    func saveRemoteTrim(_ trim: RemoteTrim, on item: DeckItem) async -> Bool {
        guard let remote, let remoteItem = item.remoteItem else { return false }
        let previous = remoteTrimOverrides[item.id]
        remoteTrimOverrides[item.id] = trim
        do {
            try await remote.saveTrim(mediaKey: remoteItem.mediaKey, trim)
            return true
        } catch {
            remoteTrimOverrides[item.id] = previous
            remoteError = "Couldn't save trim: \(error)"
            return false
        }
    }

    /// Stored, not computed. The deck's view body reads this several times per
    /// evaluation (stack peek, current card, filmstrip, position label), so as
    /// a computed property it re-filtered the entire month's assets on every
    /// one of those reads. Recomputed only when an input actually changes.
    @Published private(set) var visibleItems: [DeckItem] = []

    /// assetLocalIdentifier → the compare group it belongs to. Built with
    /// visibleItems because clustering the entire list on each lookup was a
    /// cost the deck paid per card change.
    @Published private(set) var groupByAssetID: [String: CompareGroup] = [:]
    private var groupsKeyIDs: [String]?

    /// One derived snapshot of every asset's SortStore state, rebuilt in the
    /// same place as everything downstream of it (see `refresh(follow:)`).
    /// Before this redesign, "is this marked" had two independent sources —
    /// this dictionary's job was split between the `pendingDeleteIDs` Set
    /// (X badge) and live `sortStore.state(for:)` reads (checkmark badge and
    /// filter), which could disagree whenever a call site updated one but
    /// not the other. `sortStore.state(for:)` already returns `.unsorted`
    /// for an asset with no record, so every key here always resolves to a
    /// real state — no separate "absent means unsorted" branch is needed at
    /// any read site.
    @Published private(set) var marks: [String: SortState] = [:]

    /// How many items are unsorted, kept in step with `marks`. Exists so the
    /// view can key the prefetch task on it cheaply: sorting a card changes
    /// the unsorted list the prefetcher windows over even when `visibleItems`
    /// and `currentIndex` do not move (hideSorted off, swipe at the last card).
    @Published private(set) var unsortedCount = 0

    /// The single choke point for every mutation that can change what's
    /// sorted, what's visible, or which photo the deck is pointing at.
    /// Replaces the scattered `recomputeVisibleAssets()` calls that used to
    /// sit next to each mutation — missing one of those (or, as in the old
    /// `undo()`, calling one against marks that hadn't been written to
    /// SortStore yet) is exactly how stale-filmstrip and empty-deck bugs
    /// shipped. Every mutating method below calls this exactly once, after
    /// writing to SortStore. `follow` is the identifier of the asset the
    /// deck should try to keep showing (nil just clamps currentIndex back
    /// into range instead) — see `reanchorCurrentIndex(toFollow:)`.
    private func refresh(follow assetID: String?) {
        HangRecorder.shared.mark("deck.refresh \(orderedItems.count)")
        defer { HangRecorder.shared.mark("deck.refresh.end") }
        #if DEBUG
        refreshCount += 1
        #endif
        // Remember where the user was BEFORE the filters possibly empty the deck
        // (see lastAnchorID); the post-reanchor update below only runs when a
        // current card survives.
        if let assetID { lastAnchorID = assetID }
        marks = Dictionary(uniqueKeysWithValues: orderedItems.map {
            ($0.id, sortStore.state(forID: $0.id))
        })
        pendingDeleteIDs = Set(marks.filter { $0.value == .markedForDelete }.keys)
        unsortedCount = marks.values.reduce(0) { $1 == .unsorted ? $0 + 1 : $0 }

        // hideSorted is an "anything marked" filter, not a "hide kept"
        // filter: from the user's perspective any non-.unsorted photo is
        // sorted, so ANY mark — kept or X'd — drops it out of the deck and
        // filmstrip when the toggle is on. With the toggle off, marked
        // photos stay visible (with their badge) so they're still
        // reviewable/undoable up until an explicit commit.
        //
        // offlineOnly is a second, independent filter: an item not CONFIRMED
        // downloaded is hidden (unprobed counts as not downloaded, so the
        // deck can never show a card that would load blank). It does not
        // touch `marks`, `pendingDeleteIDs` or Compare groups below, so no
        // sort or delete state depends on what is downloaded.
        let hideScreenshots = hideScreenshots
        visibleItems = orderedItems.filter { item in
            (!hideSorted || (marks[item.id] ?? .unsorted) == .unsorted)
                && Self.isShown(subtypes: item.phAsset?.mediaSubtypes ?? [], hideScreenshots: hideScreenshots)
                && (!offlineOnly || availability.isAvailable(item.id))
                && (!loadedOnly || availability.isAvailable(item.id))
        }

        // Grouped over orderedItems, NOT visibleItems: a burst is defined by
        // when the photos were taken, not by how far through sorting you are.
        // Building this from the filtered list meant that with hideSorted on,
        // a burst of 4 where 2 were already sorted presented as a 2-photo
        // group — or stopped offering Compare at all, since a group needs
        // more than one member — so the comparison silently lost the very
        // photos you were comparing against. Compare deliberately shows every
        // member including filtered ones (CompareView renders
        // `viewModel.group.assets` directly), and this is what makes that
        // whole. hideSorted still governs what the DECK steps through; it
        // just no longer redefines what a group is.
        //
        // REMOTE GATE (compare groups): GroupingService clusters PHAssets and
        // CompareView renders them through PhotoKit, so only local items take
        // part; a remote deck gets an empty lookup and never offers Compare.
        // Recomputed only when the id list changes: the clustering sorts the
        // whole month, and availability-only refreshes never change it.
        let orderedIDs = orderedItems.map(\.id)
        if orderedIDs != groupsKeyIDs {
            #if DEBUG
            groupsComputeCount += 1
            #endif
            groupsKeyIDs = orderedIDs
            groupsTask?.cancel()
            let assets = orderedItems.compactMap(\.phAsset)
            assignGroups(for: assets)
            startFeaturePrints(for: assets)
        }

        reanchorCurrentIndex(toFollow: assetID)
        if let current = currentItem { lastAnchorID = current.id }
    }

    // Compare grouping follows visual similarity of adjacent photos
    // (GroupingService). The synchronous pass above only sees feature prints
    // already in memory, so a revisited month groups instantly; the task below
    // computes the missing ones and regroups as they arrive.
    private var groupsTask: Task<Void, Never>?
    private var featurePrintsDone = 0

    private func assignGroups(for assets: [PHAsset]) {
        var lookup: [String: CompareGroup] = [:]
        for group in GroupingService.groups(in: assets, distance: FeaturePrintStore.shared.cachedDistance) {
            for member in group.assets {
                lookup[member.localIdentifier] = group
            }
        }
        groupByAssetID = lookup
    }

    private func startFeaturePrints(for assets: [PHAsset]) {
        guard assets.count > 1, !GroupingService.timeOnlySeededGrouping else { return }
        // Nearest the current card first, wrapping round, so the photos being
        // looked at group before the far end of the month.
        let currentID = currentItem?.id
        let start = assets.firstIndex { $0.localIdentifier == currentID } ?? 0
        let ordered = Array(assets[start...] + assets[..<start])
        featurePrintsDone = 0
        let monthKey = monthKey
        groupsTask = Task { [weak self] in
            await FeaturePrintStore.shared.prepare(ordered) {
                Task { @MainActor [weak self] in self?.featurePrintFinished() }
            }
            // Upload BEFORE the cancel/self guard, with whatever pairs are
            // scored so far. It used to sit after `guard !Task.isCancelled,
            // let self`, and only once per month per launch: closing the deck
            // before the whole month was scored (self gone) or any id-list
            // change (cancel) meant nothing was ever sent, so the similarity
            // reviewer stayed empty (phone, 2026-12-12). `sendIfGrown` re-sends
            // whenever more pairs are scored than last time.
            CompareDistanceReport.sendIfGrown(monthKey: monthKey, assets: assets)
            guard !Task.isCancelled, let self else { return }
            self.assignGroups(for: self.orderedItems.compactMap(\.phAsset))
        }
    }

    private func featurePrintFinished() {
        featurePrintsDone += 1
        if featurePrintsDone % 25 == 0 { assignGroups(for: orderedItems.compactMap(\.phAsset)) }
    }

    /// Replaces a local deck's items with a fresh PhotoKit fetch of its month
    /// (`items` oldest-first, as MonthBucket holds them), keeping the user on
    /// the card they were looking at. Without this an open deck is a snapshot
    /// from when it opened: the app auto-reopens the last month on launch and
    /// iOS keeps it suspended for days, so photos taken since never appeared.
    /// No-op when the set and order of ids is unchanged, so a foreground
    /// refresh with nothing new doesn't rebuild Compare groups.
    func applyLibraryItems(_ items: [DeckItem]) {
        let ordered = newestFirst ? Array(items.reversed()) : items
        guard ordered.map(\.id) != orderedItems.map(\.id) else { return }
        // Captured before the assignment: orderedItems' didSet refreshes with
        // no anchor, which only clamps currentIndex onto whatever photo now
        // sits at the old index (shifted by every newly inserted photo).
        let anchor = currentItem?.id ?? lastAnchorID
        orderedItems = ordered
        refresh(follow: anchor)
    }

    /// Swaps in a freshly fetched PHAsset after an edit saved from the deck
    /// (crop). A PHAsset object is a snapshot: image requests made with the
    /// pre-edit object kept returning the pre-edit picture (test54 caught the
    /// card still showing the uncropped photo). Same position, same id, so
    /// currentIndex and every SortStore mark are untouched.
    func replaceAsset(_ asset: PHAsset) {
        guard let index = orderedItems.firstIndex(where: { $0.id == asset.localIdentifier }) else { return }
        orderedItems[index] = .local(asset)
    }

    var currentItem: DeckItem? {
        guard visibleItems.indices.contains(currentIndex) else { return nil }
        return visibleItems[currentIndex]
    }

    /// Keeps the deck showing the same photo across a hideSorted toggle when
    /// that photo is still visible, and lands on the next remaining one
    /// (by original month order, not raw array index) when it isn't —
    /// e.g. turning hideSorted on while sitting on a kept photo. Reusing the
    /// old numeric currentIndex directly into the now-shorter array was the
    /// bug: any kept photo sitting BEFORE the current one shifted every
    /// later index down by one, which silently skipped past still-unsorted
    /// photos instead of landing on the very next one.
    private func reanchorCurrentIndex(toFollow assetID: String?) {
        guard let assetID else {
            currentIndex = min(currentIndex, max(0, visibleItems.count - 1))
            return
        }
        if let newIndex = visibleItems.firstIndex(where: { $0.id == assetID }) {
            currentIndex = newIndex
            return
        }
        guard let orderedIndex = orderedItems.firstIndex(where: { $0.id == assetID }) else {
            currentIndex = min(currentIndex, max(0, visibleItems.count - 1))
            return
        }
        let orderedIndexByID = Dictionary(uniqueKeysWithValues: orderedItems.enumerated().map { ($1.id, $0) })
        currentIndex = visibleItems.firstIndex { item in
            (orderedIndexByID[item.id] ?? Int.max) >= orderedIndex
        } ?? max(0, visibleItems.count - 1)
    }

    /// REMOTE GATE (favorite): PhotoKit's favorite flag only exists on a
    /// PHAsset; a remote item is never favorited.
    func isFavorite(_ item: DeckItem) -> Bool {
        guard let asset = item.phAsset else { return false }
        return favoritedOverrides[item.id] ?? asset.isFavorite
    }

    func toggleFavorite(_ item: DeckItem) async {
        // Remote items (and a remote deck, which has no photoLibrary) have
        // nothing to favorite; DeckView also hides the button.
        guard let asset = item.phAsset, let photoLibrary else { return }
        let newValue = !isFavorite(item)
        do {
            try await photoLibrary.setFavorite(asset, isFavorite: newValue)
            favoritedOverrides[item.id] = newValue
        } catch {
            commitError = "\(error)"
        }
    }

    func shuffle() {
        orderedItems.shuffle()
        currentIndex = 0
    }

    /// Swipe left: mark for delete. This is a CUE ONLY (SPEC.md interaction
    /// semantics #1) — the X commit button performs the real PhotoKit delete.
    func markForDelete() {
        guard let item = currentItem else { return }
        // REMOTE GATE (delete): in a remote deck a left swipe is a "skip"
        // decision POSTed to the server and NOTHING else — never
        // .markedForDelete, never a PhotoKit delete, never a mirror job.
        if item.isRemote {
            decideRemote(.skip, on: item)
            return
        }
        undoStack.append(UndoEntry(
            changes: [.init(assetID: item.id, previousState: sortStore.state(forID: item.id))],
            compareGroupID: nil
        ))
        sortStore.setState(.markedForDelete, forID: item.id, monthKey: monthKey)
        // follow: nil, not this asset's ID: when hideSorted filters it out,
        // reanchorCurrentIndex's nil branch just clamps currentIndex into
        // the (now shorter) range instead of trying to keep showing an
        // asset that's meant to disappear. That clamp is also what fixes
        // the empty-deck bug (D2): if this was the LAST visible asset,
        // currentIndex would otherwise sit one past the end and
        // `currentItem` would go nil, flipping the deck to its "All
        // sorted" empty state while unsorted photos remain.
        refresh(follow: nil)
        // With hideSorted off (or this photo not the one hidden), the next
        // photo hasn't slid into this slot yet, so it's still safe — and
        // necessary — to advance explicitly. When hideSorted DID remove
        // this asset, the next photo already occupies currentIndex (or the
        // refresh above just clamped onto it), so this check correctly
        // skips a redundant advance that would otherwise double-skip.
        advanceOrSettle(afterSwipeOf: item)
    }

    /// Compare's confirm: the deck's single choke point for everything one
    /// Compare resolution writes — every rejected member cued for delete,
    /// the accepted member (if any) marked kept, and the group itself marked
    /// resolved — captured into exactly ONE undo batch. Previously
    /// (`markPendingDelete`, this method's old name/shape) this only handled
    /// the cued assets and deliberately skipped the undo stack entirely,
    /// while CompareViewModel wrote the kept photo's SortState directly —
    /// two separate mutation paths, neither undoable, for what the user
    /// experiences as a single action. That made Compare's confirm the
    /// least reversible action in the app (it can cue 4+ photos at once) and
    /// also the one action with NO undo at all. Routing both writes through
    /// here — the same choke point the swipe paths above already use — is
    /// what lets `undo()` reverse a whole resolution in one tap, and what
    /// keeps every SortState write behind this single source of truth (the
    /// same rule `refresh(follow:)`'s doc comment establishes).
    func resolveCompareGroup(toDelete: [PHAsset], keeping kept: [PHAsset], groupID: String) {
        // REMOTE GATE (compare): only reachable from CompareView, which a
        // remote deck never presents (groupByAssetID is empty there).
        precondition(!isRemote, "Compare is local-only")
        // Captured before the marks (and therefore visibleItems) change:
        // if the batch includes assets sitting before currentIndex, letting
        // those disappear under hideSorted shifts every later index down —
        // reanchoring by this identity is what keeps the deck showing the
        // same photo instead of silently jumping to a neighbor.
        let previousItemID = currentItem?.id
        var changes: [UndoEntry.Change] = []
        for asset in toDelete {
            // Previous state read BEFORE the write, same as every other
            // undo-recording call site — reading it after would just record
            // "was already markedForDelete" for everything.
            changes.append(.init(assetID: asset.localIdentifier, previousState: sortStore.state(for: asset)))
            sortStore.setState(.markedForDelete, for: asset, monthKey: monthKey)
        }
        for asset in kept {
            changes.append(.init(assetID: asset.localIdentifier, previousState: sortStore.state(for: asset)))
            sortStore.setState(.kept, for: asset, monthKey: monthKey)
        }
        undoStack.append(UndoEntry(changes: changes, compareGroupID: groupID))
        sortStore.markGroupResolved(groupID)
        refresh(follow: previousItemID)
    }

    /// Swipe right: keep. No PhotoKit action needed — nothing is deleted.
    func isKept(_ item: DeckItem) -> Bool {
        marks[item.id] == .kept
    }

    /// Drives the filmstrip's red X. Both left-swipe states count: a local
    /// photo's `.markedForDelete` and a remote album item's `.skipped`. The
    /// filmstrip used to read `pendingDeleteIDs` alone, which deliberately
    /// leaves out `.skipped` (it feeds the PhotoKit commit), so every skipped
    /// Oliver! album photo showed no badge at all (owner's report, Dec 2026).
    func isRejected(_ item: DeckItem) -> Bool {
        let state = marks[item.id]
        return state == .markedForDelete || state == .skipped
    }

    /// `cropUndo`: the crop Save that triggered this keep, if any; it rides
    /// on the undo entry so `undo()`'s caller can revert the crop too.
    func markKept(cropUndo: CropUndo? = nil) {
        guard let item = currentItem else { return }
        // Remote: right swipe is a "keep" decision POSTed to the server (the
        // server CLI downloads kept items later). Nothing local to do.
        if item.isRemote {
            decideRemote(.keep, on: item)
            return
        }
        undoStack.append(UndoEntry(
            changes: [.init(assetID: item.id, previousState: sortStore.state(forID: item.id))],
            compareGroupID: nil,
            cropUndo: cropUndo
        ))
        sortStore.setState(.kept, forID: item.id, monthKey: monthKey)
        // See markForDelete()'s comment: follow: nil clamps currentIndex
        // into range, which both keeps a hideSorted-filtered photo's next
        // neighbor in place AND fixes the empty-deck bug (D2) when this was
        // the last visible photo.
        refresh(follow: nil)
        // When hideSorted filtered this photo out, the slot at currentIndex is
        // already occupied by the next photo, so advancing again would skip
        // one.
        advanceOrSettle(afterSwipeOf: item)
    }

    /// Remote-album swipe: writes the SortStore cache optimistically, pushes
    /// an undo entry, advances like a local swipe, and sends the decision
    /// (`sendRemote`).
    private func decideRemote(_ decision: RemoteDecision, on item: DeckItem) {
        guard remote != nil, item.remoteItem != nil else { return }
        let previous = sortStore.state(forID: item.id)
        let entry = UndoEntry(changes: [.init(assetID: item.id, previousState: previous)], compareGroupID: nil)
        undoStack.append(entry)
        sortStore.setState(Self.sortState(decision), forID: item.id, monthKey: monthKey)
        refresh(follow: nil)
        if visibleItems.indices.contains(currentIndex), visibleItems[currentIndex].id == item.id {
            advance()
        }
        sendRemote(decision, for: item, replacing: previous) { [weak self] in
            self?.undoStack.removeAll { $0.id == entry.id }
        }
    }

    /// POSTs a remote decision (nil = back to undecided, from an undo). If
    /// the server is unreachable the decision goes to the durable outbox and
    /// is sent on reconnect (`flushRemotePending`). If the server ANSWERS
    /// with an error the cache goes back to `previous` and the deck to that
    /// item, with the error in `remoteError` (an alert): the server is the
    /// source of truth, so the UI must not keep a decision it refused.
    /// `onRevert` undoes the caller's undo-stack change. Sends run one after
    /// another so an undo can never reach the server before the swipe it
    /// reverses.
    private func sendRemote(_ decision: RemoteDecision?, for item: DeckItem, replacing previous: SortState,
                            onRevert: @escaping () -> Void) {
        guard let remote, let remoteItem = item.remoteItem else { return }
        let label = decision?.rawValue ?? "undo"
        func revert(_ message: String) {
            sortStore.setState(previous, forID: item.id, monthKey: monthKey, recordsActivity: false)
            refresh(follow: item.id)
            onRevert()
            remoteError = message
        }
        // Offline (known up front, or found out from the POST): the change
        // stays and goes to the outbox; the counter moves locally. Skipping
        // the POST when already offline avoids a timeout wait per swipe.
        func queue() {
            do {
                try remote.enqueue(decision, mediaKey: remoteItem.mediaKey)
                remotePendingCount = try remote.pending().count
                let was: RemoteDecision? = previous == .kept ? .keep : previous == .skipped ? .skip : nil
                remoteCounts = remoteCounts?.applying(decision, replacing: was)
            } catch {
                revert("Couldn't save \(label) offline: \(error)")
            }
        }
        if isOffline() { return queue() }
        let prior = remoteSendTail
        remoteSendTail = Task {
            await prior?.value
            do {
                // An older decision for this item still waits in the outbox
                // (e.g. a keep, now being undone): replace it there, or it
                // would be sent after this one.
                if try remote.pending().contains(where: { $0.mediaKey == remoteItem.mediaKey }) {
                    queue()
                    await flushRemotePending()
                    return
                }
                remoteCounts = try await remote.decide(mediaKey: remoteItem.mediaKey, decision)
                // The server is reachable again: send anything queued earlier.
                if remotePendingCount > 0 { await flushRemotePending() }
            } catch where isUnreachable(error) {
                queue()
            } catch {
                revert("Couldn't save \(label): \(error)")
            }
        }
    }
    private var remoteSendTail: Task<Void, Never>?

    /// Marks every still-unsorted photo before the current one (in deck
    /// order) as kept, as one undo batch. The current photo stays unsorted.
    /// Returns how many were marked.
    @discardableResult
    func markSortedUpToCurrent() -> Int {
        // REMOTE GATE (mark sorted till here): this would mass-"keep" every
        // earlier item, i.e. queue up to ~1600 server downloads from one tap.
        // The popover hides the button for a remote deck; this is the backstop.
        guard !isRemote else { return 0 }
        guard let current = currentItem,
              let end = orderedItems.firstIndex(where: { $0.id == current.id })
        else { return 0 }
        // Offline, videos are left unsorted: the user never got to see them
        // (the deck skips them), so marking them kept would silently sort
        // media they haven't reviewed. Online keeps the original behaviour.
        let offline = isOffline()
        let toMark = orderedItems[..<end].filter {
            sortStore.state(forID: $0.id) == .unsorted && !(offline && isVideo($0))
        }
        guard !toMark.isEmpty else { return 0 }
        let changes = toMark.map { UndoEntry.Change(assetID: $0.id, previousState: .unsorted) }
        for item in toMark { sortStore.setState(.kept, forID: item.id, monthKey: monthKey) }
        undoStack.append(UndoEntry(changes: changes, compareGroupID: nil))
        refresh(follow: current.id)
        return toMark.count
    }

    /// Moves to the next card without sorting this one, so it stays
    /// unsorted and comes back the next time the deck opens.
    func skip() {
        advance()
    }

    /// Shared tail of a local swipe: advance explicitly when the swiped card
    /// is still in the deck; otherwise hideSorted already slid the next card
    /// into `currentIndex` without `advance()` running, so the offline video
    /// skip has to be applied to that slot here instead.
    private func advanceOrSettle(afterSwipeOf item: DeckItem) {
        if visibleItems.indices.contains(currentIndex),
           visibleItems[currentIndex].id == item.id {
            advance()
        } else {
            settleOffVideoIfOffline()
        }
    }

    /// Offline, with a video at `currentIndex` after hideSorted removed the
    /// swiped card: move to the next non-video ahead, else the nearest one
    /// behind (the clamp after swiping the last card lands there), else stay
    /// because the deck is all videos. No `onAdvance()`: the prefetch is for
    /// the wrong card, and DeckView's per-card load handles a moved
    /// `currentIndex` the same way it does for the unskipped slide.
    private func settleOffVideoIfOffline() {
        guard isOffline(), let current = currentItem, isVideo(current) else { return }
        if let ahead = visibleItems.indices.dropFirst(currentIndex + 1).first(where: { !isVideo(visibleItems[$0]) }) {
            let skipped = ahead - currentIndex
            currentIndex = ahead
            onVideoSkip?(.skipped(count: skipped))
        } else {
            if let behind = visibleItems.indices[..<currentIndex].last(where: { !isVideo(visibleItems[$0]) }) {
                currentIndex = behind
            }
            onVideoSkip?(.onlyVideosLeft)
        }
    }

    private func advance() {
        guard currentIndex < visibleItems.count - 1 else { return }
        var target = currentIndex + 1
        if isOffline() {
            // Natural advance passes over videos; only a filmstrip tap (which
            // sets currentIndex directly) can land on one.
            while target < visibleItems.count, isVideo(visibleItems[target]) { target += 1 }
            let skipped = target - (currentIndex + 1)
            if target == visibleItems.count {
                // Only videos ahead: stay on the swiped card rather than
                // advancing into them.
                onVideoSkip?(.onlyVideosLeft)
                return
            }
            if skipped > 0 { onVideoSkip?(.skipped(count: skipped)) }
        }
        // withAnimation only wraps the resulting SwiftUI view diff — the
        // currentIndex mutation and onAdvance() itself still run
        // synchronously, in this same call, on this same run-loop turn.
        // That's what keeps this compatible with onAdvance's own
        // contract (see its doc comment): the new photo is assigned
        // before any animated frame renders, so the promoted card can
        // never show the outgoing photo. This only lets DeckView's
        // `.transition` on the newly-mounted card (see DeckCard's call
        // site) ease in instead of cutting.
        withAnimation(.easeOut(duration: 0.28)) {
            currentIndex = target
            onAdvance?()
        }
    }

    /// Returns the reversed entry so DeckView can undo side effects that live
    /// outside SortStore (a crop saved to Photos).
    @discardableResult
    func undo() -> UndoEntry? {
        guard let last = undoStack.popLast() else { return nil }
        // Write every change in the batch to SortStore, THEN refresh exactly
        // once — not once per change. This used to remove(_:) from
        // pendingDeleteIDs first (firing its own didSet recompute against a
        // marks state that hadn't been written to SortStore yet — i.e.
        // against stale data) and only then write SortStore and recompute a
        // second time. pendingDeleteIDs is now purely derived inside
        // refresh(), so there's nothing to mutate ahead of the SortStore
        // writes, and exactly one refresh runs, against already-consistent
        // state, regardless of whether the batch has 1 change or several.
        for change in last.changes {
            guard let item = orderedItems.first(where: { $0.id == change.assetID }) else { continue }
            let undone = sortStore.state(forID: change.assetID)
            sortStore.setState(change.previousState, forID: change.assetID, monthKey: monthKey)
            // A remote decision lives on the server: send the restored one
            // (nil = undecided). A refused undo puts the entry back.
            if item.isRemote {
                sendRemote(Self.remoteDecision(change.previousState), for: item, replacing: undone) { [weak self] in
                    self?.undoStack.append(last)
                }
            }
        }
        // A Compare-confirm batch also resolved the group (markGroupResolved
        // in resolveCompareGroup above) — reversing every asset's SortState
        // without also un-resolving the group would half-undo the action:
        // the photos come back, but the deck's own isGroupResolved() read
        // (see DeckView's compareGroup computation) would still hide the
        // Compare pill forever, leaving no way to re-run the comparison.
        // Runs before refresh() below so SortStore's resolvedGroupCache is
        // already updated by the time refresh()'s @Published writes trigger
        // DeckView's next body evaluation (that's where isGroupResolved()
        // is actually read).
        if let groupID = last.compareGroupID {
            sortStore.unresolveGroup(groupID)
        }
        // Un-sorting an asset can grow visibleItems back (the restored photo
        // reappearing under hideSorted), which shifts every later index up —
        // a blind currentIndex - 1 would land on an arbitrary neighbor
        // instead of the photo that was just undone. Reanchor by the first
        // change's identity, same idea as the hideSorted-toggle path above
        // (any member of the batch would do; the first is as good as any).
        refresh(follow: last.changes.first?.assetID)
        return last
    }

    enum CommitOutcome: Equatable {
        case deleted
        /// Nothing to delete, or the user said "Don't Allow" on the iOS prompt:
        /// the marks stay pending and the deck may close.
        case declined
        case failed

        static func of(_ error: Error) -> CommitOutcome {
            let ns = error as NSError
            return ns.domain == PHPhotosErrorDomain && ns.code == PHPhotosError.userCancelled.rawValue ? .declined : .failed
        }
    }

    /// The single X commit: one PhotoKit batch delete (system confirm dialog
    /// is automatic); every asset's mirror job is armed before it and promoted after.
    @discardableResult
    func commitDeletions() async -> CommitOutcome {
        // REMOTE GATE (delete + mirror queue): a remote deck has no
        // photoLibrary/mirrorQueue (nil), no PHAssets, and its skips are
        // .skipped (never .markedForDelete), so pendingDeleteIDs is empty and
        // this returns before touching either. Both guards are the structural
        // proof a remote swipe can never delete or enqueue a mirror job.
        guard let photoLibrary, let mirrorQueue else { return .deleted }
        let toDelete = orderedItems.compactMap(\.phAsset).filter { pendingDeleteIDs.contains($0.localIdentifier) }
        guard !toDelete.isEmpty else { return .deleted }
        isCommitting = true
        defer { isCommitting = false }
        do {
            // Mirror jobs are armed BEFORE the delete and promoted after it, so a
            // kill mid-commit cannot lose the Google mirror (MirrorQueueStore.deleteMirrored).
            try await mirrorQueue.deleteMirrored(toDelete, photoLibrary: photoLibrary)
            for asset in toDelete {
                sortStore.setState(.deleted, for: asset, monthKey: monthKey)
            }
            undoStack.removeAll()
            // pendingDeleteIDs no longer needs an explicit removeAll(): every
            // asset just written above now reads back as .deleted, not
            // .markedForDelete, so refresh() derives an already-empty (of
            // these assets) pendingDeleteIDs on its own.
            refresh(follow: currentItem?.id)
            return .deleted
        } catch {
            // If the user declines the system confirm dialog (or the delete
            // otherwise fails), pendingDeleteIDs stays intact so nothing is
            // silently lost and the X badge keeps showing the count.
            // A declined prompt is a choice, not an error: no alert, so the user
            // can leave with the marks still pending (deleteMirrored already
            // rolled back the armed mirror jobs).
            let outcome = CommitOutcome.of(error)
            if outcome == .failed { commitError = "\(error)" }
            return outcome
        }
    }
}
