import XCTest
import Photos
import SwiftData
@testable import Picnic

/// Declining the iOS "Allow Picnic to delete N photos?" prompt (PHPhotosErrorDomain 3072)
/// must let the deck close with marks still pending and no armed mirror job left behind.
@MainActor
final class DeckDeclineTests: XCTestCase {
    func testDeclinedPromptIsNotAFailure() {
        XCTAssertEqual(DeckViewModel.CommitOutcome.of(PHPhotosError(.userCancelled)), .declined)
        XCTAssertEqual(DeckViewModel.CommitOutcome.of(NSError(domain: PHPhotosErrorDomain, code: 3072)), .declined)
    }

    func testRealFailuresStillFail() {
        XCTAssertEqual(DeckViewModel.CommitOutcome.of(PHPhotosError(.accessUserDenied)), .failed)
        XCTAssertEqual(DeckViewModel.CommitOutcome.of(URLError(.timedOut)), .failed)
    }

    func testDeclinedDeckDeleteRollsBackArmedMirrorJobs() async throws {
        let container = try ModelContainer(
            for: PersistenceController.schema,
            configurations: [ModelConfiguration(schema: PersistenceController.schema, isStoredInMemoryOnly: true)]
        )
        let store = MirrorQueueStore(context: ModelContext(container), post: { _ in }, existingAssetIDs: { _ in [] })
        store.deleteInPhotoKit = { _ in throw PHPhotosError(.userCancelled) }
        let prep = MirrorDeletePrep(
            infos: ["a", "b"].map { MirrorAssetInfo(localID: $0, creationDate: nil, pixelWidth: 1, pixelHeight: 1, isVideo: false, isLivePhoto: false) },
            filenames: [:], thumbnails: [:]
        )
        do {
            try await store.deleteMirrored(ids: ["a", "b"]) { prep }
            XCTFail("declined delete did not throw")
        } catch {
            XCTAssertEqual(DeckViewModel.CommitOutcome.of(error), .declined)
        }
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<MirrorJobRecord>()).count, 0)
    }
}
