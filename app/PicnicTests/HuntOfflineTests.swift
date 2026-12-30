import XCTest
import SwiftData
@testable import Picnic

/// Offline / bad-network regressions: no write may be lost, marked done without
/// the server's reply, or left blocked. Nothing reaches a real server: the host
/// is the NO_HOST_BAKED_IN placeholder and the captive-portal tests answer every
/// request from a URLProtocol stub. No PhotoKit deletes.
@MainActor
final class HuntOfflineTests: XCTestCase {

    /// Answers every URLSession.shared request with a captive portal's 200 login page.
    final class CaptivePortal: URLProtocol {
        nonisolated(unsafe) static var hits: [String] = []
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.hits.append(request.url?.path ?? "?")
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "text/html"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("<html>Accept terms to use Hotel WiFi</html>".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hunt-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        CaptivePortal.hits = []
        URLProtocol.registerClass(CaptivePortal.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(CaptivePortal.self)
        try? FileManager.default.removeItem(at: dir)
    }

    func testCaptivePortal200KeepsMirrorJobPending() async throws {
        let context = ModelContext(try TestSupport.inMemoryContainer())
        context.insert(TestSupport.mirrorJob("IMG_1.HEIC"))
        try context.save()
        let store = MirrorQueueStore(context: context, existingAssetIDs: { _ in [] })
        await store.drainQueue()
        XCTAssertEqual(CaptivePortal.hits, ["/queue"], "stub was not reached, the result would mean nothing")
        XCTAssertEqual(store.pendingCount, 1, "a login page is not the mirror server: the delete must stay queued")
    }

    private func trimEntry(_ id: String) -> TrimReplaceEntry {
        TrimReplaceEntry(id: id, localID: "ABC/L0/001", filename: "IMG_1234.MOV",
                         creationDateISO8601: "2026-10-13T17:41:00Z", pixelWidth: 1920, pixelHeight: 1080)
    }

    private func stage(_ store: TrimReplaceStore, _ id: String) throws {
        let url = store.stagingURL()
        try Data("video".utf8).write(to: url)
        try store.enqueue(trimEntry(id), stagedFile: url)
    }

    func testCaptivePortal200KeepsTrimmedFile() async throws {
        let store = TrimReplaceStore(directory: dir)
        try stage(store, "tr-0123456789abcdef")
        await store.drain()
        XCTAssertFalse(CaptivePortal.hits.isEmpty, "stub was not reached")
        XCTAssertEqual(store.pendingCount, 1, "a login page is not an upload receipt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL("tr-0123456789abcdef").path),
                      "the only trimmed copy was deleted")
    }

    func testCaptivePortal200DoesNotAckSwipes() async throws {
        let journal = EventJournal(url: dir.appendingPathComponent("journal.jsonl"), drainDelay: nil)
        try journal.append([.swipe(itemId: "x", monthKey: "2026-01", state: "kept")])
        await journal.drain()
        XCTAssertEqual(CaptivePortal.hits, ["/events"], "stub was not reached")
        XCTAssertEqual(journal.waiting().count, 1, "a login page is not a receipt")
    }

    /// The other side of the receipt check: each route's real reply shape passes.
    func testServerRepliesCountAsReceipts() throws {
        let ok = HTTPURLResponse(url: URL(string: "http://x")!, statusCode: 201, httpVersion: nil, headerFields: nil)!
        for (body, key) in [(#"{"job":{},"created":true}"#, "job"), (#"{"accepted":0,"duplicates":2}"#, "accepted"),
                            (#"{"month":"2026-03","status":"scanning"}"#, "status"), (#"{"resolved":0}"#, "resolved"),
                            (#"{"ok":true,"counts":{}}"#, "counts"), (#"{"ok":true,"trim":null}"#, "trim")] {
            XCTAssertNoThrow(try MirrorClient.requireReceipt(Data(body.utf8), ok, key: key), body)
        }
    }

    func testTrimQueuedDuringAnUploadIsUploadedByThatDrainRequest() async throws {
        var uploaded: [String] = []
        var release: CheckedContinuation<Void, Never>?
        let store = TrimReplaceStore(directory: dir, upload: { entry, _ in
            uploaded.append(entry.id)
            if uploaded.count == 1 { await withCheckedContinuation { release = $0 } }
        })
        try stage(store, "tr-aaaaaaaaaaaaaaaa")
        let first = Task { await store.drain() }
        await eventually("first upload started") { release != nil }
        try stage(store, "tr-bbbbbbbbbbbbbbbb")
        await store.drain() // what enqueue's scheduleDrain / network-restored does
        release?.resume()
        await first.value
        XCTAssertEqual(uploaded, ["tr-aaaaaaaaaaaaaaaa", "tr-bbbbbbbbbbbbbbbb"],
                       "the second trim is left pending until some later launch/foreground")
    }

    /// The phone stays "online" (no NWPath change) while the box is unreachable,
    /// e.g. Tailscale off. Once it is reachable again, reopening the app should send.
    func testReopeningTheAppAfterTheServerIsBackSendsTheDelete() async throws {
        let context = ModelContext(try TestSupport.inMemoryContainer())
        var clock = Date(timeIntervalSince1970: 2_000_000_000)
        var reachable = false
        var sent = 0
        context.insert(TestSupport.mirrorJob("IMG_1.HEIC"))
        try context.save()
        let store = MirrorQueueStore(context: context, post: { _ in
            if !reachable { throw URLError(.cannotConnectToHost) }
            sent += 1
        }, existingAssetIDs: { _ in [] }, now: { clock })
        let coordinator = DrainCoordinator(drain: { await store.drainQueue(ignoreBackoff: $0) })
        await coordinator.drainAtLaunch()
        for _ in 0..<8 { // eight foregrounds over an outage, each after the backoff expired
            clock = clock.addingTimeInterval(3601)
            await coordinator.sceneBecameActive()
        }
        reachable = true
        clock = clock.addingTimeInterval(120)
        await coordinator.sceneBecameActive()
        XCTAssertEqual(sent, 1, "server reachable and app reopened, but the delete waits out an hour of backoff")
    }

    func testOfflineDownloadRunsAgainOnForegroundAfterTheNetworkReturns() async throws {
        let suite = "hunt-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let online = Flag()
        let downloader = OfflineDownloader(defaults: defaults, directory: dir, fetch: { _, _ in
            if !online.value { throw URLError(.notConnectedToInternet) }
        })
        let month = PlanMonth(year: 2026, month: 3, photoIDs: (0..<8).map { "a\($0)" }, videoIDs: [])
        downloader.update(months: [month], pace: 8)
        downloader.start()
        await eventually("offline run ended") { downloader.state == .idle && downloader.failedCount == 8 }
        online.value = true
        downloader.resumeIfInterrupted() // the foreground hook
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(downloader.doneCount, 8, "all 8 stay failed until Retry is tapped on the Download screen")
    }

    final class Flag: @unchecked Sendable { var value = false }
}
