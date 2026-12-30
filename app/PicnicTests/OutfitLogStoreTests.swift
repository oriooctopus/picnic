import XCTest
import SwiftData
@testable import Picnic

/// Import-job behavior against a stubbed URLProtocol: request shape, and that
/// a failed upload stays pending (and is retried with the SAME op id) rather
/// than being dropped or marked logged-and-sent.
@MainActor
final class OutfitLogStoreTests: XCTestCase {

    final class StubProtocol: URLProtocol {
        static var statuses: [Int] = []
        /// Body of every reply; nil = what the outfits server really sends.
        static var reply: Data?
        static var requests: [(request: URLRequest, body: Data)] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            var body = Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    if n <= 0 { break }
                    body.append(buf, count: n)
                }
                stream.close()
            } else if let b = request.httpBody {
                body = b
            }
            Self.requests.append((request, body))
            let status = Self.statuses.isEmpty ? 201 : Self.statuses.removeFirst()
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.reply ?? Data(#"{"id":"o1","ok":true,"removed":1}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3])
    private let assetID = "ABC-123/L0/001"

    override func setUp() {
        StubProtocol.statuses = []
        StubProtocol.reply = nil
        StubProtocol.requests = []
    }

    private func makeStore() throws -> (OutfitLogStore, ModelContext) {
        let container = try ModelContainer(
            for: PersistenceController.schema,
            configurations: [ModelConfiguration(schema: PersistenceController.schema, isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        return (makeStore(context), context)
    }

    /// Injected clock: the un-log grace is measured on it, so tests step past
    /// it instead of sleeping.
    private var clock = Date()

    private func makeStore(_ context: ModelContext) -> OutfitLogStore {
        let uploader = makeUploader()
        return OutfitLogStore(context: context, upload: uploader.upload, remove: uploader.remove,
                              now: { [unowned self] in self.clock })
    }

    private func makeUploader() -> OutfitUploader {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let jpeg = self.jpeg
        return OutfitUploader(
            session: URLSession(configuration: config),
            url: URL(string: "http://host.test:8314/api/outfits/import")!,
            loadJPEG: { _ in jpeg }
        )
    }

    private func waitUntil(_ cond: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if cond() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("condition not reached", file: file, line: line)
    }

    private func jobs(_ context: ModelContext) throws -> [OutfitImportJob] {
        try context.fetch(FetchDescriptor<OutfitImportJob>())
    }

    func testRequestShape() async throws {
        let (store, context) = try makeStore()
        let day = Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 23, minute: 30))!
        store.log(assetID: assetID, takenAt: day)
        XCTAssertTrue(store.loggedIDs.contains(assetID), "logged state is immediate, before any upload")
        await waitUntil { StubProtocol.requests.count == 1 }

        let (req, body) = StubProtocol.requests[0]
        let job = try XCTUnwrap(jobs(context).first)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.absoluteString, "http://host.test:8314/api/outfits/import")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Op-Id"), job.opID.uuidString)
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Media-Id"), assetID)
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Taken-At"), "2026-03-07")
        XCTAssertEqual(body, jpeg)
        await waitUntil { job.status == "sent" }
    }

    func testFailedUploadStaysPendingThenRetriesWithSameOpId() async throws {
        StubProtocol.statuses = [500, 200]
        let (store, context) = try makeStore()
        store.log(assetID: assetID, takenAt: Date())
        await waitUntil { StubProtocol.requests.count == 1 }
        let job = try XCTUnwrap(jobs(context).first)
        await waitUntil { job.attemptCount == 1 }
        XCTAssertEqual(job.status, "pending")
        XCTAssertEqual(store.pendingCount(), 1)
        XCTAssertTrue(store.loggedIDs.contains(assetID), "a failed upload must not un-log the photo")

        // A new store over the same context (relaunch) sees the job and the logged set.
        // On the same clock as the first: `clock` is set when the suite loads, so against
        // the real time the backoff has already run out on a slow machine.
        let relaunched = makeStore(context)
        XCTAssertTrue(relaunched.loggedIDs.contains(assetID))
        // The 500 set a backoff, so an ordinary drain right away leaves the job alone;
        // a network-restored/Retry drain ignores it.
        await relaunched.drainQueue()
        XCTAssertEqual(StubProtocol.requests.count, 1, "job still in backoff must not be retried by an ordinary drain")
        await relaunched.drainQueue(ignoreBackoff: true)

        XCTAssertEqual(StubProtocol.requests.count, 2)
        XCTAssertEqual(StubProtocol.requests[1].request.value(forHTTPHeaderField: "X-Op-Id"),
                       StubProtocol.requests[0].request.value(forHTTPHeaderField: "X-Op-Id"))
        XCTAssertEqual(job.status, "sent")
        XCTAssertEqual(relaunched.pendingCount(), 0)
    }

    func testLoggingTwiceDoesNotCreateSecondJob() async throws {
        let (store, context) = try makeStore()
        store.log(assetID: assetID, takenAt: Date())
        store.log(assetID: assetID, takenAt: Date())
        await waitUntil { StubProtocol.requests.count == 1 }
        XCTAssertEqual(try jobs(context).count, 1)
    }

    /// Logs the photo and waits for its import to be sent.
    private func logAndSend(_ store: OutfitLogStore, _ context: ModelContext) async throws -> OutfitImportJob {
        store.log(assetID: assetID, takenAt: Date())
        let job = try XCTUnwrap(jobs(context).first)
        await waitUntil { job.status == "sent" }
        return job
    }

    func testUnlogWaitsOutGraceThenDeletesAndDropsRow() async throws {
        let (store, context) = try makeStore()
        let job = try await logAndSend(store, context)
        let importOp = job.opID
        store.unlog(assetID: assetID)
        XCTAssertFalse(store.loggedIDs.contains(assetID), "un-log is immediate")

        // Inside the grace nothing is sent, not even by a forced drain.
        await store.drainQueue(ignoreBackoff: true)
        XCTAssertEqual(StubProtocol.requests.count, 1)

        clock = clock.addingTimeInterval(OutfitLogStore.removeGrace + 1)
        StubProtocol.statuses = [200]
        await store.drainQueue()
        XCTAssertEqual(StubProtocol.requests.count, 2)
        let (req, body) = StubProtocol.requests[1]
        XCTAssertEqual(req.httpMethod, "DELETE")
        XCTAssertEqual(req.url?.absoluteString, "http://host.test:8314/api/outfits/media/ABC-123%2FL0%2F001")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
        XCTAssertEqual(json["opId"], "rm-\(importOp.uuidString)")
        XCTAssertEqual(try jobs(context).count, 0, "row goes once the DELETE succeeded")

        // Logging again afterwards is a fresh import.
        store.log(assetID: assetID, takenAt: Date())
        await waitUntil { StubProtocol.requests.count == 3 }
        XCTAssertEqual(StubProtocol.requests[2].request.httpMethod, "POST")
        XCTAssertNotEqual(StubProtocol.requests[2].request.value(forHTTPHeaderField: "X-Op-Id"), importOp.uuidString)
    }

    func testUndoInsideGraceSendsNothing() async throws {
        let (store, context) = try makeStore()
        let job = try await logAndSend(store, context)
        store.unlog(assetID: assetID)
        store.log(assetID: assetID, takenAt: Date())
        XCTAssertTrue(store.loggedIDs.contains(assetID))
        XCTAssertEqual(job.status, "sent", "Undo restores the sent import, no re-upload")
        clock = clock.addingTimeInterval(OutfitLogStore.removeGrace + 1)
        await store.drainQueue(ignoreBackoff: true)
        XCTAssertEqual(StubProtocol.requests.count, 1, "neither a DELETE nor a second import")
        XCTAssertEqual(try jobs(context).count, 1)
    }

    func testUnlogSurvivesRelaunchAndRetriesAfterFailure() async throws {
        let (store, context) = try makeStore()
        _ = try await logAndSend(store, context)
        store.unlog(assetID: assetID)

        let relaunched = makeStore(context)
        XCTAssertFalse(relaunched.loggedIDs.contains(assetID), "un-logged state persists")
        clock = clock.addingTimeInterval(OutfitLogStore.removeGrace + 1)
        StubProtocol.statuses = [500, 200]
        await relaunched.drainQueue()
        XCTAssertEqual(StubProtocol.requests.count, 2)
        XCTAssertEqual(try jobs(context).first?.status, "removing", "a failed DELETE stays queued, never parked as a failed upload")
        XCTAssertEqual(relaunched.failedCount, 0)
        await relaunched.drainQueue(ignoreBackoff: true)
        XCTAssertEqual(StubProtocol.requests.count, 3)
        XCTAssertEqual(StubProtocol.requests[2].request.httpMethod, "DELETE")
        XCTAssertEqual(try jobs(context).count, 0)
    }

    func testReviewURLPercentEncodesSlashes() {
        XCTAssertEqual(OutfitReview.url(forAssetID: assetID).absoluteString,
                       "overland://outfits/media/ABC-123%2FL0%2F001")
    }

    /// A Wi-Fi login page answering 200 is not the server taking the photo, nor
    /// taking the un-log: both jobs stay queued.
    func testLoginPage200KeepsTheImportAndTheUnlogQueued() async throws {
        let (store, context) = try makeStore()
        StubProtocol.reply = Data("<html>Sign in to Wi-Fi</html>".utf8)
        StubProtocol.statuses = [200, 200]
        store.log(assetID: assetID, takenAt: Date())
        await waitUntil { (try? jobs(context).first?.attemptCount) == 1 }
        XCTAssertEqual(try jobs(context).first?.status, "pending")

        store.unlog(assetID: assetID)
        clock = clock.addingTimeInterval(OutfitLogStore.removeGrace + 1)
        await store.drainQueue()
        XCTAssertEqual(StubProtocol.requests.last?.request.httpMethod, "DELETE", "the un-log was not attempted")
        XCTAssertEqual(try jobs(context).first?.status, "removing", "a login page must not drop the un-log")
    }

    /// The hanger must not fill (or empty) for a change the phone never saved.
    func testFailedSaveLeavesTheHangerAsItWas() throws {
        struct DiskFull: Error {}
        let (_, context) = try makeStore()
        var full = true
        let store = OutfitLogStore(context: context, upload: { _ in }, remove: { _ in },
                                   save: { if full { throw DiskFull() }; try context.save() })

        XCTAssertFalse(store.log(assetID: assetID, takenAt: Date()))
        XCTAssertFalse(store.loggedIDs.contains(assetID))
        XCTAssertEqual(try jobs(context).count, 0)

        full = false
        XCTAssertTrue(store.log(assetID: assetID, takenAt: Date()))
        full = true
        XCTAssertFalse(store.unlog(assetID: assetID))
        XCTAssertTrue(store.loggedIDs.contains(assetID))
        XCTAssertNotEqual(try jobs(context).first?.status, "removing")
    }
}
