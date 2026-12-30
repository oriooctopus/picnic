import XCTest
@testable import Picnic

/// What a long history costs on the main thread. Prints `PERF` lines; the
/// bounds only catch an order-of-magnitude regression on a slow CI runner.
@MainActor
final class JournalPerfTests: XCTestCase {
    private func ms(_ times: Int = 1, _ body: () throws -> Void) rethrows -> Double {
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<times { try body() }
        return (CFAbsoluteTimeGetCurrent() - start) * 1000 / Double(times)
    }

    private func measure(_ n: Int, allWaiting: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("perf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("EventJournal.jsonl")
        var text = "{\"installId\":\"perf\"}\n"
        for i in 1...n {
            let at = EventJournal.isoString(Date(timeIntervalSince1970: 1_700_000_000 + Double(i)))
            text += "{\"eventId\":\"e\(i)\",\"installId\":\"perf\",\"seq\":\(i),\"build\":\"b\",\"at\":\"\(at)\","
                + "\"kind\":\"swipe\",\"itemId\":\"item-\(i)\",\"monthKey\":\"2026-01\",\"state\":\"kept\"}\n"
        }
        try Data(text.utf8).write(to: url)
        if !allWaiting {
            let held = (1...(n - 10)).map { "\"e\($0)\"" }.joined(separator: ",")
            try Data("{\"held\":[\(held)],\"problems\":[],\"unsupplied\":0}".utf8)
                .write(to: url.appendingPathExtension("state"))
        }

        var journal: EventJournal!
        let load = ms { journal = EventJournal(url: url, send: EventJournal.fakeSend(offline: false),
                                               drainDelay: nil, build: "b") }
        XCTAssertEqual(journal.events().count, n)
        let append = try ms(10) { try journal.append([.group("g", resolved: true)]) }
        var waiting = 0
        let waitingCost = ms(20) { waiting = journal.waiting().count }
        XCTAssertEqual(waiting, allWaiting ? n + 10 : 20)
        let banner = ms(3) {
            _ = BackupBannerLogic.label(
                waiting: journal.waiting().lazy.map { EventJournal.date(fromISO: $0.at) ?? .distantPast },
                unsupplied: 0, problems: 0, now: Date())
        }
        var drain = 0.0
        if !allWaiting {
            let start = CFAbsoluteTimeGetCurrent()
            await journal.drain()
            drain = (CFAbsoluteTimeGetCurrent() - start) * 1000
        }
        print(String(format: "PERF n=%d allWaiting=%d load=%.1fms append=%.2fms waiting=%.3fms banner=%.2fms drain20=%.1fms",
                     n, allWaiting ? 1 : 0, load, append, waitingCost, banner, drain))
        XCTAssertLessThan(load, 3000)
        XCTAssertLessThan(append, 100)
    }

    func testCostAtTenAndThirtyThousandEvents() async throws {
        for n in [10_000, 30_000] {
            try await measure(n, allWaiting: false)
            try await measure(n, allWaiting: true)
        }
    }
}
