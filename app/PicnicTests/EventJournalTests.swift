import XCTest
import SwiftData
@testable import Picnic

/// A stand-in for the box's POST /events and GET /events/restore, reached
/// through a real URLSession so the request the app builds is what gets read.
final class MockEventServer {
    enum Mode: Equatable {
        case ok, offline, timeout, status(Int), html, noHeld
        /// Stores the events, then the reply never arrives.
        case dropReply
    }

    static var current: MockEventServer!

    var mode: Mode = .ok
    /// eventId -> event as received.
    var stored: [String: [String: Any]] = [:]
    var omitFromHeld: Set<String> = []
    /// Photos the server stores but refuses: named in `held` and in `problems`.
    var refusedMediaKeys: Set<String> = []
    /// A POST carrying this eventId is answered 500.
    var failPostsContaining: String?
    var highestSeqOverride: Int?
    /// Numbers the server says it lacks, as ranges, on every reply while set.
    var missingOverride: (ranges: [[Int]], count: Int)?
    var restoreBody: [String: Any] = ["items": [:], "groups": [:], "albums": [:]]
    /// Body of every POST /events that reached the server.
    var posts: [[String: Any]] = []
    var headers: [[String: String]] = []

    lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockEventProtocol.self]
        return URLSession(configuration: config)
    }()

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }

    func storedEvents(kind: String) -> [[String: Any]] {
        stored.values.filter { $0["kind"] as? String == kind }
    }

    fileprivate func reply(to request: URLRequest, body: Data?) throws -> (Int, Data) {
        headers.append(request.allHTTPHeaderFields ?? [:])
        switch mode {
        case .offline: throw URLError(.notConnectedToInternet)
        case .timeout: throw URLError(.timedOut)
        case .status(let code):
            // A body that would pass as a full receipt, so only the status
            // says these were not taken.
            let sent = (try? JSONSerialization.jsonObject(with: body ?? Data())) as? [String: Any]
            let ids = (sent?["events"] as? [[String: Any]] ?? []).compactMap { $0["eventId"] as? String }
            let install = sent?["install"] as? [String: Any]
            return (code, try JSONSerialization.data(withJSONObject: [
                "held": ids, "problems": [Any](),
                "install": ["installId": install?["installId"] ?? "", "held": ids.count,
                            "highestSeq": 0, "missing": [Any](), "missingCount": 0],
            ]))
        case .html: return (200, Data("<html>Sign in to Wi-Fi</html>".utf8))
        case .ok, .noHeld, .dropReply: break
        }
        if request.url?.path == "/events/restore" {
            return (200, try JSONSerialization.data(withJSONObject: restoreBody))
        }
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body ?? Data()) as? [String: Any])
        posts.append(json)
        let install = try XCTUnwrap(json["install"] as? [String: Any])
        let installId = try XCTUnwrap(install["installId"] as? String)
        let elements = try XCTUnwrap(json["events"] as? [[String: Any]])
        if let bad = failPostsContaining, elements.contains(where: { $0["eventId"] as? String == bad }) {
            return (500, Data(#"{"error":"nope"}"#.utf8))
        }
        var problems: [[String: Any]] = []
        var held: [String] = []
        for event in try XCTUnwrap(json["events"] as? [[String: Any]]) {
            let id = try XCTUnwrap(event["eventId"] as? String)
            if omitFromHeld.contains(id) { continue }
            stored[id] = event
            held.append(id)
            if let install = event["installId"] as? String, let seq = event["seq"] as? Int,
               stored.contains(where: { $0.key != id && $0.value["installId"] as? String == install
                                        && $0.value["seq"] as? Int == seq }) {
                problems.append(["eventId": id, "index": held.count - 1, "reason": "seq is also used"])
            }
            if let key = (event["mediaKey"] ?? event["itemId"]) as? String, refusedMediaKeys.contains(key) {
                problems.append(["eventId": id, "index": held.count - 1, "reason": "unknown photo"])
            }
        }
        if mode == .dropReply { throw URLError(.networkConnectionLost) }
        let seqs = Set(stored.values.filter { $0["installId"] as? String == installId }.compactMap { $0["seq"] as? Int })
        let phoneHighest = install["highestSeq"] as? Int ?? 0
        let top = max(phoneHighest, seqs.max() ?? 0)
        let missing = top > 0 ? (1...top).filter { !seqs.contains($0) } : []
        var reply: [String: Any] = [
            "held": held,
            "problems": problems,
            "install": [
                "installId": installId, "held": seqs.count,
                "highestSeq": highestSeqOverride ?? (seqs.max() ?? 0),
                "missing": missingOverride?.ranges ?? missing.map { [$0, $0] },
                "missingCount": missingOverride?.count ?? missing.count,
            ],
        ]
        highestSeqOverride = nil
        if mode == .noHeld { reply["held"] = nil }
        return (200, try JSONSerialization.data(withJSONObject: reply))
    }
}

private final class MockEventProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 65536)
            stream.open()
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(contentsOf: buffer[0..<n])
            }
            stream.close()
            body = data
        }
        do {
            let (status, data) = try MockEventServer.current.reply(to: request, body: body)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

/// Every sorting action is on the phone's disk before the card moves, carries
/// an id and a sequence number, and waits until the server names it. Each
/// delivery test ends on "events made == events stored at the server".
@MainActor
final class EventJournalTests: XCTestCase {
    private var server: MockEventServer!
    private var dir: URL!
    private var containers: [ModelContainer] = []

    private var journalURL: URL { dir.appendingPathComponent("EventJournal.jsonl") }
    private var oldJournalURL: URL { dir.appendingPathComponent("SwipeJournal.jsonl") }
    private var albumsURL: URL { dir.appendingPathComponent("remote-album") }

    override func setUpWithError() throws {
        server = MockEventServer()
        MockEventServer.current = server
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("events-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        UserDefaults.standard.set(false, forKey: DeckViewModel.loadedOnlyDefaultsKey)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: DeckViewModel.loadedOnlyDefaultsKey)
    }

    /// A new object over the same file is what a relaunch after a kill sees.
    private func journal() -> EventJournal {
        EventJournal(url: journalURL, send: server.send, drainDelay: nil, build: "test-build")
    }

    private func store(_ journal: EventJournal, legacy: LegacySources = .none,
                       container: ModelContainer? = nil,
                       library: RestoreLibrary = .everyID) throws -> SortStore {
        let c = try container ?? TestSupport.inMemoryContainer()
        containers.append(c)
        return SortStore(context: c.mainContext, journal: journal, legacy: legacy, library: library)
    }

    private func ids(_ j: EventJournal) -> Set<String> { Set(j.events().map(\.eventId)) }

    private func swipes(_ store: SortStore, _ items: [String]) throws {
        for item in items { try store.setState(.kept, forID: item, monthKey: "2026-01") }
    }

    private func assertAllDelivered(_ j: EventJournal, made: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(ids(j).count, made, "events made", file: file, line: line)
        XCTAssertEqual(Set(server.stored.keys), ids(j), "events made must equal events stored", file: file, line: line)
        XCTAssertEqual(j.waiting().count, 0, "nothing may still wait", file: file, line: line)
    }

    // MARK: kills

    func testKilledAfterSaveBeforeSend() async throws {
        try swipes(store(journal()), ["a", "b", "c"])
        let relaunched = journal()
        XCTAssertEqual(relaunched.waiting().count, 3)
        await relaunched.drain()
        assertAllDelivered(relaunched, made: 3)
    }

    func testKilledAfterServerStoredButBeforeReply() async throws {
        let first = journal()
        try swipes(store(first), ["a", "b"])
        server.mode = .dropReply
        await first.drain()
        XCTAssertEqual(server.stored.count, 2)
        XCTAssertEqual(first.waiting().count, 2, "no reply means not held")

        server.mode = .ok
        let relaunched = journal()
        await relaunched.drain()
        assertAllDelivered(relaunched, made: 2)
        XCTAssertEqual(server.posts.count, 2, "the same events are sent twice and stored once")
    }

    // MARK: anything but the server naming the id leaves it waiting

    private func assertWaitsThrough(_ mode: MockEventServer.Mode, file: StaticString = #filePath, line: UInt = #line) async throws {
        let j = journal()
        try swipes(store(j), ["a", "b"])
        server.mode = mode
        await j.drain(ignoreBackoff: true)
        XCTAssertEqual(j.waiting().count, 2, "\(mode) must not count as delivered", file: file, line: line)
        XCTAssertEqual(journal().waiting().count, 2, "still waiting after a relaunch", file: file, line: line)
        server.mode = .ok
        await j.drain(ignoreBackoff: true)
        assertAllDelivered(j, made: 2, file: file, line: line)
    }

    func testOfflineKeepsEventsWaiting() async throws { try await assertWaitsThrough(.offline) }
    func testTimeoutKeepsEventsWaiting() async throws { try await assertWaitsThrough(.timeout) }
    func testServerErrorKeepsEventsWaiting() async throws { try await assertWaitsThrough(.status(500)) }
    func testNotFoundKeepsEventsWaiting() async throws { try await assertWaitsThrough(.status(404)) }
    func testLoginPageWith200KeepsEventsWaiting() async throws { try await assertWaitsThrough(.html) }
    func testReplyWithoutHeldKeepsEventsWaiting() async throws { try await assertWaitsThrough(.noHeld) }

    func testAnIdLeftOutOfHeldKeepsWaitingAlone() async throws {
        let j = journal()
        try swipes(store(j), ["a", "b", "c"])
        let left = j.events()[1].eventId
        server.omitFromHeld = [left]
        await j.drain()
        XCTAssertEqual(j.waiting().map(\.eventId), [left])
        server.omitFromHeld = []
        await j.drain(ignoreBackoff: true)
        assertAllDelivered(j, made: 3)
    }

    // MARK: the append itself

    func testFailedAppendKeepsTheCardInPlace() async throws {
        let j = journal()
        let sortStore = try store(j)
        try swipes(sortStore, ["a"])
        let client = RemoteAlbumDeckTests.FakeClient()
        let service = RemoteAlbumService(albumId: client.albumId, client: client, storageDirectory: albumsURL)
        let deck = DeckViewModel(remoteAlbum: service, title: "Album", sortStore: sortStore)
        deck.isOffline = { false }
        await deck.loadRemote()
        let card = try XCTUnwrap(deck.currentItem)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: journalURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journalURL.path) }

        deck.markKept()

        XCTAssertEqual(deck.currentItem?.id, card.id, "the card must not advance")
        XCTAssertTrue(deck.notSaved)
        XCTAssertEqual(sortStore.state(forID: card.id), .unsorted)
        XCTAssertNil(deck.undo(), "nothing to undo, nothing happened")
        XCTAssertThrowsError(try sortStore.setState(.kept, forID: "b", monthKey: "2026-01"))
        XCTAssertThrowsError(try sortStore.setMonthManuallySorted(true, monthKey: "2026-01"))
        XCTAssertThrowsError(try sortStore.markGroupResolved("g"))
        XCTAssertThrowsError(try sortStore.saveAlbumTrim(RemoteTrim(startSec: 0, endSec: 1), albumId: "al", mediaKey: "m"))
        XCTAssertFalse(sortStore.isMonthManuallySorted("2026-01"))
        XCTAssertFalse(sortStore.isGroupResolved("g"))
        XCTAssertEqual(sortStore.state(forID: "b"), .unsorted)
        XCTAssertEqual(j.events().count, 1)
    }

    func testTornLastLineIsMovedAsideNotMerged() async throws {
        try swipes(store(journal()), ["a"])
        let handle = try FileHandle(forWritingTo: journalURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"eventId":"to"#.utf8))
        try handle.close()

        let j = journal()
        try swipes(store(j), ["b"])
        XCTAssertEqual(j.events().compactMap(\.itemId), ["a", "b"])
        XCTAssertEqual(journal().events().compactMap(\.itemId), ["a", "b"])
        let torn = try String(contentsOf: journalURL.appendingPathExtension("torn"), encoding: .utf8)
        XCTAssertTrue(torn.contains(#"{"eventId":"to"#))
        await j.drain()
        assertAllDelivered(j, made: 2)
    }

    func testUnreadableJournalIsKeptAsideUnderANewInstall() throws {
        let first = journal()
        try swipes(store(first), ["a"])
        let oldInstall = first.installId
        let garbage = Data("garbage\nmore garbage\n".utf8)
        try garbage.write(to: journalURL)

        let j = journal()
        try swipes(store(j), ["b"])
        XCTAssertNotEqual(j.installId, oldInstall)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let aside = try XCTUnwrap(names.first { $0.contains(".corrupt-") }, "the bad file is kept: \(names)")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(aside)), garbage)
    }

    // MARK: sequence numbers

    func testSequenceNumbersAreNeverReusedAfterRelaunch() throws {
        let first = journal()
        try swipes(store(first), ["a", "b"])
        let install = first.installId
        let second = journal()
        try swipes(store(second), ["c"])
        XCTAssertEqual(second.installId, install)
        XCTAssertEqual(second.events().map(\.seq), [1, 2, 3])
    }

    func testMissingNumbersAreSentAgain() async throws {
        let j = journal()
        try swipes(store(j), ["a", "b", "c"])
        await j.drain()
        server.stored[j.events()[1].eventId] = nil

        await j.drain(ignoreBackoff: true)

        assertAllDelivered(j, made: 3)
        XCTAssertEqual(j.unsupplied, 0)
    }

    func testMissingNumbersThePhoneCannotSupplyAreShown() async throws {
        try swipes(store(journal()), ["a", "b", "c"])
        // Number 2 is gone from the phone before it was ever sent.
        let lines = try String(contentsOf: journalURL, encoding: .utf8).split(separator: "\n")
        let kept = lines.filter { !$0.contains(#""itemId":"b""#) }
        try Data((kept.joined(separator: "\n") + "\n").utf8).write(to: journalURL)

        let j = journal()
        await j.drain()
        XCTAssertEqual(j.waiting().count, 0)
        XCTAssertEqual(j.unsupplied, 1)
        XCTAssertEqual(BackupBannerLogic.count(waiting: [], unsupplied: j.unsupplied, now: Date()), 1)
        XCTAssertEqual(journal().unsupplied, 1, "still shown after a relaunch")
    }

    /// A phone restored from an older backup: a choice made before it has heard
    /// from the server reuses a number, and must still end up the newest.
    func testRestoredPhoneJumpsItsCounterPastTheServers() async throws {
        let state = journalURL.appendingPathExtension("state")
        let j = journal()
        try swipes(store(j), ["a", "b"])
        await j.drain()
        let backup = (try Data(contentsOf: journalURL), try Data(contentsOf: state))
        try swipes(store(j), ["c", "d", "e"])
        await j.drain()
        try backup.0.write(to: journalURL)
        try backup.1.write(to: state)

        let restored = journal()
        XCTAssertEqual(restored.installId, j.installId)
        try restored.append([.swipe(itemId: "f", monthKey: "2026-01", state: "kept")])
        XCTAssertEqual(restored.events().last?.seq, 3)
        await restored.drain()

        let numbers = server.stored.values.filter { $0["itemId"] as? String == "f" }.compactMap { $0["seq"] as? Int }
        XCTAssertEqual(numbers.max(), 6)
        XCTAssertTrue(restored.problems.isEmpty)
        XCTAssertTrue(restored.waiting().isEmpty)
        let next = try journal().append([.group("g", resolved: true)])
        XCTAssertEqual(next.first?.seq, 7, "the jump survives a relaunch")
    }

    func testCheckInWithNothingWaitingJumpsTheCounterBeforeTheNextChoice() async throws {
        let j = journal()
        server.highestSeqOverride = 100
        await j.drain()
        XCTAssertEqual(try journal().append([.group("g", resolved: true)]).first?.seq, 101)
    }

    func testOldEntriesAreNumberedBeforeAnyNewChoice() throws {
        let old = ["x", "y"].map {
            #"{"eventId":"\#($0)","itemId":"\#($0)","monthKey":"2026-01","state":"kept","at":"2026-01-01T00:00:00.000Z"}"#
        }.joined(separator: "\n") + "\n"
        try Data(old.utf8).write(to: oldJournalURL)
        let path = oldJournalURL.path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path) }
        let j = journal()
        let s = try store(j, legacy: LegacySources(swipeJournalURL: oldJournalURL, albumsDirectory: nil))
        XCTAssertThrowsError(try swipes(s, ["new"]), "not numbered ahead of the old entries")
        XCTAssertTrue(j.events().isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        try swipes(s, ["new"])
        XCTAssertEqual(j.events().compactMap(\.itemId), ["x", "y", "new"])
        XCTAssertEqual(j.events().map(\.seq), [1, 2, 3])
    }

    // MARK: the four kinds, undo, check-in

    func testTrimsGroupsAndAlbumDecisionsAreSent() async throws {
        let j = journal()
        let s = try store(j)
        try s.markGroupResolved("g1")
        try s.unresolveGroup("g1")
        try s.decideAlbum(.skip, albumId: "al", mediaKey: "m")
        try s.decideAlbum(nil, albumId: "al", mediaKey: "m")
        try s.saveAlbumTrim(RemoteTrim(startSec: 1, endSec: 2.5), albumId: "al", mediaKey: "m")
        try s.setMonthManuallySorted(true, monthKey: "2026-01")
        await j.drain()

        assertAllDelivered(j, made: 6)
        XCTAssertEqual(server.storedEvents(kind: "group").compactMap { $0["resolved"] as? Bool }.sorted { !$0 && $1 }, [false, true])
        let decisions = server.storedEvents(kind: "albumDecision")
        XCTAssertEqual(decisions.count, 2)
        XCTAssertTrue(decisions.contains { $0["decision"] is NSNull }, "a cleared decision is an explicit null")
        let trim = try XCTUnwrap(server.storedEvents(kind: "albumTrim").first)
        XCTAssertEqual(trim["endSec"] as? Double, 2.5)
        XCTAssertEqual(server.storedEvents(kind: "swipe").first?["itemId"] as? String, "month:2026-01")
        for event in server.stored.values {
            XCTAssertNotNil(event["seq"] as? Int)
            XCTAssertEqual(event["installId"] as? String, j.installId)
            XCTAssertEqual(event["build"] as? String, "test-build")
            XCTAssertNotNil(event["at"] as? String)
        }
    }

    func testUndoIsASecondEvent() async throws {
        let j = journal()
        let s = try store(j)
        try s.setState(.markedForDelete, forID: "a", monthKey: "2026-01")
        try s.setState(.unsorted, forID: "a", monthKey: "2026-01")
        XCTAssertEqual(j.events().compactMap(\.state), ["markedForDelete", "unsorted"])
        await j.drain()
        assertAllDelivered(j, made: 2)
    }

    func testCheckInWithNothingWaiting() async throws {
        let j = journal()
        await j.drain()
        let post = try XCTUnwrap(server.posts.first)
        XCTAssertEqual((post["events"] as? [Any])?.count, 0)
        let install = try XCTUnwrap(post["install"] as? [String: Any])
        XCTAssertEqual(install["installId"] as? String, j.installId)
        XCTAssertEqual(install["build"] as? String, "test-build")
        XCTAssertEqual(install["waiting"] as? Int, 0)
        XCTAssertEqual(install["highestSeq"] as? Int, 0)
        let header = try XCTUnwrap(server.headers.first)
        XCTAssertEqual(header["X-Picnic-Install"], j.installId)
        XCTAssertNotNil(header["X-Picnic-Build"])
    }

    func testBannerCountsOnlyEventsOlderThanTenSeconds() {
        let now = Date()
        XCTAssertNil(BackupBannerLogic.count(waiting: [now.addingTimeInterval(-5)], unsupplied: 0, now: now))
        XCTAssertEqual(BackupBannerLogic.count(waiting: [now.addingTimeInterval(-11), now], unsupplied: 0, now: now), 2)
        XCTAssertEqual(BackupBannerLogic.count(waiting: [], unsupplied: 3, now: now), 3)
        XCTAssertNil(BackupBannerLogic.count(waiting: [], unsupplied: 0, now: now))
    }

    // MARK: import

    private func writeLegacy() throws -> LegacySources {
        let old = (1...3).map {
            #"{"eventId":"old-\#($0)","itemId":"item\#($0)","monthKey":"2026-01","state":"kept","at":"2026-01-0\#($0)T00:00:00.000Z"}"#
        }
        try Data((old.joined(separator: "\n") + "\n").utf8).write(to: oldJournalURL)
        let album = albumsURL.appendingPathComponent("al")
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        try Data(#"[{"mediaKey":"m1","decision":"skip"},{"mediaKey":"m2"}]"#.utf8)
            .write(to: album.appendingPathComponent("pending.json"))
        return LegacySources(swipeJournalURL: oldJournalURL, albumsDirectory: albumsURL)
    }

    func testImportKeepsEveryOldEventAndQueuedDecision() async throws {
        let legacy = try writeLegacy()
        let j = journal()
        _ = try store(j, legacy: legacy)
        XCTAssertEqual(j.events().count, 5)
        XCTAssertEqual(j.events().filter { $0.kind == .swipe }.map(\.eventId), ["old-1", "old-2", "old-3"])
        XCTAssertEqual(j.events().first?.at, "2026-01-01T00:00:00.000Z")
        XCTAssertEqual(j.events().map(\.seq), [1, 2, 3, 4, 5])
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldJournalURL.path), "old files stay")
        XCTAssertTrue(FileManager.default.fileExists(atPath: albumsURL.appendingPathComponent("al/pending.json").path))

        _ = try store(journal(), legacy: legacy)
        XCTAssertEqual(journal().events().count, 5, "a second run adds nothing")
        let sender = journal()
        await sender.drain()
        assertAllDelivered(sender, made: 5)
    }

    func testImportKilledHalfWayFinishesWithoutDuplicates() async throws {
        let legacy = try writeLegacy()
        _ = try store(journal(), legacy: legacy)
        let expected = ids(journal())
        // Install line plus two imported events, then the kill.
        let full = try String(contentsOf: journalURL, encoding: .utf8).split(separator: "\n")
        let fullLineCount = full.count
        let lines = full.prefix(3)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: journalURL)

        let j = journal()
        _ = try store(j, legacy: legacy)
        XCTAssertEqual(ids(j), expected)
        XCTAssertEqual(j.events().count, 5)
        XCTAssertEqual(j.events().map(\.seq), [1, 2, 3, 4, 5])
        XCTAssertEqual(try String(contentsOf: journalURL, encoding: .utf8).split(separator: "\n").count,
                       fullLineCount, "no line written twice")
        await j.drain()
        assertAllDelivered(j, made: 5)
    }

    func testFirstRunBackfillsHistoryThatOnlySwiftDataHas() async throws {
        let container = try TestSupport.inMemoryContainer()
        container.mainContext.insert(AssetSortRecord(assetLocalID: "a", monthKey: "2026-01", state: .kept))
        try container.mainContext.save()
        let legacy = LegacySources(swipeJournalURL: oldJournalURL, albumsDirectory: albumsURL)
        let j = journal()
        _ = try store(j, legacy: legacy, container: container)
        XCTAssertEqual(j.events().compactMap(\.itemId), ["a"])
        _ = try store(journal(), legacy: legacy, container: container)
        XCTAssertEqual(journal().events().count, 1)
    }

    // MARK: restore

    private let serverRestore: [String: Any] = [
        "items": ["a": ["state": "kept", "monthKey": "2026-01", "at": "2026-01-05T00:00:00.000Z"],
                  "b": ["state": "markedForDelete", "monthKey": "2026-01", "at": "2026-01-05T00:00:00.000Z"],
                  "month:2026-02": ["state": "sorted", "monthKey": "2026-02", "at": "2026-01-05T00:00:00.000Z"]],
        "groups": ["g": ["resolved": true, "at": "2026-01-05T00:00:00.000Z"]],
        "albums": ["al": ["decisions": ["m": ["decision": "skip", "at": "2026-01-05T00:00:00.000Z"]], "trims": [:]]],
    ]

    func testRestoreIntoAnEmptyInstall() async throws {
        server.restoreBody = serverRestore
        let j = journal()
        let s = try store(j)
        await s.restoreFromServer()
        XCTAssertEqual(s.state(forID: "a"), .kept)
        XCTAssertEqual(s.state(forID: "b"), .markedForDelete)
        XCTAssertTrue(s.isMonthManuallySorted("2026-02"))
        XCTAssertTrue(s.isGroupResolved("g"))
        XCTAssertEqual(s.state(forID: "gphotos:al:m"), .skipped)
        XCTAssertEqual(j.events().count, 0, "a restore is not a sorting action")
    }

    func testRestoreNeverOverwritesANewerLocalChoice() async throws {
        server.restoreBody = serverRestore
        let s = try store(journal())
        try s.setState(.unsorted, forID: "a", monthKey: "2026-01")
        try s.setState(.kept, forID: "b", monthKey: "2026-01")
        try s.setMonthManuallySorted(false, monthKey: "2026-02")
        try s.unresolveGroup("g")
        try s.decideAlbum(.keep, albumId: "al", mediaKey: "m")
        await s.restoreFromServer()
        XCTAssertEqual(s.state(forID: "a"), .unsorted)
        XCTAssertEqual(s.state(forID: "b"), .kept)
        XCTAssertFalse(s.isMonthManuallySorted("2026-02"))
        XCTAssertFalse(s.isGroupResolved("g"))
        XCTAssertEqual(s.state(forID: "gphotos:al:m"), .kept)
    }

    // MARK: restore onto another phone

    private func photo(_ second: Int, width: Int = 30) -> JournalEvent.Asset {
        .init(creationDate: "2026-01-01T00:00:0\(second).000Z", pixelWidth: width, pixelHeight: 40, mediaType: 1)
    }

    private func restored(_ items: [String: JournalEvent.Asset?], state: String = "kept") {
        var body: [String: Any] = [:]
        for (id, asset) in items {
            var item: [String: Any] = ["state": state, "monthKey": "2026-01", "at": "2026-01-05T00:00:00.000Z"]
            if let asset {
                item["asset"] = ["creationDate": asset.creationDate!, "pixelWidth": asset.pixelWidth,
                                 "pixelHeight": asset.pixelHeight, "mediaType": asset.mediaType]
            }
            body[id] = item
        }
        server.restoreBody = ["items": body, "groups": [:], "albums": [:]]
    }

    /// A phone holding `photos`; `scans` counts full reads of its library.
    private func phone(_ photos: [String: JournalEvent.Asset], scans: Counter = Counter()) -> RestoreLibrary {
        RestoreLibrary(present: { $0.intersection(photos.keys) },
                       all: { scans.count += 1; return photos.map { (id: $0.key, asset: $0.value) } })
    }

    func testRestoreOnTheSamePhoneMatchesNothing() async throws {
        restored(["a": photo(1)])
        let scans = Counter()
        let j = journal()
        let s = try store(j, library: phone(["a": photo(1), "twin": photo(1)], scans: scans))
        await s.restoreFromServer()
        XCTAssertEqual(s.state(forID: "a"), .kept)
        XCTAssertEqual(s.state(forID: "twin"), .unsorted)
        XCTAssertEqual(scans.count, 0)
        XCTAssertEqual(j.choicesWithoutPhoto, 0)
    }

    func testRestoreOnANewPhoneFindsEachPhotoByTimeAndSize() async throws {
        restored(["old-a": photo(1), "old-b": photo(2), "old-cropped": photo(3, width: 99)])
        server.restoreBody["groups"] = ["old-a|old-b": ["resolved": true, "at": "2026-01-05T00:00:00.000Z"]]
        let j = journal()
        let s = try store(j, library: phone(["new-a": photo(1), "new-b": photo(2), "new-c": photo(3)]))
        for _ in 0..<2 {
            await s.restoreFromServer()
            XCTAssertEqual(s.state(forID: "new-a"), .kept)
            XCTAssertEqual(s.state(forID: "new-b"), .kept)
            XCTAssertEqual(s.state(forID: "new-c"), .unsorted)
            XCTAssertEqual(s.state(forID: "old-a"), .unsorted)
            XCTAssertTrue(s.isGroupResolved("new-a|new-b"))
            XCTAssertEqual(j.choicesWithoutPhoto, 1, "the cropped one, on every launch")
        }
        XCTAssertEqual(j.events().count, 0, "a restore is not a sorting action")
    }

    func testRestoreNeverGuessesBetweenPhotosWithTheSameTimeAndSize() async throws {
        restored(["old-a": photo(1), "old-b": photo(1), "old-c": photo(2)])
        let j = journal()
        let s = try store(j, library: phone(["x": photo(1), "y": photo(1), "z": photo(2), "w": photo(2)]))
        await s.restoreFromServer()
        for id in ["x", "y", "z", "w"] { XCTAssertEqual(s.state(forID: id), .unsorted, id) }
        XCTAssertEqual(j.choicesWithoutPhoto, 3)
    }

    func testTwoChoicesForOnePhotoAreNeitherWritten() async throws {
        restored(["old-a": photo(1), "old-b": photo(1)])
        let j = journal()
        let s = try store(j, library: phone(["x": photo(1)]))
        await s.restoreFromServer()
        XCTAssertEqual(s.state(forID: "x"), .unsorted)
        XCTAssertEqual(j.choicesWithoutPhoto, 2)
    }

    func testAChoiceMadeOnTheNewPhoneBeatsTheMatchedOne() async throws {
        restored(["old-a": photo(1)])
        let j = journal()
        let s = try store(j, library: phone(["new-a": photo(1)]))
        try s.setState(.skipped, forID: "new-a", monthKey: "2026-01")
        await s.restoreFromServer()
        XCTAssertEqual(s.state(forID: "new-a"), .skipped)
        XCTAssertEqual(j.choicesWithoutPhoto, 0)
    }

    func testRestoreAnswerWithoutAssetIsCountedNotGuessed() async throws {
        restored(["old-a": nil])
        let j = journal()
        let s = try store(j, library: phone(["new-a": photo(1)]))
        await s.restoreFromServer()
        XCTAssertEqual(s.state(forID: "new-a"), .unsorted)
        XCTAssertEqual(j.choicesWithoutPhoto, 1)
    }

    // MARK: describing choices that name no photo

    func testChoicesFromTheOldBuildAreDescribedOnce() async throws {
        let container = try TestSupport.inMemoryContainer()
        for (id, state) in [("a", SortState.kept), ("b", .markedForDelete), ("gone", .kept), ("d", .deleted)] {
            container.mainContext.insert(AssetSortRecord(assetLocalID: id, monthKey: "2026-01", state: state))
        }
        try container.mainContext.save()
        let scans = Counter()
        let here = phone(["a": photo(1), "b": photo(2), "d": photo(3), "other": photo(4)], scans: scans)
        let j = journal()
        let s = try store(j, legacy: LegacySources(swipeJournalURL: oldJournalURL, albumsDirectory: albumsURL),
                          container: container, library: here)
        let imported = Dictionary(uniqueKeysWithValues: j.events().map { ($0.itemId!, $0) })
        XCTAssertEqual(imported.count, 4)

        await s.describeChoices()
        let added = j.events().dropFirst(4)
        XCTAssertEqual(Set(added.compactMap(\.itemId)), ["a", "b"])
        for e in added {
            XCTAssertEqual(e.asset, e.itemId == "a" ? photo(1) : photo(2))
            XCTAssertEqual(e.state, imported[e.itemId!]?.state)
            XCTAssertEqual(e.at, imported[e.itemId!]?.at, "a later choice elsewhere must still win")
        }
        XCTAssertEqual(scans.count, 1)

        await s.describeChoices()
        XCTAssertEqual(j.events().count, 6)
        XCTAssertEqual(scans.count, 1, "a photo that is gone must not cost a scan per launch")
    }

    func testAChoiceChangedDuringTheScanIsNotBroughtBack() async throws {
        final class Box: @unchecked Sendable { var store: SortStore! }
        let box = Box()
        let j = journal()
        let photos = ["a": photo(1), "b": photo(2)]
        let library = RestoreLibrary(present: { $0 }, all: {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    try! box.store.setState(.unsorted, forID: "a", monthKey: "2026-01")
                    try! box.store.setState(.markedForDelete, forID: "b", monthKey: "2026-01")
                }
            }
            return photos.map { (id: $0.key, asset: $0.value) }
        })
        let s = try store(j, library: library)
        box.store = s
        try s.setState(.kept, forID: "a", monthKey: "2026-01")
        try s.setState(.kept, forID: "b", monthKey: "2026-01")
        await s.describeChoices()
        XCTAssertEqual(j.events().count, 5)
        XCTAssertEqual(j.events().last { $0.itemId == "a" }?.state, "unsorted")
        XCTAssertEqual(j.events().last?.itemId, "b")
        XCTAssertEqual(j.events().last?.state, "markedForDelete")
        XCTAssertEqual(j.events().last?.asset, photo(2))
    }

    // MARK: added after review

    func testRefusedAlbumDecisionStaysListedUntilTheServerAcceptsIt() async throws {
        server.refusedMediaKeys = ["m"]
        let j = journal()
        try j.append([.albumDecision(albumId: "al", mediaKey: "m", decision: "skip")])
        await j.drain()
        XCTAssertEqual(j.problems.map(\.reason), ["unknown photo"])
        XCTAssertEqual(j.waitingAlbum("al").decisions["m"], .some("skip"), "a refused choice is not done")
        XCTAssertEqual(BackupBannerLogic.label(waiting: [], unsupplied: 0, problems: j.problems.count, now: Date()),
                       "1 need attention")
        XCTAssertEqual(journal().problems.count, 1, "the list survives a relaunch")

        server.refusedMediaKeys = []
        await j.drain()
        XCTAssertTrue(j.problems.isEmpty)
        XCTAssertNil(j.waitingAlbum("al").decisions["m"])
        XCTAssertEqual(server.stored.count, 1, "sent again under the same id")
    }

    func testAtNeverGoesBackwardsWhenTheClockDoes() throws {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let first = EventJournal(url: journalURL, send: server.send, drainDelay: nil, build: "b", now: { clock })
        try first.append([.group("a", resolved: true), .group("b", resolved: true)])
        clock = clock.addingTimeInterval(-3600)
        let relaunched = EventJournal(url: journalURL, send: server.send, drainDelay: nil, build: "b", now: { clock })
        try relaunched.append([.group("a", resolved: false)])
        let dates = try relaunched.events().map { try XCTUnwrap(EventJournal.date(fromISO: $0.at)) }
        XCTAssertEqual(dates.count, 3)
        for (earlier, later) in zip(dates, dates.dropFirst()) {
            XCTAssertEqual(later.timeIntervalSince(earlier), 0.001, accuracy: 0.0002)
        }
    }

    func testFirstSyncGoesInBatchesAndOneFailingBatchDoesNotHoldTheRest() async throws {
        let j = journal()
        let made = try j.append((0..<1201).map { .group("g\($0)", resolved: true) })
        server.failPostsContaining = made[0].eventId
        await j.drain()
        XCTAssertEqual(server.stored.count, 701, "the later batches still go")
        XCTAssertEqual(j.waiting().count, 500)

        server.failPostsContaining = nil
        await j.drain(ignoreBackoff: true)
        assertAllDelivered(j, made: 1201)
        XCTAssertTrue(server.posts.allSatisfy { ($0["events"] as? [Any])?.count ?? 0 <= 500 })
    }

    /// A phone coming from build 13b7a59: its swipe journal (all of it already
    /// marked delivered), a queued album decision, and a mark its journal
    /// failed to write.
    func testUpgradeFromTheOldBuildSendsEverythingOnceWithNumbers() async throws {
        func line(_ id: String, _ item: String, _ state: String, _ day: Int) -> String {
            #"{"eventId":"\#(id)","itemId":"\#(item)","monthKey":"remote:al","state":"\#(state)","at":"2026-01-0\#(day)T00:00:00.000Z"}"#
        }
        let old = [line("s1", "gphotos:al:done", "kept", 1), line("s2", "gphotos:al:done", "skipped", 2),
                   line("s3", "gphotos:al:undone", "kept", 1), line("s4", "gphotos:al:undone", "unsorted", 2),
                   line("s5", "gphotos:al:queued", "kept", 1)].joined(separator: "\n") + "\n"
        try Data(old.utf8).write(to: oldJournalURL)
        try Data("\(old.utf8.count)".utf8).write(to: oldJournalURL.appendingPathExtension("ack"))
        let album = albumsURL.appendingPathComponent("al")
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        try Data(#"[{"mediaKey":"queued","decision":"skip"}]"#.utf8).write(to: album.appendingPathComponent("pending.json"))
        let container = try TestSupport.inMemoryContainer()
        container.mainContext.insert(AssetSortRecord(assetLocalID: "unjournaled", monthKey: "2026-01", state: .kept))
        // Seeded from a listing, never swiped: must not be sent as a choice.
        container.mainContext.insert(AssetSortRecord(assetLocalID: "gphotos:al:seeded", monthKey: "remote:al", state: .kept))
        try container.mainContext.save()
        let legacy = LegacySources(swipeJournalURL: oldJournalURL, albumsDirectory: albumsURL)

        let j = journal()
        _ = try store(j, legacy: legacy, container: container)
        _ = try store(journal(), legacy: legacy, container: container)
        await j.drain()

        assertAllDelivered(j, made: 8)
        XCTAssertEqual(j.events().map(\.seq), Array(1...8))
        XCTAssertEqual(server.storedEvents(kind: "swipe").compactMap { $0["itemId"] as? String }.filter { $0 == "unjournaled" }.count, 1)
        let decisions = server.storedEvents(kind: "albumDecision")
            .map { "\($0["mediaKey"] as? String ?? ""):\($0["decision"] as? String ?? "nil")" }.sorted()
        XCTAssertEqual(decisions, ["done:skip", "queued:skip"])
    }

    /// The new app against a server that has no /events yet: it keeps
    /// everything and delivers it later by itself.
    func testOldServer404KeepsEverythingAndDeliversLaterWithNoTap() async throws {
        server.mode = .status(404)
        let j = EventJournal(url: journalURL, send: server.send, drainDelay: 0.05, build: "b")
        try j.append([.group("a", resolved: true)])
        try await Task.sleep(nanoseconds: 500_000_000)
        // Lands inside the backoff, replacing the scheduled retry.
        try j.append([.group("b", resolved: true)])
        XCTAssertEqual(j.waiting().count, 2)
        server.mode = .ok
        for _ in 0..<150 where !j.waiting().isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        assertAllDelivered(j, made: 2)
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
        let journal = self.journal()
        try journal.append([.swipe(itemId: "a", monthKey: "m", state: "kept")])
        let container = try TestSupport.inMemoryContainer()
        let runtime = JobRuntime(
            context: ModelContext(container), pathSource: FakePathSource(),
            existingAssetIDs: { _ in [] },
            fetchStatus: { throw URLError(.notConnectedToInternet) },
            eventJournal: journal)
        defer { runtime.mirrorQueue.stopPolling() }
        await runtime.launch(authorization: .authorized)
        XCTAssertEqual(server.stored.values.compactMap { $0["itemId"] as? String }, ["a"])
        withExtendedLifetime(container) {}
    }
}
