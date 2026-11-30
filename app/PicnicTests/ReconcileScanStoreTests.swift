import XCTest
@testable import Picnic

/// The ambient Clean up Google scan: durable manifest upload that retries,
/// a poller that ends in ready/failed, and an error message that names the URLError code.
@MainActor
final class ReconcileScanStoreTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("scan-store-\(UUID().uuidString)")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private let assets = [ReconcileManifestAsset(filename: "A.JPG", creationDate: "2026-11-01T10:00:00Z", pixelWidth: 10, pixelHeight: 20)]

    private func response(_ status: String, count: Int = 0, error: String? = nil) -> ReconcileResponse {
        var json: [String: Any] = ["month": "2026-11", "status": status, "totalCandidates": count, "items": [Any]()]
        if let error { json["error"] = error }
        return try! JSONDecoder().decode(ReconcileResponse.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private final class Counter { var posts = 0; var failWith: Error? }

    private func makeStore(_ counter: Counter, fetch: @escaping (String) async throws -> ReconcileResponse) -> ReconcileScanStore {
        ReconcileScanStore(directory: dir, post: { _, _ in
            counter.posts += 1
            if let e = counter.failWith { throw e }
        }, fetch: fetch, pollSleep: { await Task.yield() })
    }

    private func waitFor(_ store: ReconcileScanStore, _ want: ReconcileScanStore.State, month: String = "2026-11") async {
        for _ in 0..<500 where store.states[month] != want { try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(store.states[month], want)
    }

    private var pendingFiles: [String] { (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] }

    func testStartReturnsImmediatelyWithUploadingStateAndDurableFile() {
        let c = Counter()
        c.failWith = URLError(.notConnectedToInternet)
        let store = makeStore(c) { _ in self.response("scanning") }
        store.start(month: "2026-11", assets: assets)
        XCTAssertEqual(store.states["2026-11"], .uploading)
        XCTAssertEqual(pendingFiles, ["2026-11.json"])
    }

    func testOfflineUploadKeepsManifestAndRetriesOnNextDrain() async {
        let c = Counter()
        c.failWith = URLError(.notConnectedToInternet)
        let store = makeStore(c) { _ in self.response("ready", count: 4) }
        store.start(month: "2026-11", assets: assets)
        await store.drain()
        XCTAssertEqual(store.states["2026-11"], .uploading)
        XCTAssertEqual(pendingFiles, ["2026-11.json"])
        c.failWith = nil
        await store.drain()
        await waitFor(store, .ready(4))
        XCTAssertEqual(pendingFiles, [], "a finished scan clears its durable record")
    }

    func testManifestSurvivesRelaunch() async {
        let c = Counter()
        c.failWith = URLError(.timedOut)
        let first = makeStore(c) { _ in self.response("scanning") }
        first.start(month: "2026-11", assets: assets)
        await first.drain()
        c.failWith = nil
        let relaunched = makeStore(c) { _ in self.response("ready", count: 2) }
        await relaunched.drain()
        await waitFor(relaunched, .ready(2))
    }

    func testUploadedManifestIsNotPostedAgain() async {
        let c = Counter()
        let store = makeStore(c) { _ in self.response("scanning") }
        store.start(month: "2026-11", assets: assets)
        await store.drain()
        await store.drain()
        XCTAssertEqual(c.posts, 1)
        XCTAssertEqual(store.states["2026-11"], .scanning)
    }

    func testFailedScanShowsOnTheCard() async {
        let c = Counter()
        let store = makeStore(c) { _ in self.response("failed", error: "worker exited with code 1") }
        store.start(month: "2026-11", assets: assets)
        await waitFor(store, .failed("worker exited with code 1"))
    }

    func testServerRefusalIsPermanentFailureNotRetriedForever() async {
        let c = Counter()
        c.failWith = MirrorClientError.badStatus(401)
        let store = makeStore(c) { _ in self.response("scanning") }
        store.start(month: "2026-11", assets: assets)
        await store.drain()
        await store.drain()
        XCTAssertEqual(c.posts, 1)
        XCTAssertEqual(store.states["2026-11"], .failed("The Picnic server refused this app's access token."))
        XCTAssertEqual(pendingFiles, [])
    }

    func testReviewSkipsManifestPostOnlyWhenReady() async {
        let vm = ReconcileViewModel(monthKey: "2026-11", candidateProvider: { _ in self.response("ready", count: 0) })
        await vm.load(manifestAssets: assets, skipManifestPost: true)
        XCTAssertEqual(vm.state, .loaded)
    }

    func testUrlErrorMessageNamesTheCode() {
        XCTAssertTrue(ReconcileErrorMessage.plain(URLError(.cannotFindHost)).contains("(-1003)"))
        XCTAssertTrue(ReconcileErrorMessage.plain(URLError(.timedOut)).contains("(-1001)"))
    }
}
