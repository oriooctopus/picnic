import XCTest
@testable import Picnic

final class DeckPrefetcherTests: XCTestCase {
    func testMiddleForwardThenBackward() {
        XCTAssertEqual(DeckPrefetcher.window(count: 100, current: 50, radius: 3), [51, 52, 53, 49, 48, 47])
    }
    func testNearStartClampsBackward() {
        XCTAssertEqual(DeckPrefetcher.window(count: 100, current: 1, radius: 3), [2, 3, 4, 0])
    }
    func testNearEndClampsForward() {
        XCTAssertEqual(DeckPrefetcher.window(count: 100, current: 98, radius: 3), [99, 97, 96, 95])
    }
    func testEmptyAndOutOfRange() {
        XCTAssertEqual(DeckPrefetcher.window(count: 0, current: 0), [])
        XCTAssertEqual(DeckPrefetcher.window(count: 5, current: 5), [])
    }
    func testWindowLargerThanList() {
        XCTAssertEqual(DeckPrefetcher.window(count: 4, current: 1), [2, 3, 0])
    }
    /// The old symmetric window, still reachable by passing the radius; the
    /// production local window is forward 150 / behind 15 (OfflineOnlyTests).
    func testSymmetricWindowOf15() {
        let w = DeckPrefetcher.window(count: 100, current: 50, radius: 15)
        XCTAssertEqual(w.count, 30)
        XCTAssertEqual(w.first, 51)
        XCTAssertEqual(w[14], 65)
        XCTAssertEqual(w[15], 49)
        XCTAssertEqual(w.last, 35)
    }

    // MARK: remote display-image window

    private func remoteItems(_ count: Int, noDisplay: Set<Int> = [], videos: Set<Int> = [], videoURLs: Bool = false) -> [DeckItem] {
        (0..<count).map { i in
            .remote(RemoteAlbumItem(
                albumId: "a", mediaKey: "k\(i)", captureMs: Int64(i), width: 1, height: 1, decision: nil,
                thumbnailURL: URL(string: "fixture://k\(i)")!,
                kind: videos.contains(i) ? .video : .photo,
                videoURL: videoURLs && videos.contains(i) ? URL(string: "fixturevideo://k\(i)")! : nil,
                displayURL: noDisplay.contains(i) ? nil : URL(string: "fixturedisplay://k\(i)")!
            ))
        }
    }

    private func keys(_ urls: [URL]) -> [String] { urls.compactMap(\.host) }

    func testRemoteWantedIsForwardOnlyMinusVideosAndMissingDisplays() {
        let r = DeckPrefetcher.remoteRadius
        XCTAssertGreaterThanOrEqual(r, 100, "the point of the remote window is a large predownload")
        XCTAssertGreaterThan(RemoteDisplayCache.maxFiles, r, "cache must hold the whole window or it evicts fresh downloads")
        let items = remoteItems(2000, noDisplay: [502], videos: [505])
        let wanted = keys(DeckPrefetcher.remoteWanted(items: items, currentIndex: 500))
        XCTAssertEqual(wanted.first, "k501", "nearest card first")
        XCTAssertFalse(wanted.contains("k502"), "no display rendition yet: nothing to fetch")
        XCTAssertFalse(wanted.contains("k505"), "videos are not prefetched")
        XCTAssertEqual(wanted.count, r - 2)
        XCTAssertEqual(wanted.last, "k\(500 + r)", "the far end of the window")
        XCTAssertFalse(wanted.contains("k\(500 + r + 1)"), "nothing beyond the window")
        XCTAssertTrue(wanted.allSatisfy { Int($0.dropFirst())! > 500 }, "nothing behind or at the current card")
    }

    /// Recenter must request exactly the window (capped in flight), cancel the
    /// requests that left the window when the deck moves, and cancelAll must
    /// cancel whatever is left.
    @MainActor
    func testRemotePrefetchRequestsWindowAndCancelsOutOfWindow() async throws {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var _requested: [String] = []
            private var _cancelled: Set<String> = []
            func requested(_ k: String) { lock.lock(); _requested.append(k); lock.unlock() }
            func cancelled(_ k: String) { lock.lock(); _cancelled.insert(k); lock.unlock() }
            var requestedKeys: [String] { lock.lock(); defer { lock.unlock() }; return _requested }
            var cancelledKeys: Set<String> { lock.lock(); defer { lock.unlock() }; return _cancelled }
        }
        let rec = Recorder()
        // Never completes on its own: sleeps until cancelled, so in-flight
        // slots stay occupied and cancellation is observable.
        let prefetcher = DeckPrefetcher(remoteFetch: { url in
            let key = url.host ?? ""
            rec.requested(key)
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { rec.cancelled(key); throw error }
        })
        let items = remoteItems(1000)
        prefetcher.recenter(items: items, currentIndex: 50)
        try await Task.sleep(nanoseconds: 200_000_000)
        // Set, not array: the three Tasks are started in window order but may
        // run in any order, so only WHICH keys were picked is deterministic.
        XCTAssertEqual(rec.requestedKeys.count, DeckPrefetcher.remoteMaxInFlight, "capped at remoteMaxInFlight")
        XCTAssertEqual(Set(rec.requestedKeys), ["k51", "k52", "k53", "k54"], "nearest cards first")

        // Jump far away: all three are out of the new window and must be cancelled.
        prefetcher.recenter(items: items, currentIndex: 900)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(rec.cancelledKeys, ["k51", "k52", "k53", "k54"], "out-of-window downloads must be cancelled")
        XCTAssertTrue(rec.requestedKeys.contains("k901"), "the new window starts at the new current index")

        prefetcher.cancelAll()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(rec.cancelledKeys.isSuperset(of: Set(rec.requestedKeys)), "cancelAll cancels everything in flight")
    }

    // MARK: loaded-only video prefetch

    func testVideoIndicesAreNextUnavailableVideosForwardOnlyCappedAtTen() {
        // Videos at every 5th slot; 25 and 40 already on the device.
        let ids: [String?] = (0..<200).map { $0 % 5 == 0 ? "v\($0)" : nil }
        let picked = DeckPrefetcher.videoIndices(videoIDs: ids, currentIndex: 20, isAvailable: { $0 == "v25" || $0 == "v40" })
        XCTAssertEqual(picked, [30, 35, 45, 50, 55, 60, 65, 70, 75, 80], "forward, skips available and non-videos, max 10")
        XCTAssertEqual(DeckPrefetcher.videoMaxInFlight, 1)
    }

    func testVideoIndicesIgnoreVideosBehindAndRemoteItems() {
        XCTAssertEqual(DeckPrefetcher.videoIndices(videoIDs: ["v0", nil, "v2"], currentIndex: 1, isAvailable: { _ in false }), [2])
        XCTAssertEqual(DeckPrefetcher.videosWanted(items: remoteItems(5, videos: [2]), currentIndex: 0, isAvailable: { _ in false }).count, 0,
                       "remote videos are not local videos")
    }

    func testRemoteVideosWantedAreNextUncachedForwardOnlyCappedAndNeedAServerCopy() {
        let vids = Set(stride(from: 0, to: 200, by: 5))
        let items = remoteItems(200, videos: vids, videoURLs: true)
        // Item 25 already on the phone; 30 is a video the server has no mp4 for.
        var noCopy = items
        noCopy[30] = .remote(RemoteAlbumItem(albumId: "a", mediaKey: "k30", captureMs: 30, width: 1, height: 1, decision: nil,
                                             thumbnailURL: URL(string: "fixture://k30")!, kind: .video))
        let picked = DeckPrefetcher.remoteVideosWanted(items: noCopy, currentIndex: 20, isAvailable: { $0 == "gphotos:a:k25" })
        XCTAssertEqual(picked.map(\.id), [35, 40, 45, 50, 55, 60, 65, 70, 75, 80].map { "gphotos:a:k\($0)" },
                       "forward, skips available / no-server-copy / photos / items behind, max videoAhead")
    }

    func testAvailabilityFlushesFirstHitThenEveryFlushEvery() {
        XCTAssertTrue(LocalAvailability.shouldFlush(pending: 1, flushedFirst: false))
        XCTAssertFalse(LocalAvailability.shouldFlush(pending: 1, flushedFirst: true))
        XCTAssertFalse(LocalAvailability.shouldFlush(pending: LocalAvailability.flushEvery - 1, flushedFirst: true))
        XCTAssertTrue(LocalAvailability.shouldFlush(pending: LocalAvailability.flushEvery, flushedFirst: true))
    }
}
