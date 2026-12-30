import XCTest
import SwiftData
@testable import Picnic

/// Import of the old files, rebuild, the deck refusing to move, delivery
/// triggers, a half-written line and the server's gap ranges.
@MainActor
final class JournalWiringTests: XCTestCase {
    private var server: MockEventServer!
    private var dir: URL!
    private var containers: [ModelContainer] = []

    private var journalURL: URL { dir.appendingPathComponent("EventJournal.jsonl") }

    override func setUpWithError() throws {
        server = MockEventServer()
        MockEventServer.current = server
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("wiring-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        UserDefaults.standard.set(false, forKey: DeckViewModel.loadedOnlyDefaultsKey)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: DeckViewModel.loadedOnlyDefaultsKey)
    }

    private func journal(delay: TimeInterval? = nil) -> EventJournal {
        EventJournal(url: journalURL, send: server.send, drainDelay: delay, build: "b")
    }

    private func store(_ journal: EventJournal, legacy: LegacySources = .none) throws -> SortStore {
        let container = try TestSupport.inMemoryContainer()
        containers.append(container)
        return SortStore(context: container.mainContext, journal: journal, legacy: legacy)
    }

    private func eventually(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<150 where !done() { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertTrue(done(), what)
    }

    private func items(_ post: [String: Any]) -> [String] {
        (post["events"] as? [[String: Any]] ?? []).compactMap { $0["itemId"] as? String }
    }

    // MARK: D, the upgrade import

    func testUpgradeImportsTheOldShapeAndSurfacesTheTornLine() throws {
        let asset = #"{"creationDate":"2026-01-01T00:00:00.000Z","pixelWidth":4032,"pixelHeight":3024,"mediaType":"image"}"#
        func line(_ n: Int) -> String {
            #"{"eventId":"old-\#(n)","itemId":"item\#(n)","monthKey":"2026-01","state":"kept","at":"2026-01-0\#(n)T00:00:00.000Z","asset":\#(asset)}"#
        }
        let old = dir.appendingPathComponent("SwipeJournal.jsonl")
        try Data([line(1), #"{"eventId":"old-torn","ite"#, line(2), line(3)].joined(separator: "\n").appending("\n").utf8)
            .write(to: old)
        let albums = dir.appendingPathComponent("remote-album")
        try FileManager.default.createDirectory(at: albums.appendingPathComponent("al"), withIntermediateDirectories: true)
        try Data(#"[{"mediaKey":"m1","decision":"skip"}]"#.utf8)
            .write(to: albums.appendingPathComponent("al/pending.json"))

        let j = journal()
        _ = try store(j, legacy: LegacySources(swipeJournalURL: old, albumsDirectory: albums))

        XCTAssertEqual(j.events().count, 4)
        XCTAssertEqual(j.events().compactMap(\.itemId), ["item1", "item2", "item3"])
        XCTAssertEqual(j.events().first?.asset?.pixelWidth, 4032)
        XCTAssertEqual(j.problems.map(\.reason), ["Unreadable old history lines: 1"])
        XCTAssertEqual(journal().problems.count, 1, "still listed after a relaunch")
    }

    func testTheShippedAppReadsTheOldFilesFromTheirRealPlaces() throws {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        XCTAssertEqual(LegacySources.app.swipeJournalURL?.path, support.path + "/SwipeJournal.jsonl")
        XCTAssertEqual(LegacySources.app.albumsDirectory?.path, support.path + "/remote-album")
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Picnic/App/AppState.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("legacy: .app)\n        #endif"), "the release build imports")
    }

    // MARK: E, a lost store

    func testSwipeGroupAndMonthComeBackIntoAFreshStore() throws {
        let first = try store(journal())
        try first.setState(.kept, forID: "a", monthKey: "2026-01")
        try first.markGroupResolved("g")
        try first.setMonthManuallySorted(true, monthKey: "2026-02")

        let rebuilt = try store(journal())
        XCTAssertEqual(rebuilt.state(forID: "a"), .kept)
        XCTAssertTrue(rebuilt.isGroupResolved("g"))
        XCTAssertTrue(rebuilt.isMonthManuallySorted("2026-02"))
    }

    // MARK: F, the on-phone deck

    private func asset(_ id: String) -> OnDevicePersistenceTests.FakeAsset {
        let a = OnDevicePersistenceTests.FakeAsset()
        a.fakeID = id
        return a
    }

    func testOnPhoneDeckStaysPutWhenNothingCanBeSaved() throws {
        let sortStore = try store(journal())
        let assets = ["a", "b", "c", "d"].map(asset)
        let deck = DeckViewModel(month: MonthBucket(year: 2026, month: 1, assets: assets), sortStore: sortStore,
                                 photoLibrary: PhotoLibraryService(),
                                 mirrorQueue: MirrorQueueStore(context: containers[0].mainContext))
        deck.markKept()
        let card = try XCTUnwrap(deck.currentItem?.id)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: journalURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journalURL.path) }

        func refused(_ what: String, _ action: () -> Void) {
            deck.notSaved = false
            action()
            XCTAssertTrue(deck.notSaved, "\(what) must say Not saved")
            XCTAssertEqual(deck.currentItem?.id, card, "\(what) must leave the card")
        }
        refused("keep") { deck.markKept() }
        refused("delete") { deck.markForDelete() }
        refused("undo") { XCTAssertNil(deck.undo()) }
        refused("compare") {
            XCTAssertFalse(deck.resolveCompareGroup(toDelete: [assets[1]], keeping: [assets[2]], groupID: "g"))
        }
        XCTAssertEqual(sortStore.state(forID: card), .unsorted)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journalURL.path)
        deck.skip()
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: journalURL.path)
        deck.notSaved = false
        XCTAssertEqual(deck.markSortedUpToCurrent(), 0)
        XCTAssertTrue(deck.notSaved, "mark sorted till here must say Not saved")
    }

    // MARK: H, delivery triggers

    private func runtime(_ journal: EventJournal) throws -> JobRuntime {
        let container = try TestSupport.inMemoryContainer()
        containers.append(container)
        return JobRuntime(context: container.mainContext, pathSource: FakePathSource(),
                          existingAssetIDs: { _ in [] },
                          fetchStatus: { throw URLError(.notConnectedToInternet) },
                          eventJournal: journal)
    }

    func testLaunchWithoutPhotoAccessStillSends() async throws {
        let j = journal()
        try j.append([.group("a", resolved: true)])
        let jobs = try runtime(j)
        jobs.launchWithoutDrain()
        try await eventually("sent") { j.waiting().isEmpty }
    }

    func testForegroundSendsDuringBackoff() async throws {
        let j = journal()
        let jobs = try runtime(j)
        defer { jobs.mirrorQueue.stopPolling() }
        try j.append([.group("a", resolved: true)])
        server.mode = .offline
        jobs.launchWithoutDrain()
        try await Task.sleep(nanoseconds: 500_000_000)
        server.mode = .ok
        await jobs.scenePhaseChanged(active: true)
        XCTAssertEqual(j.waiting().count, 0)
    }

    func testAFailureIsRetriedByItself() async throws {
        server.mode = .offline
        let j = journal(delay: 0.05)
        try j.append([.group("a", resolved: true)])
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(j.waiting().count, 1)
        server.mode = .ok
        try await eventually("sent with no further call") { j.waiting().isEmpty }
    }

    // MARK: I, a full disk

    func testHalfWrittenLineIsTruncatedAndTheNextAppendIsIntact() throws {
        let j = journal()
        let sortStore = try store(j)
        try sortStore.setState(.kept, forID: "a", monthKey: "2026-01")
        let before = try Data(contentsOf: journalURL)
        let real = j.writeData
        j.writeData = { handle, data in
            try handle.write(contentsOf: data.prefix(data.count / 2))
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let deck = DeckViewModel(month: MonthBucket(year: 2026, month: 1, assets: [asset("b")]), sortStore: sortStore,
                                 photoLibrary: PhotoLibraryService(),
                                 mirrorQueue: MirrorQueueStore(context: containers[0].mainContext))
        deck.markKept()
        XCTAssertTrue(deck.notSaved, "the UI says Not saved")
        XCTAssertEqual(try Data(contentsOf: journalURL), before)
        j.writeData = real
        try sortStore.setState(.kept, forID: "c", monthKey: "2026-01")
        XCTAssertEqual(journal().events().compactMap(\.itemId), ["a", "c"])
        XCTAssertTrue(journal().problems.isEmpty)
    }

    // MARK: J, behaviour the old tests covered

    func testBackoffHoldsUnlessIgnored() async throws {
        let j = journal()
        try j.append([.group("a", resolved: true)])
        server.mode = .offline
        await j.drain()
        server.mode = .ok
        await j.drain()
        XCTAssertEqual(server.posts.count, 0, "inside the backoff window")
        await j.drain(ignoreBackoff: true)
        XCTAssertEqual(server.posts.count, 1)
    }

    func testAnUndoIsSentAfterTheKeepItUndoes() async throws {
        let j = journal()
        try j.append([.albumDecision(albumId: "al", mediaKey: "m", decision: "keep")])
        server.mode = .offline
        await j.drain()
        try j.append([.albumDecision(albumId: "al", mediaKey: "m", decision: nil)])
        XCTAssertEqual(j.waitingAlbum("al").decisions["m"], .some(nil), "the undo wins while both wait")
        server.mode = .ok
        await j.drain(ignoreBackoff: true)
        let sent = try XCTUnwrap(server.posts.last?["events"] as? [[String: Any]])
        XCTAssertEqual(sent.map { $0["decision"] as? String }, ["keep", nil])
        XCTAssertTrue(j.waiting().isEmpty)
    }

    func testARefusedSwipeIsKeptAndVisible() async throws {
        server.refusedMediaKeys = ["a"]
        let j = journal()
        let sortStore = try store(j)
        try sortStore.setState(.kept, forID: "a", monthKey: "2026-01")
        await j.drain()
        XCTAssertEqual(sortStore.state(forID: "a"), .kept, "not reverted")
        XCTAssertEqual(j.problems.map(\.reason), ["unknown photo"])
    }

    func testAGapRangeResendsWhatThePhoneHasAndCountsTheRest() async throws {
        let j = journal()
        let sortStore = try store(j)
        for item in ["a", "b", "c", "d"] { try sortStore.setState(.kept, forID: item, monthKey: "2026-01") }
        await j.drain()
        server.missingOverride = (ranges: [[3, 7]], count: 5)
        await j.drain()
        XCTAssertEqual(server.posts.count, 3)
        XCTAssertEqual(items(server.posts[2]), ["c", "d"])
        XCTAssertEqual(j.unsupplied, 3)
    }
}
