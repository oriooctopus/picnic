#if DEBUG
import AVFoundation
import Foundation
import UIKit

/// `--seed-remote-album`: a DEBUG-only, UI-test-only stand-in for the server so
/// the remote deck can be driven with no network. Same read-once launch-arg
/// pattern as ThumbnailLoader.simulatedUpdates / the --seed-* stages in
/// AppState. Compiled out of Release, so it can never fire on the owner's
/// installed build.
///
/// Decisions live in memory ONLY: nothing here touches the network, and the
/// only on-device write a remote swipe makes is the normal SortStore cache
/// (which the deck re-seeds from this fixture on every open).
enum RemoteAlbumFixtures {
    static let isSeeded = ProcessInfo.processInfo.arguments.contains("--seed-remote-album")
    static let itemCount = 12

    /// `--seed-remote-album-video-first`: item 0 is a playable video (a real
    /// mp4 generated on first use, so the deck's AVPlayer path runs end to
    /// end) and item 1 is a video the "server" has not cached. Off by default
    /// so the photo-only walkthrough (testRemoteAlbumDeck) is unchanged.
    static let videoFirst = ProcessInfo.processInfo.arguments.contains("--seed-remote-album-video-first")

    /// `--hold-remote-video-load`: the buffer gate (VideoPlaybackController)
    /// stays closed for `holdLoadSeconds` after the item is ready, so the
    /// loading overlay is on screen long enough for a UI test to screenshot
    /// it deterministically (a local file buffers in milliseconds otherwise).
    static let holdLoad = ProcessInfo.processInfo.arguments.contains("--hold-remote-video-load")
    static let holdLoadSeconds: Double = 5

    /// `--hold-remote-fetch-after-first`: every listing fetch after the first
    /// hangs (a 1-bar connection). The first one still answers, so the deck's
    /// saved listing exists and the second open must show it without waiting.
    static let holdFetchAfterFirst = ProcessInfo.processInfo.arguments.contains("--hold-remote-fetch-after-first")

    /// Fixture video: 40 frames at 10 fps (4 s). Every frame is one saturated
    /// color whose hue sweeps green to magenta across the clip, so two
    /// screenshots a second apart differ in plain pixel color, and the video
    /// is far brighter than the dark poster `image(for:)` draws for item 0.
    static let videoFrameCount = 40
    private static let videoSize = CGSize(width: 320, height: 480)

    /// Writes the fixture mp4 into tmp (once per process; a leftover from an
    /// earlier launch is reused) and returns its file URL.
    static func fixtureVideoURL() async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("remote-fixture-video.mp4")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let width = Int(videoSize.width), height = Int(videoSize.height)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? FixtureVideoError.writerFailed }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<videoFrameCount {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            var buffer: CVPixelBuffer?
            guard let pool = adaptor.pixelBufferPool,
                  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                  let buffer else { throw FixtureVideoError.noPixelBuffer }
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
            )
            let hue = 0.33 + 0.5 * CGFloat(frame) / CGFloat(videoFrameCount)
            context?.setFillColor(UIColor(hue: hue, saturation: 1, brightness: 1, alpha: 1).cgColor)
            context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard context != nil else { throw FixtureVideoError.noContext }
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 10)) else {
                throw writer.error ?? FixtureVideoError.writerFailed
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? FixtureVideoError.writerFailed }
        return url
    }

    enum FixtureVideoError: Error { case writerFailed, noPixelBuffer, noContext }

    /// URL scheme for fixture thumbnails. ThumbnailLoader's URL path hands any
    /// "fixture" URL to `image(for:)` instead of URLSession.
    static let thumbnailScheme = "fixture"

    /// One client for the whole process so decisions survive closing and
    /// reopening the deck within a test run.
    static let sharedClient = FixtureRemoteAlbumClient(albumId: RemoteAlbumService.oliverAlbumId)

    /// Listing cache + offline outbox for the fixture album: one fresh temp
    /// dir per process, so state lasts the test run (like `sharedClient`) but
    /// never leaks into the next one.
    static let storageDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("remote-album-fixture-\(UUID().uuidString)", isDirectory: true)

    static func thumbnailURL(mediaKey: String) -> URL {
        URL(string: "\(thumbnailScheme)://\(mediaKey)")!
    }

    /// Scheme for fixture display images; RemoteDisplayCache builds these from
    /// `displayImage(for:)` instead of URLSession (it still writes the bytes
    /// to its disk cache, so the real cache path runs).
    static let displayScheme = "fixturedisplay"

    /// Item 3 has no display rendition: the "server has not cached it yet"
    /// state, which must keep showing the flat thumb.
    static let noDisplayIndex = 3

    static func displayURL(mediaKey: String) -> URL {
        URL(string: "\(displayScheme)://\(mediaKey)")!
    }

    /// 1800x2400 (3x the 600x800 thumb) black/white checkerboard. The thumb is
    /// a flat colour, so "the card is drawn from the display image" is a plain
    /// pixel fact: the card's centre has large luminance variance, a flat thumb
    /// has none. The 80px cells stay ~17pt wide after the card scales it down,
    /// so the pattern survives downscaling (a 1px pattern would average to
    /// grey and prove nothing).
    static func displayImage(for url: URL) -> UIImage {
        let size = CGSize(width: 1800, height: 2400)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1  // exactly 1800x2400 pixels regardless of device scale
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            UIColor.black.setFill()
            let cell: CGFloat = 80
            for row in 0..<Int(size.height / cell) {
                for col in 0..<Int(size.width / cell) where (row + col) % 2 == 0 {
                    ctx.fill(CGRect(x: CGFloat(col) * cell, y: CGFloat(row) * cell, width: cell, height: cell))
                }
            }
        }
    }

    /// Draws a labelled solid-color 600x800 card so each fixture is visually
    /// distinct and its number is readable in a screenshot.
    static func image(for url: URL) -> UIImage {
        let key = url.host ?? ""
        let index = Int(key.replacingOccurrences(of: "fixture", with: "")) ?? 0
        let size = CGSize(width: 600, height: 800)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let hue = CGFloat((index * 37) % 100) / 100
            UIColor(hue: hue, saturation: 0.45, brightness: 0.55, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let text = "\(index + 1)" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 220, weight: .bold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.85),
            ]
            let textSize = text.size(withAttributes: attrs)
            text.draw(at: CGPoint(x: (size.width - textSize.width) / 2, y: (size.height - textSize.height) / 2),
                      withAttributes: attrs)
        }
    }
}

/// In-memory RemoteAlbumClient. Mirrors the server contract: items ordered by
/// captureMs ascending, counts computed from decisions, `downloaded` always 0.
final class FixtureRemoteAlbumClient: RemoteAlbumClient {
    private let albumId: String
    private var decisions: [String: RemoteDecision] = [:]
    /// Saved trims, in memory like decisions, so a trim survives closing and reopening the deck.
    private var trims: [String: RemoteTrim] = [:]
    /// When set, the next postDecision throws it once. Lets a test (or manual
    /// run) exercise the error alert without a server.
    var nextDecisionError: Error?

    init(albumId: String) {
        self.albumId = albumId
    }

    private func items(videoURL: URL?) -> [RemoteAlbumItem] {
        (0..<RemoteAlbumFixtures.itemCount).map { i in
            let key = "fixture\(i)"
            // video-first mode: item 0 plays, item 1 is a video with no cached file.
            let isVideo = RemoteAlbumFixtures.videoFirst && i <= 1
            return RemoteAlbumItem(
                albumId: albumId, mediaKey: key,
                // One minute apart from a fixed base so the order is
                // deterministic regardless of when the test runs.
                captureMs: 1_700_000_000_000 + Int64(i) * 60_000,
                width: 600, height: 800, decision: decisions[key],
                thumbnailURL: RemoteAlbumFixtures.thumbnailURL(mediaKey: key),
                kind: isVideo ? .video : .photo,
                videoURL: i == 0 ? videoURL : nil,
                trim: trims[key],
                displayURL: i == RemoteAlbumFixtures.noDisplayIndex ? nil : RemoteAlbumFixtures.displayURL(mediaKey: key)
            )
        }
    }

    private func counts() -> RemoteAlbumCounts {
        let keep = decisions.values.filter { $0 == .keep }.count
        let skip = decisions.values.filter { $0 == .skip }.count
        let total = RemoteAlbumFixtures.itemCount
        return RemoteAlbumCounts(total: total, keep: keep, skip: skip, undecided: total - keep - skip, downloaded: 0)
    }

    private var fetchCount = 0

    func fetchAlbum(albumId: String) async throws -> RemoteAlbumSnapshot {
        fetchCount += 1
        if RemoteAlbumFixtures.holdFetchAfterFirst && fetchCount > 1 { try await Task.sleep(nanoseconds: 300_000_000_000) }
        var videoURL: URL?
        if RemoteAlbumFixtures.videoFirst { videoURL = try await RemoteAlbumFixtures.fixtureVideoURL() }
        return RemoteAlbumSnapshot(counts: counts(), items: items(videoURL: videoURL))
    }

    func postTrim(albumId: String, mediaKey: String, trim: RemoteTrim) async throws {
        trims[mediaKey] = trim
    }

    func postDecision(albumId: String, mediaKey: String, decision: RemoteDecision?) async throws -> RemoteAlbumCounts {
        if let error = nextDecisionError {
            nextDecisionError = nil
            throw error
        }
        decisions[mediaKey] = decision
        return counts()
    }
}
#endif
