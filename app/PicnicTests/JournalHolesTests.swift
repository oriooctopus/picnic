import XCTest
import SwiftData
@testable import Picnic

/// Kills between the two writes, reused numbers after a backup restore, and
/// numbers carried by lines that no longer parse.
@MainActor
final class JournalHolesTests: XCTestCase {
    private var server: MockEventServer!
    private var dir: URL!
    private var containers: [ModelContainer] = []

    private var journalURL: URL { dir.appendingPathComponent("EventJournal.jsonl") }

    override func setUpWithError() throws {
        server = MockEventServer()
        MockEventServer.current = server
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("holes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func journal() -> EventJournal {
        EventJournal(url: journalURL, send: server.send, drainDelay: nil, build: "test-build")
    }

    private func store(_ journal: EventJournal?, _ container: ModelContainer) -> SortStore {
        containers.append(container)
        return SortStore(context: container.mainContext, journal: journal, legacy: .none)
    }

    private func diskContainer() throws -> ModelContainer {
        let config = ModelConfiguration(url: dir.appendingPathComponent("marks.store"))
        return try ModelContainer(for: AssetSortRecord.self, MonthSortMeta.self, StreakRecord.self,
                                  CompareGroupResolution.self, configurations: config)
    }

    func testAChoiceTheStoreNeverGotIsAppliedAtLaunch() throws {
        let container = try TestSupport.inMemoryContainer()
        try store(nil, container).setState(.kept, forID: "z", monthKey: "2026-01")
        try journal().append([.swipe(itemId: "a", monthKey: "2026-01", state: "kept"),
                              .group("g", resolved: true),
                              .swipe(itemId: "month:2026-02", monthKey: "2026-02", state: "sorted")])
        let relaunched = store(journal(), container)
        XCTAssertEqual(relaunched.state(forID: "a"), .kept)
        XCTAssertEqual(relaunched.state(forID: "z"), .kept)
        XCTAssertTrue(relaunched.isGroupResolved("g"))
        XCTAssertTrue(relaunched.isMonthManuallySorted("2026-02"))
    }

    func testAnUndoTheStoreNeverGotIsAppliedAtLaunch() throws {
        let container = try TestSupport.inMemoryContainer()
        try store(journal(), container).setState(.kept, forID: "a", monthKey: "2026-01")
        try journal().append([.swipe(itemId: "a", monthKey: "2026-01", state: "unsorted")])
        XCTAssertEqual(store(journal(), container).state(forID: "a"), .unsorted)
    }

    func testASwipeIsSavedToTheStoreItself() throws {
        try store(journal(), try diskContainer()).setState(.kept, forID: "a", monthKey: "2026-01")
        // No journal: only what reached the store's own files can show.
        XCTAssertEqual(store(nil, try diskContainer()).state(forID: "a"), .kept)
    }

    private func restoredPhone(newChoices: Int) async throws {
        let state = journalURL.appendingPathExtension("state")
        let j = journal()
        try j.append([.group("a", resolved: true), .group("b", resolved: true)])
        await j.drain()
        let backup = (try Data(contentsOf: journalURL), try Data(contentsOf: state))
        try j.append([.group("c", resolved: true), .group("d", resolved: true), .group("e", resolved: true)])
        await j.drain()
        try backup.0.write(to: journalURL)
        try backup.1.write(to: state)

        let restored = journal()
        let new = (1...newChoices).map { "new\($0)" }
        try restored.append(new.map { .group($0, resolved: false) })
        await restored.drain()

        XCTAssertTrue(restored.waiting().isEmpty, "\(newChoices): \(restored.waiting())")
        XCTAssertTrue(restored.problems.isEmpty, "\(newChoices): \(restored.problems)")
        let numbers = server.stored.values.compactMap { $0["seq"] as? Int }
        for key in new {
            let wins = server.stored.values.contains { event in
                guard event["groupKey"] as? String == key, let seq = event["seq"] as? Int else { return false }
                return numbers.filter { $0 == seq }.count == 1
            }
            XCTAssertTrue(wins, "\(newChoices): \(key) has no number of its own")
        }
        let next = try journal().append([.group("later", resolved: true)])
        XCTAssertFalse(numbers.contains(next[0].seq), "the jump survives a relaunch")
    }

    func testRestoredPhoneWithOneNewChoice() async throws { try await restoredPhone(newChoices: 1) }
    func testRestoredPhoneWithThreeNewChoices() async throws { try await restoredPhone(newChoices: 3) }
    func testRestoredPhoneWithTenNewChoices() async throws { try await restoredPhone(newChoices: 10) }

    private func damage(_ tail: String) throws {
        try journal().append([.group("a", resolved: true)])
        let handle = try FileHandle(forWritingTo: journalURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((tail + "\n").utf8))
        try handle.close()
    }

    func testTheNumberOnADamagedLineIsNotReused() throws {
        try damage(#"{"eventId":"x","seq":7,"kind":"#)
        XCTAssertEqual(try journal().append([.group("b", resolved: true)]).first?.seq, 8)
        XCTAssertEqual(try journal().append([.group("c", resolved: true)]).first?.seq, 9)
    }

    func testADamagedLineWithNoNumberStillKeepsOneFree() throws {
        try damage("junk\njunk")
        XCTAssertEqual(try journal().append([.group("b", resolved: true)]).first?.seq, 4)
        XCTAssertEqual(try journal().append([.group("c", resolved: true)]).first?.seq, 5, "no new gap per launch")
    }
}
