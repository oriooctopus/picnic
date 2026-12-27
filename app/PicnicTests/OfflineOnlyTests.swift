import XCTest
import SwiftData
import Photos
@testable import Picnic

/// Offline-only mode below the view layer, driven through a REMOTE deck
/// because remote items are constructible in a unit test (PHAssets are not) and
/// go through the exact same `refresh(follow:)` / `LocalAvailability` path.
/// Availability answers are injected with `availability.markAvailable`, the
/// same entry point a finished prefetch uses.
@MainActor
final class OfflineOnlyTests: XCTestCase {
    private final class Client: RemoteAlbumClient {
        let items: [RemoteAlbumItem]
        init(count: Int, decided: Set<Int> = []) {
            items = (0..<count).map { i in
                RemoteAlbumItem(
                    albumId: "a", mediaKey: "k\(i)", captureMs: Int64(i), width: 1, height: 1,
                    decision: decided.contains(i) ? .keep : nil,
                    thumbnailURL: URL(string: "fixture://k\(i)")!,
                    kind: .photo,
                    displayURL: URL(string: "fixturedisplay://k\(i)")!
                )
            }
        }
        func fetchAlbum(albumId: String) async throws -> RemoteAlbumSnapshot {
            RemoteAlbumSnapshot(
                counts: RemoteAlbumCounts(total: items.count, keep: 0, skip: 0, undecided: items.count, downloaded: 0),
                items: items)
        }
        func postDecision(albumId: String, mediaKey: String, decision: RemoteDecision?) async throws -> RemoteAlbumCounts {
            RemoteAlbumCounts(total: items.count, keep: 0, skip: 0, undecided: items.count, downloaded: 0)
        }
        func postTrim(albumId: String, mediaKey: String, trim: RemoteTrim) async throws {}
    }

    private func id(_ i: Int) -> String { "gphotos:a:k\(i)" }

    /// offlineOnly and hideSorted persist in UserDefaults and would leak
    /// between tests (and into the app-hosted UI tests' simulator), so both
    /// start and end every test cleared.
    private func resetDefaults() {
        UserDefaults.standard.removeObject(forKey: DeckViewModel.offlineOnlyDefaultsKey)
        UserDefaults.standard.removeObject(forKey: DeckViewModel.hideSortedDefaultsKey)
        UserDefaults.standard.removeObject(forKey: DeckViewModel.loadedOnlyDefaultsKey)
    }
    private let savedInterval = DeckViewModel.availabilityCoalesceInterval
    override func setUp() {
        resetDefaults()
        DeckViewModel.availabilityCoalesceInterval = .milliseconds(5)
    }
    override func tearDown() {
        resetDefaults()
        DeckViewModel.availabilityCoalesceInterval = savedInterval
    }

    /// markAvailable, then wait out the coalesced refresh so `visibleItems` reflects it.
    private func mark(_ vm: DeckViewModel, _ id: String) async {
        vm.availability.markAvailable(id)
        try? await Task.sleep(for: .milliseconds(60))
    }

    private var containers: [ModelContainer] = []

    /// The phone bug (Dec 2026): the grid's list named photos iOS had evicted,
    /// and an offline-only deck showed them stuck on "Downloading". Only a seed
    /// with a copy on disk may show before the probe.
    func testSeedShowsOnlyPhotosWithACopyOnDisk() {
        let copied = "seed-copied/L0/001", evicted = "seed-evicted/L0/001"
        defer { WarmThumbCache.purge(assetIDs: [copied]) }
        XCTAssertGreaterThan(WarmThumbCache.store(TestSupport.pixel(), for: copied), 0)
        let availability = LocalAvailability()
        availability.seed([copied, evicted])
        XCTAssertTrue(availability.isAvailable(copied))
        XCTAssertFalse(availability.isAvailable(evicted), "the grid's word alone must not put a photo in the deck")
    }

    /// A card whose own load finds nothing on the phone leaves the deck.
    func testMarkMissingRemovesTheCardFromAnOfflineOnlyDeck() async throws {
        let vm = try await makeDeck(count: 3)
        vm.offlineOnly = true
        await mark(vm, id(0))
        await mark(vm, id(1))
        XCTAssertEqual(vm.visibleItems.map(\.id), [id(0), id(1)])
        vm.availability.markMissing(id(0))
        for _ in 0..<200 where vm.visibleItems.count != 1 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(vm.visibleItems.map(\.id), [id(1)])
    }

    func testFailedDownloadIsNotComplete() {
        let image = TestSupport.pixel()
        XCTAssertTrue(DeckPrefetcher.isCompleteScreenImage(image, [:]))
        XCTAssertFalse(DeckPrefetcher.isCompleteScreenImage(image, [PHImageErrorKey: NSError(domain: "x", code: 1)]))
        XCTAssertFalse(DeckPrefetcher.isCompleteScreenImage(image, [PHImageResultIsDegradedKey: true]))
    }

    /// `loadedOnly` nil leaves the key unset (the real default: on); the other
    /// tests pin it off so they exercise offlineOnly / hideSorted alone.
    private func makeDeck(count: Int, decided: Set<Int> = [], loadedOnly: Bool? = false) async throws -> DeckViewModel {
        if let loadedOnly { UserDefaults.standard.set(loadedOnly, forKey: DeckViewModel.loadedOnlyDefaultsKey) }
        let container = try TestSupport.inMemoryContainer()
        let store = SortStore(context: container.mainContext)
        let client = Client(count: count, decided: decided)
        let viewModel = DeckViewModel(
            remoteAlbum: RemoteAlbumService(albumId: "a", client: client), title: "t", sortStore: store)
        await viewModel.loadRemote()
        containers.append(container)  // SortStore only holds the context; keep the container alive
        return viewModel
    }

    func testOfflineOnlyShowsOnlyConfirmedAvailableItems() async throws {
        let vm = try await makeDeck(count: 6)
        XCTAssertEqual(vm.visibleItems.count, 6)

        vm.offlineOnly = true
        XCTAssertEqual(vm.visibleItems.count, 0, "unprobed items are hidden, never assumed downloaded")

        await mark(vm, id(2))
        await mark(vm, id(4))
        XCTAssertEqual(vm.visibleItems.map(\.id), [id(2), id(4)])

        vm.offlineOnly = false
        XCTAssertEqual(vm.visibleItems.count, 6, "turning it off restores the full deck")
    }

    func testLoadedOnlyDefaultsOnAndHidesRemoteItemsUntilAvailable() async throws {
        let vm = try await makeDeck(count: 4, loadedOnly: nil)
        XCTAssertTrue(vm.loadedOnly, "unset key means on")
        XCTAssertEqual(vm.visibleItems.count, 0, "remote items not on the phone are hidden")
        await mark(vm, id(1))
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(vm.visibleItems.map(\.id), [id(1)])
        vm.loadedOnly = false
        XCTAssertEqual(vm.visibleItems.count, 4)
        XCTAssertFalse(DeckViewModel(remoteAlbum: RemoteAlbumService(albumId: "a", client: Client(count: 1)), title: "t",
                                     sortStore: SortStore(context: containers[0].mainContext)).loadedOnly,
                       "an explicit off persists")
    }

    func testOfflineOnlyComposesWithHideSorted() async throws {
        let vm = try await makeDeck(count: 4, decided: [1])
        await mark(vm, id(0))
        await mark(vm, id(1))
        vm.hideSorted = true
        vm.offlineOnly = true
        XCTAssertEqual(vm.visibleItems.map(\.id), [id(0)], "k1 is downloaded but sorted; k2/k3 are unsorted but not downloaded")
    }

    func testDeckStaysOnCurrentCardWhenAvailabilityGrows() async throws {
        let vm = try await makeDeck(count: 6)
        await mark(vm, id(3))
        vm.offlineOnly = true
        vm.currentIndex = 0
        XCTAssertEqual(vm.currentItem?.id, id(3))

        // Items appear both before and after the current card.
        await mark(vm, id(1))
        await mark(vm, id(5))
        XCTAssertEqual(vm.visibleItems.map(\.id), [id(1), id(3), id(5)])
        XCTAssertEqual(vm.currentItem?.id, id(3), "the deck must not jump off the card the user is looking at")
    }

    func testTogglingOnFromAHiddenCardLandsOnNextAvailableAndTogglingOffKeepsIt() async throws {
        let vm = try await makeDeck(count: 6)
        vm.currentIndex = 2
        XCTAssertEqual(vm.currentItem?.id, id(2))
        await mark(vm, id(1))
        await mark(vm, id(4))

        vm.offlineOnly = true
        XCTAssertEqual(vm.currentItem?.id, id(4), "current card is not downloaded: land on the next one in month order, not the previous")

        vm.offlineOnly = false
        XCTAssertEqual(vm.currentItem?.id, id(4), "toggling off must keep showing the same photo")
    }

    func testEmptiedDeckRecoversNearTheLastCard() async throws {
        let vm = try await makeDeck(count: 6)
        vm.currentIndex = 3
        vm.offlineOnly = true
        XCTAssertNil(vm.currentItem, "nothing confirmed yet")

        // First confirmation is a card AFTER where the user was (k3), then one before.
        await mark(vm, id(4))
        XCTAssertEqual(vm.currentItem?.id, id(4),
                       "an empty deck re-anchors at the last card the user was on, not at index 0")
        await mark(vm, id(0))
        XCTAssertEqual(vm.currentItem?.id, id(4), "later arrivals before it must not move the deck")
    }

    func testOfflineReadyAheadCountsUnsortedDownloadedAfterCurrent() async throws {
        let vm = try await makeDeck(count: 8, decided: [5])
        for i in [0, 1, 3, 5, 6, 7] { await mark(vm, id(i)) }
        vm.currentIndex = 1
        // After k1: k3, k6, k7 are downloaded and unsorted; k5 is downloaded but sorted; k2/k4 not downloaded.
        XCTAssertEqual(vm.offlineReadyAhead, 3)
    }

    func testPrefetchSourceIsUnsortedItemsRegardlessOfOfflineFilter() async throws {
        let vm = try await makeDeck(count: 6, decided: [1, 2])
        vm.offlineOnly = true   // hides everything: the prefetch source must NOT shrink with it
        await mark(vm, id(4))
        let source = vm.prefetchSource
        XCTAssertEqual(source.items.map(\.id), [id(0), id(3), id(4), id(5)], "sorted items out, undownloaded items IN")
        XCTAssertEqual(vm.currentItem?.id, id(4))
        XCTAssertEqual(source.anchor, 2, "anchor is the current card's index in the unsorted list")
    }

    func testPrefetchWindowIsNext750UnsortedSkippingSorted() async throws {
        // 1000 items, every 10th already sorted.
        let sorted = Set(stride(from: 0, to: 1000, by: 10))
        let vm = try await makeDeck(count: 1000, decided: sorted)
        let source = vm.prefetchSource
        XCTAssertEqual(source.items.count, 1000 - sorted.count)

        let wanted = DeckPrefetcher.remoteWanted(items: source.items, currentIndex: source.anchor)
            .compactMap { $0.host }
        XCTAssertEqual(wanted.count, 750, "the user's ask: a whole month of swipes")
        XCTAssertEqual(wanted.first, "k2", "nearest unsorted card after the current k1")
        XCTAssertFalse(wanted.contains("k10"), "sorted items don't take window slots")
        XCTAssertTrue(wanted.compactMap { Int($0.dropFirst()) }.allSatisfy { !sorted.contains($0) })
    }

    func testWindowConstantsAndSortedCurrentCard() {
        XCTAssertEqual(DeckPrefetcher.forwardRadius, 150)
        XCTAssertEqual(DeckPrefetcher.behindRadius, 15)
        let w = DeckPrefetcher.window(count: 2000, current: 500, behind: DeckPrefetcher.behindRadius)
        XCTAssertEqual(w.count, 165)
        XCTAssertEqual(w[149], 650)
        XCTAssertEqual(w.last, 485)
        // -1: "before the first unsorted item" (current card sorted, nothing unsorted behind it).
        XCTAssertEqual(DeckPrefetcher.window(count: 5, current: -1, radius: 2, behind: 2), [0, 1])
        XCTAssertEqual(DeckPrefetcher.window(count: 5, current: 5), [])
    }
}

/// Availability coalescing, group caching and empty-state choice.
@MainActor
final class DeckAvailabilityCoalesceTests: XCTestCase {
    func testEmptyStateKind() {
        func k(_ items: Bool, _ unsorted: Int, loaded: Bool = false, offline: Bool = false,
               probing: Bool = false, online: Bool = true) -> DeckEmptyState {
            DeckEmptyState.kind(itemsExist: items, unsortedCount: unsorted, loadedOnly: loaded,
                                offlineOnly: offline, isProbing: probing, isOnline: online)
        }
        XCTAssertEqual(k(true, 0, loaded: true, offline: true, probing: true), .allSorted)
        XCTAssertEqual(k(true, 0, offline: true), .allSorted)
        XCTAssertEqual(k(false, 0, loaded: true), .allSorted)
        XCTAssertEqual(k(true, 3, loaded: true), .loading)
        XCTAssertEqual(k(true, 3, loaded: true, online: false), .downloadsMissing)
        XCTAssertEqual(k(true, 3, offline: true), .downloadsMissing)
        XCTAssertEqual(k(true, 3), .allSorted)
    }

    #if DEBUG
    func testRapidAvailabilityEventsCoalesceAndSkipRegroup() async throws {
        UserDefaults.standard.set(true, forKey: DeckViewModel.loadedOnlyDefaultsKey)
        defer { UserDefaults.standard.removeObject(forKey: DeckViewModel.loadedOnlyDefaultsKey) }
        let saved = DeckViewModel.availabilityCoalesceInterval
        DeckViewModel.availabilityCoalesceInterval = .milliseconds(50)
        defer { DeckViewModel.availabilityCoalesceInterval = saved }

        let container = try TestSupport.inMemoryContainer()
        let store = SortStore(context: container.mainContext)
        let items = (0..<40).map { i in
            RemoteAlbumItem(albumId: "a", mediaKey: "k\(i)", captureMs: Int64(i), width: 1, height: 1,
                            decision: nil, thumbnailURL: URL(string: "fixture://k\(i)")!, kind: .photo,
                            displayURL: URL(string: "fixturedisplay://k\(i)")!)
        }
        let vm = DeckViewModel(remoteAlbum: RemoteAlbumService(albumId: "a", client: StubClient(items: items)),
                               title: "t", sortStore: store)
        await vm.loadRemote()
        // loadedOnly (on) and offlineOnly both hide remote items until available.
        vm.offlineOnly = true
        defer { UserDefaults.standard.removeObject(forKey: DeckViewModel.offlineOnlyDefaultsKey) }
        XCTAssertEqual(vm.visibleItems.count, 0)

        let refreshesBefore = vm.refreshCount
        let groupsBefore = vm.groupsComputeCount
        for i in 0..<30 { vm.availability.markAvailable("gphotos:a:k\(i)") }
        XCTAssertEqual(vm.refreshCount, refreshesBefore, "no synchronous refresh per event")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(vm.refreshCount - refreshesBefore, 1, "30 events coalesce into one refresh")
        XCTAssertEqual(vm.visibleItems.count, 30)
        XCTAssertEqual(vm.groupsComputeCount, groupsBefore, "availability alone must not regroup")
    }

    func testLoadedOnlyHidesRemoteItemsUntilTheirMediaIsOnThePhone() async throws {
        let defaults = UserDefaults.standard
        defer { defaults.removeObject(forKey: DeckViewModel.loadedOnlyDefaultsKey) }
        defaults.set(true, forKey: DeckViewModel.loadedOnlyDefaultsKey)
        RemoteVideoCache.removeAll()
        let videoURL = FileManager.default.temporaryDirectory.appendingPathComponent("loadedonly-\(UUID().uuidString).mp4")
        try Data("v".utf8).write(to: videoURL)
        defer { try? FileManager.default.removeItem(at: videoURL); RemoteVideoCache.removeAll() }
        let video = RemoteAlbumItem(albumId: "a", mediaKey: "v", captureMs: 1, width: 1, height: 1, decision: nil,
                                    thumbnailURL: URL(string: "fixture://v")!, kind: .video, videoURL: videoURL)
        let photo = RemoteAlbumItem(albumId: "a", mediaKey: "p", captureMs: 2, width: 1, height: 1, decision: nil,
                                    thumbnailURL: URL(string: "fixture://p")!, kind: .photo)
        let container = try TestSupport.inMemoryContainer()
        let vm = DeckViewModel(remoteAlbum: RemoteAlbumService(albumId: "a", client: StubClient(items: [video, photo])),
                               title: "t", sortStore: SortStore(context: container.mainContext))
        await vm.loadRemote()
        XCTAssertEqual(vm.visibleItems.count, 0, "loaded-only on: nothing is on the phone yet")

        let before = await LocalAvailability.probeOne(.remote(video), monthIndex: 0)
        XCTAssertFalse(before, "uncached video is not available")
        try await RemoteVideoCache.prefetch(videoURL)
        XCTAssertTrue(RemoteVideoCache.isCached(videoURL))
        let after = await LocalAvailability.probeOne(.remote(video), monthIndex: 0)
        XCTAssertTrue(after, "cached video is available")
        vm.availability.markAvailable(video.id)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(vm.visibleItems.map(\.id), [video.id], "only the cached video shows")

        vm.loadedOnly = false
        XCTAssertEqual(vm.visibleItems.count, 2, "loaded-only off shows everything")
    }

    private struct StubClient: RemoteAlbumClient {
        let items: [RemoteAlbumItem]
        func fetchAlbum(albumId: String) async throws -> RemoteAlbumSnapshot {
            RemoteAlbumSnapshot(
                counts: RemoteAlbumCounts(total: items.count, keep: 0, skip: 0, undecided: items.count, downloaded: 0),
                items: items)
        }
        func postDecision(albumId: String, mediaKey: String, decision: RemoteDecision?) async throws -> RemoteAlbumCounts {
            RemoteAlbumCounts(total: items.count, keep: 0, skip: 0, undecided: items.count, downloaded: 0)
        }
        func postTrim(albumId: String, mediaKey: String, trim: RemoteTrim) async throws {}
    }
    #endif

    /// The grid seeds the deck with ids it believes are on the phone; a stale
    /// one (warm copy reclaimed by the OS) must not survive the deck's own
    /// probe, or a loaded-only deck shows a card that then downloads.
    func testProbeDropsAStaleSeededID() async {
        let notCached = RemoteAlbumItem(albumId: "a", mediaKey: "gone", captureMs: 1, width: 1, height: 1, decision: nil,
                                        thumbnailURL: URL(string: "fixture://gone")!, kind: .photo)
        let availability = LocalAvailability()
        WarmThumbCache.store(TestSupport.pixel(), for: notCached.id)
        availability.seed([notCached.id])
        WarmThumbCache.purge(assetIDs: [notCached.id])
        XCTAssertTrue(availability.isAvailable(notCached.id))
        await availability.probe(items: [.remote(notCached)], startIndex: 0)
        XCTAssertFalse(availability.isAvailable(notCached.id), "a seed the probe says is missing must be dropped")
    }
}
