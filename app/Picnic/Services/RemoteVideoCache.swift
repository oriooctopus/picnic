import CryptoKit
import Foundation

/// Whole-file disk cache of remote-album videos, so loaded-only mode can treat
/// a remote video like a downloaded local one: hidden until the file is on the
/// phone, then played from disk with no buffer-gate wait.
///
/// Videos are big, so the cap is small (`maxFiles`); DeckPrefetcher only asks
/// for the next `videoAhead` of them, forward only.
enum RemoteVideoCache {
    /// Must stay above DeckPrefetcher.videoAhead with room for the card being
    /// watched and a few already passed, or trim() evicts what it just fetched.
    static let maxFiles = 20

    /// Own session: one large download at a time must not hold the pool the
    /// photo prefetch, filmstrip thumbnails and decision POSTs share.
    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: config)
    }()

    private static var directory: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("remote-video", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Hash of the whole URL (token included, so a rotation re-downloads once).
    /// The .mp4 extension is what lets AVPlayer sniff the container.
    private static func file(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return directory.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined() + ".mp4")
    }

    static func isCached(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: file(for: url).path)
    }

    /// The on-disk copy to play, or nil when not downloaded. Touches it so
    /// trimming evicts least-recently-USED.
    static func cachedFile(for url: URL) -> URL? {
        let path = file(for: url)
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
        return path
    }

    /// Ensures the whole file is on disk. Throws on transport/HTTP failure; a
    /// partial download never lands under the final name (moved in on success).
    static func prefetch(_ url: URL) async throws {
        if cachedFile(for: url) != nil { return }
        let path = file(for: url)
        #if DEBUG
        if url.isFileURL {
            try FileManager.default.copyItem(at: url, to: path)
            trim()
            return
        }
        #endif
        let (temp, response) = try await session.download(for: ServerHeaders.request(for: url))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw RemoteAlbumError.badStatus((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        try FileManager.default.moveItem(at: temp, to: path)
        trim()
    }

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
    /// Test hook: wipes the cache.
    static func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }
    #endif
}
