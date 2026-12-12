import XCTest
@testable import Picnic

/// Which remote display images the ambient keeper downloads, and the small
/// disk-backed filmstrip thumbnail.
final class RemoteAlbumKeeperTests: XCTestCase {
    private func item(_ key: String, kind: RemoteMediaKind = .photo, display: Bool = true) -> RemoteAlbumItem {
        RemoteAlbumItem(
            albumId: "a", mediaKey: key, captureMs: 0, width: 100, height: 100, decision: nil,
            thumbnailURL: URL(string: "https://x/thumb/\(key)")!, kind: kind,
            displayURL: display ? URL(string: "https://x/display/\(key)") : nil)
    }

    private func url(_ key: String) -> URL { URL(string: "https://x/display/\(key)")! }

    func testSkipsSortedStartsAtFirstUndecided() {
        let items = ["a", "b", "c", "d"].map { item($0) }
        let sorted: Set<String> = [items[0].id, items[1].id]
        let wanted = RemoteAlbumKeeper.wanted(items: items, isUnsorted: { !sorted.contains($0) }, isCached: { _ in false })
        XCTAssertEqual(wanted, [url("c"), url("d")])
    }

    func testSkipsVideosAndItemsWithoutDisplayURL() {
        let items = [item("a", kind: .video), item("b", display: false), item("c")]
        let wanted = RemoteAlbumKeeper.wanted(items: items, isUnsorted: { _ in true }, isCached: { _ in false })
        XCTAssertEqual(wanted, [url("c")])
    }

    func testSkipsCachedButTheyStillCountTowardTheLimit() {
        let items = ["a", "b", "c", "d"].map { item($0) }
        // Window of 3 = a, b, c; a is cached, d is outside the window.
        let wanted = RemoteAlbumKeeper.wanted(items: items, isUnsorted: { _ in true },
                                              isCached: { $0 == self.url("a") }, limit: 3)
        XCTAssertEqual(wanted, [url("b"), url("c")])
    }

    func testCapsAtLimit() {
        let items = (0..<10).map { item("k\($0)") }
        let wanted = RemoteAlbumKeeper.wanted(items: items, isUnsorted: { _ in true }, isCached: { _ in false }, limit: 4)
        XCTAssertEqual(wanted.count, 4)
        XCTAssertEqual(wanted.first, url("k0"))
    }

    func testThumbnailFromFileIsNoLargerThanRequested() throws {
        let size = CGSize(width: 800, height: 600)
        let jpeg = try XCTUnwrap(UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }.jpegData(compressionQuality: 0.8))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        try jpeg.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let thumb = try XCTUnwrap(RemoteDisplayCache.thumbnail(fileAt: file, maxPixel: 72))
        let pixels = max(thumb.size.width * thumb.scale, thumb.size.height * thumb.scale)
        XCTAssertLessThanOrEqual(pixels, 72)
        XCTAssertGreaterThan(pixels, 0)
    }

    func testThumbnailForUncachedURLIsNil() {
        XCTAssertNil(RemoteDisplayCache.thumbnail(for: URL(string: "https://x/never-cached-\(UUID().uuidString)")!, maxPixel: 72))
    }
}
