import XCTest
import SwiftData
@testable import Picnic

/// The journal against this repo's real server/queue-server.mjs, which
/// sim-test.yml starts on localhost with temp folders. Never skips: with no
/// server this fails.
@MainActor
final class RealServerTests: XCTestCase {
    private var containers: [ModelContainer] = []

    private func journal(_ dir: URL, token: String) -> EventJournal {
        let send: EventJournal.Send = { request in
            var local = request
            var parts = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            parts.host = "127.0.0.1"
            local.url = parts.url
            local.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return try await URLSession.shared.data(for: local)
        }
        return EventJournal(url: dir.appendingPathComponent("EventJournal.jsonl"), send: send,
                            drainDelay: nil, build: "e2e")
    }

    private func store(_ journal: EventJournal, library: RestoreLibrary = .everyID) throws -> SortStore {
        let container = try TestSupport.inMemoryContainer()
        containers.append(container)
        return SortStore(context: container.mainContext, journal: journal, legacy: .none, library: library)
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testEveryKindReachesTheRealServerAndRestoresOnASecondInstall() async throws {
        guard let token = ProcessInfo.processInfo.environment["PICNIC_E2E_TOKEN"] else {
            return XCTFail("no server token: sim-test.yml must start the server and pass it")
        }
        let first = journal(try tempDir(), token: token)
        let sorting = try store(first)
        try sorting.setState(.kept, forID: "e2e-a", monthKey: "2026-01")
        try sorting.setMonthManuallySorted(true, monthKey: "2026-02")
        try sorting.markGroupResolved("e2e-group")
        try sorting.decideAlbum(.keep, albumId: "al1", mediaKey: "m1")
        try sorting.saveAlbumTrim(RemoteTrim(startSec: 0, endSec: 2), albumId: "al1", mediaKey: "m1")
        try sorting.decideAlbum(.keep, albumId: "nosuchalbum", mediaKey: "m1")
        await first.drain(ignoreBackoff: true)

        XCTAssertEqual(first.events().count, 6)
        XCTAssertEqual(first.waiting().count, 0, "the server must name every id in held")
        let refused = first.events().last!.eventId
        XCTAssertEqual(first.problems.map(\.eventId), [refused], "\(first.problems)")
        XCTAssertTrue(first.problems.first?.reason.contains("unknown album") ?? false, "\(first.problems)")
        XCTAssertNotNil(first.waitingAlbum("nosuchalbum").decisions["m1"], "the refused choice stays on the phone")

        // Throws if any `at` (album rows take theirs from a file time) is not a string.
        let second = journal(try tempDir(), token: token)
        let payload = try await second.fetchRestore()
        XCTAssertNotNil(payload.albums["al2"]?.decisions["m9"]?.at, "a decision older than the event log")

        let restored = try store(second)
        await restored.restoreFromServer()
        XCTAssertNil(restored.saveError)
        XCTAssertEqual(restored.state(forID: "e2e-a"), .kept)
        XCTAssertTrue(restored.isMonthManuallySorted("2026-02"))
        XCTAssertTrue(restored.isGroupResolved("e2e-group"))
        XCTAssertEqual(restored.state(forID: "gphotos:al1:m1"), .kept)
        XCTAssertEqual(restored.state(forID: "gphotos:al2:m9"), .kept)
        XCTAssertEqual(second.events().count, 0, "restore journals nothing")

        // The app's restore leaves trims to the album listing; check the server kept it.
        var request = URLRequest(url: URL(string: "http://127.0.0.1:8307/events/restore")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await URLSession.shared.data(for: request)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let albums = try XCTUnwrap(raw["albums"] as? [String: [String: [String: [String: Any]]]])
        let trim = try XCTUnwrap(albums["al1"]?["trims"]?["m1"])
        XCTAssertEqual(trim["endSec"] as? Double, 2)
        for (album, sections) in albums {
            for entries in sections.values {
                for (key, entry) in entries { XCTAssertTrue(entry["at"] is String, "\(album)/\(key): \(entry)") }
            }
        }
    }

    func testAnOldChoiceIsFoundOnAnotherPhoneOnceDescribed() async throws {
        guard let token = ProcessInfo.processInfo.environment["PICNIC_E2E_TOKEN"] else {
            return XCTFail("no server token: sim-test.yml must start the server and pass it")
        }
        let asset = JournalEvent.Asset(creationDate: "2026-01-01T00:00:07.000Z", pixelWidth: 31, pixelHeight: 47, mediaType: 1)
        func phone(_ id: String) -> RestoreLibrary {
            RestoreLibrary(present: { $0.intersection([id]) }, all: { [(id: id, asset: asset)] })
        }
        let old = journal(try tempDir(), token: token)
        let sorting = try store(old, library: phone("old-phone-id"))
        try sorting.setState(.kept, forID: "old-phone-id", monthKey: "2026-01")
        await sorting.describeChoices()
        await old.drain(ignoreBackoff: true)
        XCTAssertEqual(old.waiting().count, 0)

        let restored = try store(journal(try tempDir(), token: token), library: phone("new-phone-id"))
        await restored.restoreFromServer()
        XCTAssertEqual(restored.state(forID: "new-phone-id"), .kept)
    }
}
