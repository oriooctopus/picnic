import XCTest
import SwiftData
@testable import Picnic

/// The batch-delete grids (Screenshots "All" and "Uploaded") must arm a Google
/// Photos mirror job for exactly the ids they delete, like the deck does.
@MainActor
final class GridDeleteMirrorTests: XCTestCase {
    private var container: ModelContainer!

    private func makeStore() throws -> MirrorQueueStore {
        container = try ModelContainer(
            for: PersistenceController.schema,
            configurations: [ModelConfiguration(schema: PersistenceController.schema, isStoredInMemoryOnly: true)]
        )
        return MirrorQueueStore(
            context: ModelContext(container),
            post: { _ in throw URLError(.notConnectedToInternet) },
            existingAssetIDs: { _ in [] }
        )
    }

    private func prep(_ ids: [String]) -> MirrorDeletePrep {
        MirrorDeletePrep(
            infos: ids.map { MirrorAssetInfo(localID: $0, creationDate: nil, pixelWidth: 10, pixelHeight: 10, isVideo: false, isLivePhoto: false) },
            filenames: Dictionary(uniqueKeysWithValues: ids.map { ($0, "IMG_\($0).PNG") }),
            thumbnails: [:]
        )
    }

    func testGridConfirmArmsMirrorJobsForDeletedIdsOnly() async throws {
        let store = try makeStore()
        var deleted: [String] = []
        var statusesDuringDelete: [String] = []
        let mirrored = SuperappUploadsViewModel.mirroredDelete(
            mirrorQueue: store,
            prepare: { self.prep($0) },
            delete: { ids in
                statusesDuringDelete = try ModelContext(self.container).fetch(FetchDescriptor<MirrorJobRecord>()).map(\.status)
                deleted = ids
            }
        )
        let vm = SuperappUploadsViewModel(
            loadItems: { ["a", "b", "c", "d"].map { .init(id: $0, assetID: $0) } },
            deleteAssets: mirrored,
            resolve: { _, _ in }
        )
        await vm.load()
        vm.toggle(.init(id: "b", assetID: "b"))
        vm.toggle(.init(id: "d", assetID: "d"))

        await vm.confirm()

        XCTAssertEqual(vm.state, .done)
        XCTAssertEqual(deleted.sorted(), ["a", "c"])
        XCTAssertEqual(statusesDuringDelete.sorted(), ["armed", "armed"], "jobs must be armed before the delete runs")
        let rows = try ModelContext(container).fetch(FetchDescriptor<MirrorJobRecord>())
        XCTAssertEqual(rows.compactMap(\.assetLocalID).sorted(), ["a", "c"])
        XCTAssertEqual(rows.map(\.filename).sorted(), ["IMG_a.PNG", "IMG_c.PNG"])
    }

    func testDeclinedGridDeleteArmsNothing() async throws {
        let store = try makeStore()
        let mirrored = SuperappUploadsViewModel.mirroredDelete(
            mirrorQueue: store, prepare: { self.prep($0) }, delete: { _ in throw URLError(.cancelled) }
        )
        let vm = SuperappUploadsViewModel(
            loadItems: { [.init(id: "a", assetID: "a")] }, deleteAssets: mirrored, resolve: { _, _ in }
        )
        await vm.load()
        await vm.confirm()

        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<MirrorJobRecord>()).count, 0)
    }
}
