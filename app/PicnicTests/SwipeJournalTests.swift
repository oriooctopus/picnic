import XCTest
import SwiftData
@testable import Picnic

@MainActor
final class SwipeJournalTests: XCTestCase {
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("SwipeJournal.jsonl") }
    private var uploaded: [[SwipeJournal.Event]] = []
    private var failUploads = false
    /// A ModelContext crashes once its container is released, so tests keep every container here.
    private var containers: [ModelContainer] = []

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("swipejournal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        uploaded = []
        failUploads = false
        containers = []
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeJournal() -> SwipeJournal {
        SwipeJournal(url: url, upload: { [unowned self] events in
            if self.failUploads { throw URLError(.notConnectedToInternet) }
            self.uploaded.append(events)
        }, drainDelay: nil)
    }

    private func makeStore(_ container: ModelContainer, journal: SwipeJournal?) -> SortStore {
        containers.append(container)
        return SortStore(context: container.mainContext, journal: journal)
    }

    private func keep(_ c: ModelContainer) -> ModelContainer { containers.append(c); return c }

    func testAppendSurvivesReload() {
        let journal = makeJournal()
        journal.append(itemId: "a", monthKey: "2026-12", state: "kept")
        journal.append(itemId: "b", monthKey: "2026-12", state: "markedForDelete")
        let reloaded = makeJournal()
        XCTAssertEqual(reloaded.events().map(\.itemId), ["a", "b"])
        XCTAssertEqual(reloaded.latestStates()["b"]?.state, "markedForDelete")
    }

    func testAppendAfterTornLineKeepsTheNewEvent() throws {
        let journal = makeJournal()
        journal.append(itemId: "a", monthKey: "m", state: "kept")
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"eventId\":\"torn".utf8))
        try handle.close()
        journal.append(itemId: "b", monthKey: "m", state: "kept")
        XCTAssertEqual(makeJournal().events().map(\.itemId), ["a", "b"])
    }

    func testLatestStateLaterEventWins() {
        let journal = makeJournal()
        journal.append(itemId: "a", monthKey: "m", state: "markedForDelete")
        journal.append(itemId: "a", monthKey: "m", state: "unsorted")
        XCTAssertEqual(journal.latestStates()["a"]?.state, "unsorted")
    }

    func testDrainAdvancesOffsetOnlyOnSuccessAndResendsAfterFailure() async {
        let journal = makeJournal()
        journal.append(itemId: "a", monthKey: "m", state: "kept")
        failUploads = true
        await journal.drain(ignoreBackoff: true)
        XCTAssertEqual(uploaded.count, 0)
        failUploads = false
        await journal.drain(ignoreBackoff: true)
        XCTAssertEqual(uploaded.map { $0.map(\.itemId) }, [["a"]])
        journal.append(itemId: "b", monthKey: "m", state: "kept")
        await journal.drain(ignoreBackoff: true)
        XCTAssertEqual(uploaded.map { $0.map(\.itemId) }, [["a"], ["b"]], "acked events are not re-sent")
        // A fresh instance reads the same ack file.
        await makeJournal().drain(ignoreBackoff: true)
        XCTAssertEqual(uploaded.count, 2)
    }

    func testFailedDrainBacksOffUnlessIgnored() async {
        let journal = makeJournal()
        journal.append(itemId: "a", monthKey: "m", state: "kept")
        failUploads = true
        await journal.drain()
        failUploads = false
        await journal.drain()
        XCTAssertEqual(uploaded.count, 0, "inside the backoff window")
        await journal.drain(ignoreBackoff: true)
        XCTAssertEqual(uploaded.count, 1)
    }

    func testDrainBatchesAtFiveHundred() async {
        let journal = makeJournal()
        for i in 0..<1201 { journal.append(itemId: "i\(i)", monthKey: "m", state: "kept") }
        await journal.drain(ignoreBackoff: true)
        XCTAssertEqual(uploaded.map(\.count), [500, 500, 201])
        XCTAssertEqual(uploaded.flatMap { $0 }.count, Set(uploaded.flatMap { $0.map(\.eventId) }).count)
    }

    func testSetStateJournalsAndSeedStatesDoesNot() throws {
        let journal = makeJournal()
        let store = makeStore(try TestSupport.inMemoryContainer(), journal: journal)
        store.setState(.kept, forID: "a", monthKey: "2026-12")
        store.setState(.unsorted, forID: "a", monthKey: "2026-12", recordsActivity: false)
        store.seedStates([("r", .skipped)], monthKey: "remote:x")
        XCTAssertEqual(journal.events().map(\.state), ["kept", "unsorted"])
        XCTAssertEqual(store.state(forID: "r"), .skipped)
    }

    func testMonthToggleJournals() throws {
        let journal = makeJournal()
        let store = makeStore(try TestSupport.inMemoryContainer(), journal: journal)
        store.setMonthManuallySorted(true, monthKey: "2026-11")
        store.setMonthManuallySorted(false, monthKey: "2026-11")
        let events = journal.events()
        XCTAssertEqual(events.map(\.itemId), ["month:2026-11", "month:2026-11"])
        XCTAssertEqual(events.map(\.state), ["sorted", "unsorted"])
    }

    func testRestoreFromJournalIntoEmptyStore() throws {
        let journal = makeJournal()
        journal.append(itemId: "a", monthKey: "2026-12", state: "kept")
        journal.append(itemId: "b", monthKey: "2026-12", state: "markedForDelete")
        journal.append(itemId: "b", monthKey: "2026-12", state: "deleted")
        journal.append(itemId: "month:2026-11", monthKey: "2026-11", state: "sorted")
        let lines = journal.events().count
        let container = try TestSupport.inMemoryContainer()
        let store = makeStore(container, journal: journal)
        XCTAssertEqual(store.state(forID: "a"), .kept)
        XCTAssertEqual(store.state(forID: "b"), .deleted)
        XCTAssertTrue(store.isMonthManuallySorted("2026-11"))
        XCTAssertEqual(store.streakCount, 0, "restore is not a user action")
        XCTAssertEqual(journal.events().count, lines, "restore must not journal")
        let records = try container.mainContext.fetch(FetchDescriptor<AssetSortRecord>())
        XCTAssertEqual(Set(records.map(\.assetLocalID)), ["a", "b"])
    }

    func testRestoreSkippedWhenStoreNotEmpty() throws {
        let journal = makeJournal()
        journal.append(itemId: "a", monthKey: "2026-12", state: "kept")
        let container = try TestSupport.inMemoryContainer()
        container.mainContext.insert(AssetSortRecord(assetLocalID: "x", monthKey: "2026-12", state: .skipped))
        try container.mainContext.save()
        let store = makeStore(container, journal: journal)
        XCTAssertEqual(store.state(forID: "x"), .skipped)
        XCTAssertEqual(store.state(forID: "a"), .unsorted)
    }

    func testServerRestoreSeedsEmptyStoreAndSkipsOnFailureOrNonEmpty() async throws {
        let latest = ["a": SwipeJournal.Latest(state: "kept", monthKey: "m", at: "2026-12-01T00:00:00.000Z")]
        let empty = makeStore(try TestSupport.inMemoryContainer(), journal: nil)
        let n = await empty.restoreFromServerIfEmpty(fetch: { latest })
        XCTAssertEqual(n, 1)
        XCTAssertEqual(empty.state(forID: "a"), .kept)

        let failing = makeStore(try TestSupport.inMemoryContainer(), journal: nil)
        let none = await failing.restoreFromServerIfEmpty(fetch: { throw URLError(.notConnectedToInternet) })
        XCTAssertEqual(none, 0)

        let filled = makeStore(try TestSupport.inMemoryContainer(), journal: nil)
        filled.setState(.kept, forID: "z", monthKey: "m")
        let skipped = await filled.restoreFromServerIfEmpty(fetch: { latest })
        XCTAssertEqual(skipped, 0)
        XCTAssertEqual(filled.state(forID: "a"), .unsorted)
    }

    func testDeleteFilesRemovesJournalAndAck() async {
        let journal = makeJournal()
        journal.append(itemId: "a", monthKey: "m", state: "kept")
        await journal.drain(ignoreBackoff: true)
        SwipeJournal.deleteFiles(at: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: SwipeJournal.ackURL(for: url).path))
    }

    func testQuarantineMovesStoreFilesAndNeverDeletes() throws {
        let store = dir.appendingPathComponent("default.store")
        for suffix in ["", "-shm", "-wal"] { try Data("x".utf8).write(to: URL(fileURLWithPath: store.path + suffix)) }
        let moved = try PersistenceController.quarantineStore(at: store, stamp: 7)
        XCTAssertEqual(moved.map(\.lastPathComponent), ["default.store.corrupt-7", "default.store-shm.corrupt-7", "default.store-wal.corrupt-7"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.path))
        for url in moved { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)) }
    }

    func testLaunchDrainDrainsTheJournal() async throws {
        let journal = makeJournal()
        journal.append(itemId: "a", monthKey: "m", state: "kept")
        let runtime = JobRuntime(
            context: ModelContext(keep(try TestSupport.inMemoryContainer())), pathSource: FakePathSource(),
            existingAssetIDs: { _ in [] },
            fetchStatus: { throw URLError(.notConnectedToInternet) },
            swipeJournal: journal)
        defer { runtime.mirrorQueue.stopPolling() }
        await runtime.launch(authorization: .authorized)
        XCTAssertEqual(uploaded.map { $0.map(\.itemId) }, [["a"]])
    }

    func testBackfillWritesExistingHistoryOnceAndNotAgain() throws {
        let container = try TestSupport.inMemoryContainer()
        let ctx = container.mainContext
        let kept = AssetSortRecord(assetLocalID: "a", monthKey: "2026-10", state: .kept)
        kept.updatedAt = Date(timeIntervalSince1970: 1_700_000_000)
        ctx.insert(kept)
        ctx.insert(AssetSortRecord(assetLocalID: "u", monthKey: "2026-10", state: .unsorted))
        ctx.insert(AssetSortRecord(assetLocalID: "gphotos:" + String(repeating: "x", count: 80), monthKey: "remote:x", state: .skipped))
        ctx.insert(MonthSortMeta(monthKey: "2026-09", manuallyMarkedSorted: true))
        try ctx.save()
        let journal = makeJournal()
        _ = makeStore(container, journal: journal)
        let events = journal.events()
        XCTAssertEqual(Set(events.map(\.itemId)), ["a", "month:2026-09", "gphotos:" + String(repeating: "x", count: 80)])
        XCTAssertTrue(events.allSatisfy { $0.eventId.hasPrefix("backfill-") && $0.eventId.count <= 64 })
        XCTAssertEqual(events.first { $0.itemId == "a" }?.at, SwipeJournal.isoString(Date(timeIntervalSince1970: 1_700_000_000)))
        XCTAssertEqual(events.first { $0.itemId == "month:2026-09" }?.state, "sorted")
        _ = makeStore(container, journal: makeJournal())
        XCTAssertEqual(makeJournal().events().count, 3, "the journal file exists now, so a second init must not backfill again")
    }

    func testBackfillOnEmptyStoreWritesNothing() throws {
        let journal = makeJournal()
        _ = makeStore(try TestSupport.inMemoryContainer(), journal: journal)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
