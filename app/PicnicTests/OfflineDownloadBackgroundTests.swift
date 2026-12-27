import XCTest
@testable import Picnic

@MainActor
private final class FakeTask: ContinuedDownloadTask {
    var reports: [(done: Int, total: Int)] = []
    var finished: [Bool] = []
    var expire: (@MainActor () -> Void)?
    func report(done: Int, total: Int) { reports.append((done, total)) }
    func onExpiration(_ handler: @escaping @MainActor () -> Void) { expire = handler }
    func finish(success: Bool) { finished.append(success) }
}

/// Holds every fetch until opened.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var _open = false
    private var _calls = 0
    var calls: Int { lock.withLock { _calls } }
    func open() { lock.withLock { _open = true } }
    var fetch: OfflineDownloader.Fetch {
        { [self] _, _ in
            lock.withLock { _calls += 1 }
            while !lock.withLock({ _open }) { try await Task.sleep(nanoseconds: 2_000_000) }
        }
    }
}

/// A Download run outliving the app being on screen, and the 1 GB free-space stop.
@MainActor
final class OfflineDownloadBackgroundTests: XCTestCase {
    private let month = PlanMonth(year: 2026, month: 3, photoIDs: (0..<8).map { "a\($0)" }, videoIDs: [])
    private var free: Int64? = 50_000_000_000
    private var clock = Date(timeIntervalSince1970: 1_000_000)
    private var submissions = 0
    private var foreground = true

    private func make(_ fetch: @escaping OfflineDownloader.Fetch) -> OfflineDownloader {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("odb-\(UUID().uuidString)")
        let d = OfflineDownloader(defaults: UserDefaults(suiteName: "odb-\(UUID().uuidString)")!, directory: dir,
                                  fetch: fetch, freeSpace: { self.free }, now: { self.clock })
        d.update(months: [month], pace: 8)
        return d
    }

    private func background(_ d: OfflineDownloader) -> OfflineDownloadBackground {
        OfflineDownloadBackground(downloader: d, submit: { self.submissions += 1; return true },
                                  isForeground: { self.foreground })
    }

    func testRunRequestsOneTaskReportsProgressAndEndsIt() async {
        let gate = Gate()
        let d = make(gate.fetch)
        let bg = background(d)
        d.start()
        bg.sync()
        XCTAssertEqual(submissions, 1, "one request per run")
        let task = FakeTask()
        bg.began(task)
        XCTAssertEqual(task.reports.last?.total, 8)
        gate.open()
        await eventually("run ends") { d.state == .idle }
        await eventually("task ended") { !task.finished.isEmpty }
        XCTAssertEqual(task.finished, [true])
        XCTAssertGreaterThanOrEqual(task.reports.last?.done ?? 0, 7, "progress follows the run")
    }

    func testPauseEndsTheTask() {
        let d = make(Gate().fetch)
        let bg = background(d)
        d.start()
        let task = FakeTask()
        bg.began(task)
        d.pause()
        XCTAssertEqual(task.finished, [false])
    }

    /// iOS ends the task early: the run stays alive and the next foreground asks again.
    func testExpiredTaskIsRequestedAgainOnlyInForeground() {
        let d = make(Gate().fetch)
        let bg = background(d)
        d.start()
        let task = FakeTask()
        bg.began(task)
        task.expire?()
        XCTAssertEqual(task.finished, [false])
        XCTAssertEqual(d.state, .running)
        foreground = false
        bg.sync()
        XCTAssertEqual(submissions, 1, "iOS refuses requests from the background")
        foreground = true
        bg.sync()
        XCTAssertEqual(submissions, 2)
    }

    func testNothingDownloadsUnderOneGigabyteAndItContinuesWithRoom() async {
        let gate = Gate()
        gate.open()
        free = 999_999_999
        let d = make(gate.fetch)
        d.start()
        XCTAssertEqual(d.state, .paused)
        XCTAssertTrue(d.lowSpace)
        XCTAssertEqual(gate.calls, 0)
        d.resumeIfInterrupted()
        XCTAssertEqual(gate.calls, 0, "still full")
        free = 5_000_000_000
        d.resumeIfInterrupted()
        XCTAssertFalse(d.lowSpace)
        await eventually("finishes") { d.state == .idle && d.doneCount == 8 }
    }

    func testRunStopsWhenThePhoneFillsUpMidway() async {
        let gate = Gate()
        let d = make(gate.fetch)
        d.start()
        await eventually("4 in flight") { gate.calls == 4 }
        free = 500_000_000
        gate.open()
        await eventually("in-flight items finish") { d.inFlightCount == 0 }
        XCTAssertEqual(gate.calls, 4, "no new item starts")
        XCTAssertTrue(d.lowSpace)
        XCTAssertEqual(d.state, .paused)
    }

    func testAnItemThatWouldCrossTheLimitCounts() {
        XCTAssertFalse(FreeSpace.isLow(free: 3_000_000_000, adding: 1_900_000_000))
        XCTAssertTrue(FreeSpace.isLow(free: 3_000_000_000, adding: 2_100_000_000))
    }

    /// Finish ends the run for good: nothing new starts, the downloaded photos
    /// stay, and neither a foreground, a month refresh nor a relaunch restarts it.
    func testFinishEarlyKeepsPhotosAndNeverRestarts() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("odb-\(UUID().uuidString)")
        let defaults = UserDefaults(suiteName: "odb-\(UUID().uuidString)")!
        let gate = Gate()
        let fetch = gate.fetch
        let make = {
            OfflineDownloader(defaults: defaults, directory: dir, fetch: { item, q in
                if item.id == "a0" { throw OfflineDownloader.FetchError.incomplete("a0") }
                if item.id != "a1" { try await fetch(item, q) }
            }, freeSpace: { self.free })
        }
        let d = make()
        d.update(months: [month], pace: 8)
        let bg = background(d)
        d.start()
        let task = FakeTask()
        bg.began(task)
        await eventually("one failed, one done, 4 held") { d.failedCount == 1 && d.doneCount == 1 && gate.calls == 4 }
        d.finish()
        XCTAssertEqual(task.finished, [true])
        gate.open()
        await eventually("in-flight items finish") { d.inFlightCount == 0 }
        XCTAssertEqual(d.doneCount, 5)
        d.resumeIfInterrupted()
        d.update(months: [month], pace: 8)
        XCTAssertEqual(d.state, .idle)
        XCTAssertEqual(gate.calls, 4)

        let relaunched = make()
        relaunched.update(months: [month], pace: 8)
        relaunched.resumeIfInterrupted()
        XCTAssertEqual(relaunched.state, .idle)
        XCTAssertEqual(relaunched.doneCount, 5, "photos that finished after the tap are remembered")
    }

    /// A night of suspension between two photos must not become the download speed.
    func testEtaIgnoresTimeSpentSuspended() async {
        let d = make({ item, _ in
            if item.id == "a7" { try await Task.sleep(nanoseconds: 60_000_000_000) }
        })
        d.onDownloaded = { [unowned d] _ in
            // Two photos, then ten hours, then one photo a second.
            self.clock += d.doneCount == 2 ? 36_000 : 1
        }
        d.start()
        await eventually("7 of 8 done") { d.doneCount == 7 }
        XCTAssertEqual(d.etaMinutes, 1)
    }
}
