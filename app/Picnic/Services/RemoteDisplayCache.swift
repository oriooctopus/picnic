import CryptoKit
import ImageIO
import UIKit

/// Card-size (<=2048px) images of the remote album.
///
/// WHY a disk cache of ENCODED bytes and not an NSCache of UIImages: a decoded
/// 2048x1536 bitmap is ~12.6 MB (2048x2048 ~16.8 MB). The prefetch window is
/// 750 cards (DeckPrefetcher.remoteRadius), so decoded images would cost
/// ~10 GB, which jetsam kills.
/// The encoded JPEG is ~0.6 MB, so the whole window is ~475 MB on disk, and a
/// card decodes only when it is shown (tens of ms, off the main thread).
/// Only the last few decoded images stay in memory (`decoded`, 3 entries, so
/// swiping back one card is instant): 3 x ~17 MB worst case.
///
/// Lives in Application Support (excluded from backup), NOT Caches: iOS purges
/// Caches under disk pressure, and this is the offline store the deck opens
/// from, so a purge left the loaded-only deck with a handful of cards.
/// `maxFiles` bounds it instead.
///
/// The thumbnail cache (`ThumbnailLoader.remoteImage`, 512px) is separate and
/// unchanged; the filmstrip keeps using it.
enum RemoteDisplayCache {
    /// Disk bound. The prefetch window is DeckPrefetcher.remoteRadius = 750
    /// cards ahead, so 1024 keeps the whole window plus ~270 cards of
    /// swipe-back history. At ~0.63 MB per file (measured average over the
    /// album's display images) that is ~650 MB at the cap.
    /// Must stay above the window or trim() evicts files just downloaded.
    static let maxFiles = 1024

    /// The 750-card prefetch runs on its OWN session, so its own connection
    /// pool. On URLSession.shared its 4 parallel ~0.6 MB downloads held every
    /// connection to the box; on LTE the filmstrip thumbnails and the decision
    /// POSTs (same host) queued behind them until they timed out, which showed
    /// as gray filmstrip cells and a growing "unsent" count.
    static let prefetchSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 4 // = DeckPrefetcher.remoteMaxInFlight (main-actor isolated, so not readable here)
        return URLSession(configuration: config)
    }()

    private static let decoded: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 3
        return cache
    }()

    private static var directory: URL {
        _ = migrated
        return ensureDirectory()
    }

    /// Creates the folder (first use, or after DEBUG removeAll) and marks it
    /// excluded from iCloud/iTunes backup: ~475 MB of re-downloadable images
    /// must not count against the user's backup.
    private static func ensureDirectory() -> URL {
        var dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("remote-display", isDirectory: true)
        guard !FileManager.default.fileExists(atPath: dir.path) else { return dir }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try dir.setResourceValues(values)
        } catch {
            NSLog("RemoteDisplayCache: could not prepare \(dir.path): \(error)")
        }
        return dir
    }

    /// One-time move of files left in the old Caches/remote-display folder, so
    /// an update does not throw away what is already downloaded. Lazy static:
    /// runs on first use of `directory`, once per launch (a no-op once the old
    /// folder is gone).
    private static let migrated: Void = {
        let old = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("remote-display", isDirectory: true)
        guard FileManager.default.fileExists(atPath: old.path) else { return }
        let new = ensureDirectory()
        do {
            for file in try FileManager.default.contentsOfDirectory(at: old, includingPropertiesForKeys: nil) {
                try FileManager.default.moveItem(at: file, to: new.appendingPathComponent(file.lastPathComponent))
            }
            try FileManager.default.removeItem(at: old)
        } catch {
            NSLog("RemoteDisplayCache: migration from Caches failed: \(error)")
        }
    }()

    /// A small thumbnail of the cached display JPEG at `url`, or nil when it is
    /// not on disk. Blocking (file read + decode of one small thumbnail): call
    /// off the main thread. Lets the filmstrip draw from disk instead of
    /// re-fetching the 512px thumbnail over the network.
    static func thumbnail(for url: URL, maxPixel: Int) -> UIImage? {
        let path = file(for: url)
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        return thumbnail(fileAt: path, maxPixel: maxPixel)
    }

    /// ImageIO downsample straight from the file: never decodes the full
    /// 2048px bitmap (~12 MB), which a 72px filmstrip cell would multiply by
    /// every visible cell. `FromImageAlways` so the embedded EXIF thumbnail
    /// (if any) is not used, and `WithTransform` so orientation is applied.
    static func thumbnail(fileAt path: URL, maxPixel: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(path as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// File name from a hash of the whole URL (album + mediaKey; the token
    /// query is part of it, which only means a token rotation re-downloads once).
    private static func file(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return directory.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined() + ".jpg")
    }

    static func isCached(_ url: URL) -> Bool {
        decoded.object(forKey: url as NSURL) != nil || FileManager.default.fileExists(atPath: file(for: url).path)
    }

    /// Ensures the encoded bytes are on disk. Used by the prefetcher: no decode,
    /// so the wide window costs disk, not RAM. Throws on transport/HTTP failure.
    static func prefetch(_ url: URL) async throws {
        _ = try await data(for: url, session: prefetchSession)
    }

    /// Decoded, display-ready image (decoded off the main thread so the swipe
    /// does not hitch on first draw).
    static func image(url: URL) async throws -> UIImage {
        if let hit = decoded.object(forKey: url as NSURL) { return hit }
        let bytes = try await data(for: url, session: .shared)
        let image = try await Task.detached(priority: .userInitiated) { () throws -> UIImage in
            guard let raw = UIImage(data: bytes) else { throw RemoteAlbumError.undecodableImage }
            return raw.preparingForDisplay() ?? raw
        }.value
        decoded.setObject(image, forKey: url as NSURL)
        return image
    }

    private static func data(for url: URL, session: URLSession) async throws -> Data {
        let path = file(for: url)
        if let cached = try? Data(contentsOf: path) {
            // Touch so trimming evicts least-recently-USED, not oldest-written.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
            return cached
        }
        let bytes: Data
        #if DEBUG
        if url.scheme == RemoteAlbumFixtures.displayScheme {
            bytes = RemoteAlbumFixtures.displayImage(for: url).jpegData(compressionQuality: 0.9)!
        } else {
            bytes = try await download(url, session: session)
        }
        #else
        bytes = try await download(url, session: session)
        #endif
        try bytes.write(to: path, options: .atomic)
        trim()
        return bytes
    }

    private static func download(_ url: URL, session: URLSession) async throws -> Data {
        let (data, response) = try await session.data(for: ServerHeaders.request(for: url))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw RemoteAlbumError.badStatus((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return data
    }

    /// Deletes the least-recently-used files beyond `maxFiles`.
    private static func trim() {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys),
              files.count > maxFiles else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? Date.distantPast) }
        for (file, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(files.count - maxFiles) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    #if DEBUG
    /// Test hook: wipes the disk and memory caches.
    static func removeAll() {
        decoded.removeAllObjects()
        try? FileManager.default.removeItem(at: directory)
    }
    #endif
}
