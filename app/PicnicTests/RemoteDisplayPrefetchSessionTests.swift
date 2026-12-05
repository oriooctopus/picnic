import XCTest
@testable import Picnic

/// The remote display prefetch must not share URLSession.shared's connection
/// pool: on LTE its downloads starved the filmstrip thumbnails and decision
/// POSTs to the same host, which then timed out.
final class RemoteDisplayPrefetchSessionTests: XCTestCase {
    func testPrefetchUsesItsOwnConnectionPool() {
        let session = RemoteDisplayCache.prefetchSession
        XCTAssertFalse(session === URLSession.shared)
        XCTAssertEqual(session.configuration.httpMaximumConnectionsPerHost, 4)
    }

    @MainActor
    func testPrefetchPoolMatchesPrefetcherConcurrency() {
        XCTAssertEqual(RemoteDisplayCache.prefetchSession.configuration.httpMaximumConnectionsPerHost,
                       DeckPrefetcher.remoteMaxInFlight)
    }
}
