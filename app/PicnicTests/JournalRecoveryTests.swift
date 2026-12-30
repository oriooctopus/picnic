import XCTest
@testable import Picnic

/// A journal the phone cannot read right now (launched before the first unlock)
/// is not a broken journal, and a broken one is never set aside in silence.
@MainActor
final class JournalRecoveryTests: XCTestCase {
    private var server: MockEventServer!
    private var dir: URL!

    private var journalURL: URL { dir.appendingPathComponent("EventJournal.jsonl") }
    private var stateURL: URL { journalURL.appendingPathExtension("state") }

    override func setUpWithError() throws {
        server = MockEventServer()
        MockEventServer.current = server
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func journal() -> EventJournal {
        EventJournal(url: journalURL, send: server.send, drainDelay: nil, build: "test-build")
    }

    private func readable(_ yes: Bool, _ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: yes ? 0o600 : 0o000], ofItemAtPath: url.path)
    }

    private func draft(_ item: String) -> JournalDraft {
        .swipe(itemId: item, monthKey: "2026-01", state: "kept")
    }

    private func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dir.path) }

    func testUnreadableJournalStaysPutAndLosesNothing() async throws {
        let first = journal()
        try first.append([draft("a"), draft("b")])
        let install = first.installId
        try readable(false, journalURL)
        defer { try? readable(true, journalURL) }

        let j = journal()
        XCTAssertThrowsError(try j.append([draft("during")]), "an append during the outage must say so")
        await j.drain(ignoreBackoff: true)
        XCTAssertEqual(server.posts.count, 0, "nothing to report until the file can be read")
        XCTAssertEqual(try names().filter { $0.contains(".corrupt-") }, [], "not set aside")

        try readable(true, journalURL)
        try j.append([draft("c")])
        XCTAssertEqual(j.installId, install)
        XCTAssertEqual(j.events().compactMap(\.itemId), ["a", "b", "c"])
        XCTAssertEqual(j.events().map(\.seq), [1, 2, 3])
        XCTAssertEqual(j.waiting().count, 3)
        await j.drain(ignoreBackoff: true)
        XCTAssertEqual(server.stored.count, 3)
        XCTAssertEqual(j.waiting().count, 0)
    }

    func testDrainAloneLoadsAJournalThatBecameReadable() async throws {
        try journal().append([draft("a")])
        try readable(false, journalURL)
        defer { try? readable(true, journalURL) }
        let j = journal()
        try readable(true, journalURL)
        await j.drain(ignoreBackoff: true)
        XCTAssertEqual(server.stored.values.compactMap { $0["itemId"] as? String }, ["a"])
        XCTAssertEqual(j.waiting().count, 0)
    }

    func testUnreadableHeldFileIsReadLaterAndKeepsTheInstall() async throws {
        let first = journal()
        try first.append([draft("a"), draft("b")])
        await first.drain()
        try readable(false, stateURL)
        defer { try? readable(true, stateURL) }
        let j = journal()
        XCTAssertEqual(j.installId, first.installId)
        try readable(true, stateURL)
        await j.drain(ignoreBackoff: true)
        XCTAssertEqual((server.posts.last?["events"] as? [Any])?.count, 0, "what was held is not sent again")
        XCTAssertEqual(j.waiting().count, 0)
    }

    private func assertSurfaced(_ j: EventJournal, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(j.problems.count, 1, "must be in the needs-attention list", file: file, line: line)
        XCTAssertNotNil(BackupBannerLogic.label(waiting: [], unsupplied: 0, problems: j.problems.count, now: Date()),
                        file: file, line: line)
    }

    func testWhollyCorruptJournalIsSetAsideAndSurfaced() async throws {
        try Data("garbage\nmore garbage\n".utf8).write(to: journalURL)
        let j = journal()
        assertSurfaced(j)
        XCTAssertTrue(try names().contains { $0.contains(".corrupt-") })
        try j.append([draft("a")])
        await j.drain()
        assertSurfaced(j)
        assertSurfaced(journal())
    }

    func testPartlyCorruptJournalKeepsTheGoodLinesAndSurfacesTheRest() async throws {
        try journal().append([draft("a")])
        let handle = try FileHandle(forWritingTo: journalURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("junk\nmore junk\n".utf8))
        try handle.close()

        let j = journal()
        assertSurfaced(j)
        XCTAssertTrue(j.problems.first?.reason.contains("2") ?? false, "says how many: \(j.problems)")
        try j.append([draft("b")])
        await j.drain()
        XCTAssertEqual(j.events().compactMap(\.itemId), ["a", "b"])
        XCTAssertEqual(server.stored.count, 2)
        assertSurfaced(journal())
    }
}
