import XCTest
import SwiftData
@testable import Picnic

/// The remote-album deck's safety contract below the view layer. The one
/// property that must never regress: a LEFT swipe in the remote deck is a
/// "skip" decision POSTed to the server, and nothing else. In the local deck
/// the same gesture marks a photo for deletion (and arms a mirror job), so a
/// shared code path that leaked remote left-swipes into it would delete data
/// the user only meant to skip. Each assertion message names what it guards.
@MainActor
final class RemoteAlbumDeckTests: XCTestCase {
    /// loaded-only defaults ON and hides every card until the availability
    /// probe confirms its media is on the phone, which no test here arranges:
    /// off, so these tests see the listing the view model applied.
    override func setUp() { UserDefaults.standard.set(false, forKey: DeckViewModel.loadedOnlyDefaultsKey) }
    override func tearDown() { UserDefaults.standard.removeObject(forKey: DeckViewModel.loadedOnlyDefaultsKey) }

    /// The listing only. Decisions and trims go out through the journal, to
    /// MockEventServer.
    final class FakeClient: RemoteAlbumClient {
        /// The listing GET fails the way an unreachable server does (URLError).
        var unreachable = false
        /// fetchAlbum waits while true: a slow connection.
        var holdFetch = false
        /// Server-side decisions by item index, on top of k0 being kept.
        var serverDecisions: [Int: RemoteDecision] = [:]
        let albumId = RemoteAlbumService.oliverAlbumId

        private func item(_ i: Int, decision: RemoteDecision? = nil) -> RemoteAlbumItem {
            RemoteAlbumItem(
                albumId: albumId, mediaKey: "k\(i)", captureMs: Int64(i) * 1000,
                width: 1, height: 1, decision: decision,
                thumbnailURL: URL(string: "fixture://k\(i)")!
            )
        }

        func fetchAlbum(albumId: String) async throws -> RemoteAlbumSnapshot {
            while holdFetch { try await Task.sleep(nanoseconds: 10_000_000) }
            if unreachable { throw URLError(.notConnectedToInternet) }
            // k0 is already kept on the "server": the deck must open on k1.
            let items = [item(0, decision: .keep), item(1, decision: serverDecisions[1]),
                         item(2, decision: serverDecisions[2]), item(3, decision: serverDecisions[3])]
            return RemoteAlbumSnapshot(
                counts: RemoteAlbumCounts(total: 4, keep: 1, skip: 0, undecided: 3, downloaded: 0),
                items: items
            )
        }
    }

    private struct Rig {
        let container: ModelContainer
        let store: SortStore
        let client: FakeClient
        let viewModel: DeckViewModel
        let service: RemoteAlbumService
        let server: MockEventServer
        let journal: EventJournal
        let journalURL: URL

        /// A second deck over the same store, server and disk: what reopening
        /// the deck (or relaunching the app) sees.
        @MainActor func reopen() -> DeckViewModel {
            DeckViewModel(remoteAlbum: service, title: "Oliver! album", sortStore: store)
        }

        /// Album decisions the server holds, in the order they were posted.
        var sent: [(mediaKey: String, decision: String?)] {
            server.posts.flatMap { $0["events"] as? [[String: Any]] ?? [] }
                .filter { $0["kind"] as? String == "albumDecision" && server.stored[$0["eventId"] as? String ?? ""] != nil }
                .map { ($0["mediaKey"] as? String ?? "", $0["decision"] as? String) }
        }
    }

    private func makeJournal(_ url: URL, _ server: MockEventServer) -> EventJournal {
        EventJournal(url: url, send: server.send, drainDelay: nil, build: "test-build")
    }

    private func makeRig() async throws -> Rig {
        let container = try TestSupport.inMemoryContainer()
        let server = MockEventServer()
        MockEventServer.current = server
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("remote-album-test-\(UUID().uuidString)")
        let journalURL = dir.appendingPathComponent("EventJournal.jsonl")
        let journal = makeJournal(journalURL, server)
        let store = SortStore(context: container.mainContext, journal: journal)
        let client = FakeClient()
        let service = RemoteAlbumService(albumId: client.albumId, client: client, storageDirectory: dir)
        let viewModel = DeckViewModel(remoteAlbum: service, title: "Oliver! album", sortStore: store)
        viewModel.isOffline = { false }
        await viewModel.loadRemote()
        return Rig(container: container, store: store, client: client, viewModel: viewModel, service: service,
                   server: server, journal: journal, journalURL: journalURL)
    }

    // MARK: offline

    /// Server unreachable mid-swipe: the swipe must stay (not revert, no
    /// alert), wait in the journal, and reach the server once it's back.
    func testUnreachableSwipeIsQueuedThenSentOnReconnect() async throws {
        let rig = try await makeRig()
        let swiped = try XCTUnwrap(rig.viewModel.currentItem)
        rig.server.mode = .offline

        rig.viewModel.markKept()
        await rig.viewModel.flushRemotePending()

        XCTAssertEqual(rig.viewModel.remotePendingCount, 1)
        XCTAssertNil(rig.viewModel.remoteError, "an offline swipe must not raise an alert")
        XCTAssertEqual(rig.store.state(forID: swiped.id), .kept, "an offline swipe must not be reverted")
        XCTAssertEqual(rig.viewModel.remoteCounts?.keep, 2, "counter must move for a queued keep")
        XCTAssertEqual(rig.viewModel.remoteCounts?.undecided, 2)

        rig.server.mode = .ok
        await rig.viewModel.flushRemotePending()

        XCTAssertEqual(rig.sent.map(\.mediaKey), ["k1"], "the queued swipe must reach the server")
        XCTAssertEqual(rig.sent.first?.decision, "keep")
        XCTAssertEqual(rig.viewModel.remotePendingCount, 0)
    }

    /// Dec 29 2026: signal up but dead, dozens of swipes, app killed, and only
    /// the first ones ever arrived. Every swipe must be on disk as it is made,
    /// and a fresh launch must send them all: swipes made = swipes stored.
    func testSwipesOnADeadConnectionSurviveAnAppKill() async throws {
        let rig = try await makeRig()
        rig.server.mode = .timeout
        rig.viewModel.markKept()        // k1
        rig.viewModel.markForDelete()   // k2
        rig.viewModel.markKept()        // k3

        // The kill: a new journal object sees only what is on disk.
        let relaunched = makeJournal(rig.journalURL, rig.server)
        XCTAssertEqual(relaunched.waiting().compactMap(\.mediaKey), ["k1", "k2", "k3"],
                       "every swipe must be on disk before the network answers")
        rig.server.mode = .ok
        await relaunched.drain(ignoreBackoff: true)

        XCTAssertEqual(rig.sent.map(\.mediaKey), ["k1", "k2", "k3"])
        XCTAssertEqual(rig.sent.map(\.decision), ["keep", "skip", "keep"])
        XCTAssertTrue(relaunched.waiting().isEmpty)
    }

    /// Swiped while the listing was still loading: that listing predates the
    /// swipe, so it must not show the photo as undecided again.
    func testSwipeSentDuringASlowFetchIsNotShownUndecided() async throws {
        let rig = try await makeRig()
        rig.client.holdFetch = true
        let reopened = rig.reopen()
        reopened.isOffline = { false }
        let load = Task { await reopened.loadRemote() }
        await eventually("saved listing shown") { !reopened.visibleItems.isEmpty && !reopened.isLoadingRemote }
        try await Task.sleep(nanoseconds: 50_000_000)  // the fetch is now hanging
        reopened.markKept()  // k1
        await reopened.flushRemotePending()
        XCTAssertEqual(rig.sent.map(\.mediaKey), ["k1"])

        rig.client.holdFetch = false
        await load.value

        XCTAssertEqual(rig.store.state(forID: "gphotos:oliver-album:k1"), .kept)
        XCTAssertEqual(reopened.remoteCounts?.keep, 2)
    }

    func testServerErrorKeepsTheSwipeButARefusalDoesNot() {
        XCTAssertTrue(isUnreachable(RemoteAlbumError.badStatus(500)))
        XCTAssertFalse(isUnreachable(RemoteAlbumError.badStatus(400)))
    }

    /// Opening the deck with no connection: it must open from the saved
    /// listing, keep swipes made since that listing was saved (sent and
    /// queued), and keep the queue across the reopen until it is sent.
    func testOfflineReopenUsesSavedListingAndKeepsLaterSwipes() async throws {
        let rig = try await makeRig()
        rig.viewModel.markKept()  // k1, sent online, AFTER the listing was saved
        await rig.viewModel.flushRemotePending()
        rig.client.unreachable = true
        rig.server.mode = .offline
        rig.viewModel.isOffline = { true }
        rig.viewModel.markForDelete()  // k2, queued
        XCTAssertEqual(rig.viewModel.remotePendingCount, 1)

        let reopened = rig.reopen()
        reopened.isOffline = { true }
        await reopened.loadRemote()

        XCTAssertNil(reopened.remoteError, "offline open must not fail when a listing was saved: \(reopened.remoteError ?? "")")
        XCTAssertEqual(reopened.currentItem?.id, "gphotos:oliver-album:k3",
                       "k1 (sent after the listing was saved) and k2 (queued) must not come back as undecided")
        XCTAssertEqual(rig.store.state(forID: "gphotos:oliver-album:k1"), .kept)
        XCTAssertEqual(rig.store.state(forID: "gphotos:oliver-album:k2"), .skipped)
        XCTAssertEqual(reopened.remoteCounts?.keep, 2)
        XCTAssertEqual(reopened.remoteCounts?.skip, 1)
        XCTAssertEqual(reopened.remoteCounts?.undecided, 1)
        XCTAssertEqual(reopened.remotePendingCount, 1, "the queue must survive reopening the deck")

        rig.client.unreachable = false
        rig.server.mode = .ok
        let online = rig.reopen()
        online.isOffline = { false }
        await online.loadRemote()
        XCTAssertEqual(rig.sent.map(\.mediaKey), ["k1", "k2"], "the queued skip must be sent on the next online open")
        XCTAssertEqual(online.remotePendingCount, 0)
    }

    /// Server answers the listing but POSTs still fail: queued swipes must be
    /// laid over the fresh listing, not shown as undecided again.
    func testOnlineReopenOverlaysStillQueuedSwipes() async throws {
        let rig = try await makeRig()
        rig.server.mode = .status(500)
        rig.viewModel.markKept()        // k1
        rig.viewModel.markForDelete()   // k2

        let reopened = rig.reopen()
        reopened.isOffline = { false }
        await reopened.loadRemote()

        XCTAssertNil(reopened.remoteError)
        XCTAssertEqual(reopened.currentItem?.id, "gphotos:oliver-album:k3")
        XCTAssertEqual(rig.store.state(forID: "gphotos:oliver-album:k2"), .skipped)
        XCTAssertEqual(reopened.remoteCounts?.keep, 2)
        XCTAssertEqual(reopened.remoteCounts?.skip, 1)
        XCTAssertEqual(reopened.remoteCounts?.undecided, 1)
        XCTAssertEqual(reopened.remotePendingCount, 2)
    }

    /// A refusal (4xx) used to drop the swipe and revert the card. It now
    /// stays on the phone, waiting, and the card stays as swiped.
    func testRefusedSwipeIsKeptNotReverted() async throws {
        let rig = try await makeRig()
        rig.server.mode = .status(400)
        rig.viewModel.markKept()  // k1

        await rig.viewModel.flushRemotePending()

        XCTAssertEqual(rig.viewModel.remotePendingCount, 1)
        XCTAssertEqual(rig.store.state(forID: "gphotos:oliver-album:k1"), .kept)
        XCTAssertEqual(rig.viewModel.remoteCounts?.keep, 2)
        XCTAssertEqual(rig.viewModel.currentItem?.id, "gphotos:oliver-album:k2")
    }

    /// Weak connection: with a saved listing the deck must show it at once
    /// (cards, no spinner) while the fetch is still in flight, then apply the
    /// server's answer without moving the user off the card they swiped to.
    func testSavedListingShowsImmediatelyWhileFetchIsSlow() async throws {
        let rig = try await makeRig()
        rig.client.holdFetch = true
        rig.client.serverDecisions = [2: .skip]
        let reopened = rig.reopen()
        reopened.isOffline = { false }

        let load = Task { await reopened.loadRemote() }
        await eventually("saved listing shown") { !reopened.visibleItems.isEmpty && !reopened.isLoadingRemote }
        XCTAssertEqual(reopened.visibleItems.count, 4, "the saved listing must drive the deck before the fetch answers")
        reopened.currentIndex = 3  // user swipes ahead while the fetch is pending
        XCTAssertEqual(rig.store.state(forID: "gphotos:oliver-album:k2"), .unsorted)

        rig.client.holdFetch = false
        await load.value

        XCTAssertEqual(rig.store.state(forID: "gphotos:oliver-album:k2"), .skipped, "the server's listing must replace the saved one")
        XCTAssertEqual(reopened.currentItem?.id, "gphotos:oliver-album:k3", "the fetch must not move the user off their card")
        XCTAssertNil(reopened.remoteError)
    }

    func testOfflineFirstOpenWithNoSavedListingShowsError() async throws {
        let container = try TestSupport.inMemoryContainer()
        let client = FakeClient()
        client.unreachable = true
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("remote-album-test-\(UUID().uuidString)")
        let viewModel = DeckViewModel(
            remoteAlbum: RemoteAlbumService(albumId: client.albumId, client: client, storageDirectory: dir),
            title: "Oliver! album", sortStore: SortStore(context: container.mainContext))
        await viewModel.loadRemote()
        XCTAssertNotNil(viewModel.remoteError, "nothing saved yet: the failure must be shown, not an empty deck")
    }

    func testCountsApplyingMovesOneItem() {
        let c = RemoteAlbumCounts(total: 4, keep: 1, skip: 1, undecided: 2, downloaded: 0)
        XCTAssertEqual(c.applying(.keep, replacing: nil),
                       RemoteAlbumCounts(total: 4, keep: 2, skip: 1, undecided: 1, downloaded: 0))
        XCTAssertEqual(c.applying(.keep, replacing: .skip),
                       RemoteAlbumCounts(total: 4, keep: 2, skip: 0, undecided: 2, downloaded: 0))
    }

    func testLoadSeedsStoreFromServerAndOpensOnFirstUndecided() async throws {
        let rig = try await makeRig()
        XCTAssertNil(rig.viewModel.remoteError, "load failed: \(rig.viewModel.remoteError ?? "")")
        XCTAssertEqual(rig.viewModel.remoteCounts?.keep, 1, "counter must come from the server's counts")
        XCTAssertEqual(rig.store.state(forID: "gphotos:oliver-album:k0"), .kept, "server decision must seed the cache")
        XCTAssertEqual(rig.viewModel.currentItem?.id, "gphotos:oliver-album:k1",
                       "a resumed triage must open on the first undecided item, not item 0")
    }

    func testLeftSwipeSkipsOnServerAndNeverDeletesOrQueuesMirror() async throws {
        let rig = try await makeRig()
        let swiped = try XCTUnwrap(rig.viewModel.currentItem)

        rig.viewModel.markForDelete()  // what a LEFT swipe calls

        XCTAssertEqual(rig.store.state(forID: swiped.id), .skipped,
                       "remote left swipe must be .skipped, not .markedForDelete")
        XCTAssertTrue(rig.viewModel.pendingDeleteIDs.isEmpty,
                      "a remote skip must never show up as a pending PhotoKit delete")
        XCTAssertTrue(rig.viewModel.isRemote, "sanity: this is a remote deck")

        await rig.viewModel.flushRemotePending()
        XCTAssertEqual(rig.sent.first?.mediaKey, "k1")
        XCTAssertEqual(rig.sent.first?.decision, "skip")

        // Commit is the only path that reaches PhotoKit / the mirror queue; for
        // a remote deck it must be a no-op even right after a skip.
        await rig.viewModel.commitDeletions()
        XCTAssertNil(rig.viewModel.commitError, "commit on a remote deck must be a silent no-op")
        let mirrorJobs = try rig.container.mainContext.fetch(FetchDescriptor<MirrorJobRecord>())
        XCTAssertTrue(mirrorJobs.isEmpty, "a remote left swipe must never enqueue a mirror job")
    }

    /// The undo button in the shared-album deck: one tap returns to the
    /// swiped card, unsorted, and clears the decision on the server.
    func testUndoAfterRemoteSwipeClearsServerDecisionAndReturnsToCard() async throws {
        let rig = try await makeRig()
        let swiped = try XCTUnwrap(rig.viewModel.currentItem)
        rig.viewModel.markKept()
        await rig.viewModel.flushRemotePending()
        XCTAssertEqual(rig.sent.count, 1)
        XCTAssertFalse(rig.viewModel.undoStack.isEmpty, "a remote swipe must be undoable")

        rig.viewModel.undo()

        XCTAssertEqual(rig.store.state(forID: swiped.id), .unsorted, "undo must show the card unsorted at once")
        XCTAssertEqual(rig.viewModel.currentItem?.id, swiped.id, "undo must go back to the swiped card")
        await rig.viewModel.flushRemotePending()
        XCTAssertEqual(rig.sent.count, 2, "the undo is its own event")
        XCTAssertEqual(rig.sent.last?.mediaKey, swiped.remoteItem?.mediaKey)
        XCTAssertNil(rig.sent.last?.decision ?? nil, "undo must clear the decision on the server")
    }

    /// Offline undo is a second event; the newer one is what overrides the
    /// listing and what the server ends up with.
    func testOfflineUndoAddsASecondEvent() async throws {
        let rig = try await makeRig()
        rig.server.mode = .offline
        let swiped = try XCTUnwrap(rig.viewModel.currentItem)
        rig.viewModel.markKept()
        rig.viewModel.undo()

        XCTAssertEqual(rig.store.state(forID: swiped.id), .unsorted)
        XCTAssertEqual(rig.journal.waiting().map(\.decision), ["keep", nil])
        XCTAssertEqual(rig.journal.waitingAlbum(rig.client.albumId).decisions["k1"], .some(nil))
        XCTAssertEqual(rig.viewModel.remoteCounts?.keep, 1, "counter must move back after an offline undo")
    }

    /// Filmstrip badges in the remote deck: a skipped item gets the red X
    /// and a kept one the check, exactly like a local deck's marks. A remote
    /// skip is `.skipped`, never `.markedForDelete`, and the X used to read
    /// only the latter, so skipped Oliver! album photos showed no badge.
    func testFilmstripBadgesSkippedAndKeptRemoteItems() async throws {
        let rig = try await makeRig()
        let skipped = try XCTUnwrap(rig.viewModel.currentItem)
        rig.viewModel.markForDelete()
        let kept = try XCTUnwrap(rig.viewModel.currentItem)
        XCTAssertNotEqual(kept.id, skipped.id, "sanity: the skip advanced")
        rig.viewModel.markKept()

        XCTAssertTrue(rig.viewModel.isRejected(skipped), "a remote skip must show the filmstrip X")
        XCTAssertFalse(rig.viewModel.isKept(skipped))
        XCTAssertTrue(rig.viewModel.isKept(kept), "a remote keep must show the filmstrip check")
        XCTAssertFalse(rig.viewModel.isRejected(kept))
    }

    func testRightSwipeKeepsOnServer() async throws {
        let rig = try await makeRig()
        let swiped = try XCTUnwrap(rig.viewModel.currentItem)

        rig.viewModel.markKept()

        XCTAssertEqual(rig.store.state(forID: swiped.id), .kept)
        await rig.viewModel.flushRemotePending()
        XCTAssertEqual(rig.sent.first?.decision, "keep")
    }


    func testMarkSortedTillHereIsDisabledForRemote() async throws {
        let rig = try await makeRig()
        rig.viewModel.currentIndex = 2
        XCTAssertEqual(rig.viewModel.markSortedUpToCurrent(), 0,
                       "mass-keep would queue a download for every earlier item")
        XCTAssertTrue(rig.journal.events().isEmpty)
    }

    func testRemoteSwipeRecordsRemoteResumeKeyAndLocalSwipeOverwritesIt() throws {
        let container = try TestSupport.inMemoryContainer()
        let store = SortStore(context: container.mainContext)
        UserDefaults.standard.removeObject(forKey: SortStore.lastSwipedMonthKeyDefaultsKey)

        try store.setState(.skipped, forID: "gphotos:oliver-album:x", monthKey: "remote:oliver-album")
        XCTAssertEqual(store.state(forID: "gphotos:oliver-album:x"), .skipped)
        XCTAssertEqual(store.lastSwipedMonthKey, "remote:oliver-album",
                       "a remote swipe is where a cold launch must resume")

        try store.setState(.kept, forID: "local-id", monthKey: "2026-01")
        XCTAssertEqual(store.lastSwipedMonthKey, "2026-01", "the most recent swipe wins, local or remote")
        UserDefaults.standard.removeObject(forKey: SortStore.lastSwipedMonthKeyDefaultsKey)
    }

    /// The batched seed a remote deck uses on open (replacing ~1600 per-item
    /// saves that froze the deck): it must persist like setState, let a
    /// later pair (a queued swipe) win over an earlier one (the server's
    /// state), and update records that already exist rather than duplicate.
    func testSeedStatesPersistsBatchAndLaterPairWins() throws {
        let container = try TestSupport.inMemoryContainer()
        let store = SortStore(context: container.mainContext)
        let key = "remote:oliver-album"
        try store.setState(.kept, forID: "gphotos:oliver-album:a", monthKey: key)

        store.seedStates([
            ("gphotos:oliver-album:a", .skipped),
            ("gphotos:oliver-album:b", .unsorted),
            ("gphotos:oliver-album:b", .kept),
            ("gphotos:oliver-album:c", .skipped),
        ], monthKey: key)

        let reloaded = SortStore(context: container.mainContext)
        XCTAssertEqual(reloaded.state(forID: "gphotos:oliver-album:a"), .skipped, "existing record must be updated")
        XCTAssertEqual(reloaded.state(forID: "gphotos:oliver-album:b"), .kept, "later pair must win")
        XCTAssertEqual(reloaded.state(forID: "gphotos:oliver-album:c"), .skipped, "new record must be inserted")
        let records = try container.mainContext.fetch(FetchDescriptor<AssetSortRecord>())
        XCTAssertEqual(records.count, 3, "no duplicate records")
    }

    func testAutoOpenTargetRoutesRemoteKeyAndKeepsLocalBehavior() {
        let jan = MonthBucket(year: 2026, month: 1, assets: [])
        let mar = MonthBucket(year: 2026, month: 3, assets: [])
        let buckets = [mar, jan]  // newest first, like AppState.monthBuckets

        guard case .remoteAlbum(let albumId)? = AutoOpenTarget.resolve(
            lastSwipedKey: "remote:oliver-album", buckets: buckets) else {
            return XCTFail("a remote: key must resolve to the remote deck")
        }
        XCTAssertEqual(albumId, "oliver-album")
        guard case .remoteAlbum? = AutoOpenTarget.resolve(lastSwipedKey: "remote:oliver-album", buckets: []) else {
            return XCTFail("the remote deck needs no local months")
        }
        guard case .month(let resumed)? = AutoOpenTarget.resolve(lastSwipedKey: "2026-01", buckets: buckets) else {
            return XCTFail("a month key must resolve to that month")
        }
        XCTAssertEqual(resumed.key, "2026-01")
        guard case .month(let latest)? = AutoOpenTarget.resolve(lastSwipedKey: nil, buckets: buckets) else {
            return XCTFail("no history must open the newest month")
        }
        XCTAssertEqual(latest.key, "2026-03")
        guard case .month(let stale)? = AutoOpenTarget.resolve(lastSwipedKey: "1999-01", buckets: buckets) else {
            return XCTFail("an unknown month key must fall back to the newest month")
        }
        XCTAssertEqual(stale.key, "2026-03")
        XCTAssertNil(AutoOpenTarget.resolve(lastSwipedKey: nil, buckets: []))
    }

    func testWireKindAndHasVideoDecodeToVideoURL() throws {
        let json = """
        {"counts":{"total":3,"keep":0,"skip":0,"undecided":3,"downloaded":0},
         "items":[
          {"mediaKey":"p","thumbUrl":"https://x/p","width":1,"height":1,"captureMs":1,"decision":null,"kind":"photo","hasVideo":false},
          {"mediaKey":"v","thumbUrl":"https://x/v","width":1,"height":1,"captureMs":2,"decision":null,"kind":"video","hasVideo":true},
          {"mediaKey":"u","thumbUrl":"https://x/u","width":1,"height":1,"captureMs":3,"decision":null,"kind":"video","hasVideo":false}
         ]}
        """
        let items = try HTTPRemoteAlbumClient.decodeSnapshot(Data(json.utf8), albumId: "a").items
        XCTAssertEqual(items.map(\.kind), [.photo, .video, .video])
        XCTAssertNil(items[0].videoURL, "a photo has no video URL")
        let url = try XCTUnwrap(items[1].videoURL, "a cached video must carry its server URL")
        XCTAssertTrue(url.path.hasSuffix("/album/a/video/v"), "got \(url)")
        XCTAssertTrue(url.absoluteString.contains("token="), "AVPlayer cannot send a header; the token rides the query")
        XCTAssertNil(items[2].videoURL, "an uncached video must have no URL so the deck disables play")
        XCTAssertEqual(items.map { DeckItem.remote($0).hasPlayableVideo }, [false, true, false])
        XCTAssertEqual(items.map { DeckItem.remote($0).isVideo }, [false, true, true])
    }

    func testWireHasDisplayDecodesToDisplayURLAndMissingKeyMeansNone() throws {
        let json = """
        {"counts":{"total":3,"keep":0,"skip":0,"undecided":3,"downloaded":0},
         "items":[
          {"mediaKey":"a","thumbUrl":"https://x/a","width":1,"height":1,"captureMs":1,"decision":null,"kind":"photo","hasVideo":false,"hasDisplay":true},
          {"mediaKey":"b","thumbUrl":"https://x/b","width":1,"height":1,"captureMs":2,"decision":null,"kind":"photo","hasVideo":false,"hasDisplay":false},
          {"mediaKey":"c","thumbUrl":"https://x/c","width":1,"height":1,"captureMs":3,"decision":null,"kind":"video","hasVideo":false}
         ]}
        """
        let items = try HTTPRemoteAlbumClient.decodeSnapshot(Data(json.utf8), albumId: "a").items
        let url = try XCTUnwrap(items[0].displayURL, "a cached display image must carry its server URL")
        XCTAssertTrue(url.path.hasSuffix("/album/a/display/a"), "got \(url)")
        XCTAssertTrue(url.absoluteString.contains("token="))
        XCTAssertNil(items[1].displayURL, "hasDisplay false: the card keeps the thumb")
        XCTAssertNil(items[2].displayURL, "a server that predates the key must decode, with no display URL")
    }

    /// The card behind the deck is promoted to the current card on swipe, so it
    /// must be the sharp display image whenever that is already on disk; the
    /// 600x800pt fixture thumb (3x scale, so compared in points) is the stand-in only when it is not.
    func testPeekImageIsDisplayWhenCachedAndThumbWhenNot() async throws {
        RemoteDisplayCache.removeAll()
        let key = "peek-test"
        let item = DeckItem.remote(RemoteAlbumItem(
            albumId: "a", mediaKey: key, captureMs: 0, width: 600, height: 800, decision: nil,
            thumbnailURL: RemoteAlbumFixtures.thumbnailURL(mediaKey: key),
            displayURL: RemoteAlbumFixtures.displayURL(mediaKey: key)
        ))
        let size = CGSize(width: 600, height: 800)
        let beforeImage = await ThumbnailLoader.bestAvailableImage(for: item, targetSize: size)
        let before = try XCTUnwrap(beforeImage)
        XCTAssertEqual(before.size.width, 600, "display not on disk yet: the thumb")
        try await RemoteDisplayCache.prefetch(RemoteAlbumFixtures.displayURL(mediaKey: key))
        let afterImage = await ThumbnailLoader.bestAvailableImage(for: item, targetSize: size)
        let after = try XCTUnwrap(afterImage)
        XCTAssertEqual(after.size.width, 1800, "display on disk: the card behind must be the sharp one")
    }

    func testDeckItemIdsAndGateAccessors() {
        let remote = DeckItem.remote(RemoteAlbumItem(
            albumId: "a", mediaKey: "m", captureMs: 0, width: 1, height: 1, decision: nil,
            thumbnailURL: URL(string: "fixture://m")!
        ))
        XCTAssertEqual(remote.id, "gphotos:a:m")
        XCTAssertTrue(remote.isRemote)
        XCTAssertNil(remote.phAsset, "remote items must never expose a PHAsset (that is the PhotoKit gate)")
    }

    // MARK: remote trim

    func testWireTrimDecodesAndNullMeansUntrimmed() throws {
        let json = """
        {"counts":{"total":2,"keep":0,"skip":0,"undecided":2,"downloaded":0},
         "items":[
          {"mediaKey":"a","thumbUrl":"https://x/a","width":1,"height":1,"captureMs":1,"decision":null,"kind":"video","hasVideo":true,"trim":{"startSec":1.5,"endSec":4.25}},
          {"mediaKey":"b","thumbUrl":"https://x/b","width":1,"height":1,"captureMs":2,"decision":null,"kind":"video","hasVideo":true,"trim":null}
         ]}
        """
        let items = try HTTPRemoteAlbumClient.decodeSnapshot(Data(json.utf8), albumId: "a").items
        XCTAssertEqual(items[0].trim, RemoteTrim(startSec: 1.5, endSec: 4.25))
        XCTAssertNil(items[1].trim, "a null trim on the wire is an untrimmed video")
    }

    func testSaveRemoteTrimIsJournaledAndAFailedSaveKeepsTheOldOne() async throws {
        let rig = try await makeRig()
        let item = try XCTUnwrap(rig.viewModel.currentItem)
        XCTAssertNil(rig.viewModel.remoteTrim(for: item))

        let ok = await rig.viewModel.saveRemoteTrim(RemoteTrim(startSec: 1, endSec: 2), on: item)
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.journal.events().map(\.mediaKey), ["k1"], "must journal the card's own mediaKey")
        XCTAssertEqual(rig.journal.events().first?.endSec, 2)
        XCTAssertEqual(rig.viewModel.remoteTrim(for: item), RemoteTrim(startSec: 1, endSec: 2),
                       "a saved trim must be what reopening the trim bar shows")

        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: rig.journalURL.path)
        let failed = await rig.viewModel.saveRemoteTrim(RemoteTrim(startSec: 0, endSec: 3), on: item)
        XCTAssertFalse(failed, "an unsaved trim must keep the old one")
        XCTAssertTrue(rig.viewModel.notSaved)
        XCTAssertEqual(rig.viewModel.remoteTrim(for: item), RemoteTrim(startSec: 1, endSec: 2))
    }
}
