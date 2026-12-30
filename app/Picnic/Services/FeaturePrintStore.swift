import CryptoKit
import Foundation
import Photos
import UIKit
import Vision

/// Vision feature prints for Compare grouping (user, 2026-12-11: group by how
/// similar neighbouring photos look, not by 10s gaps). One print per photo,
/// computed from a small LOCAL thumbnail (never a download: every iCloud photo
/// has one on the phone), cached in memory and on disk so a month is only ever
/// analysed once.
final class FeaturePrintStore: @unchecked Sendable {
    static let shared = FeaturePrintStore()

    /// Feature prints of different revisions cannot be compared, so the
    /// revision is pinned and is part of the cache directory name.
    private static let revision = VNGenerateImageFeaturePrintRequestRevision2
    private static let maxConcurrent = 3
    private static let thumbSize = CGSize(width: 360, height: 360)

    private let lock = NSLock()
    private var memory: [String: VNFeaturePrintObservation] = [:]
    private let directory: URL

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        directory = caches.appendingPathComponent("FeaturePrints-r\(Self.revision)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Distance between two photos' prints, only if BOTH are already in memory.
    /// Synchronous so the deck can cluster on the main thread without waiting.
    func cachedDistance(_ a: String, _ b: String) -> Float? {
        lock.lock()
        let pa = memory[a], pb = memory[b]
        lock.unlock()
        guard let pa, let pb else { return nil }
        var d: Float = 0
        guard (try? pa.computeDistance(&d, to: pb)) != nil else { return nil }
        return d
    }

    /// Makes sure every asset has a print in memory (disk first, else computed
    /// from a local thumbnail), at most `maxConcurrent` at a time, in the given
    /// order. `onProgress` fires after each asset finishes. Returns early on
    /// cancellation. Assets with no local thumbnail simply get no print.
    func prepare(_ assets: [PHAsset], onProgress: @escaping @Sendable () -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            var next = 0
            var inFlight = 0
            while next < assets.count || inFlight > 0 {
                if next < assets.count, inFlight < Self.maxConcurrent, !Task.isCancelled {
                    let asset = assets[next]
                    next += 1
                    inFlight += 1
                    group.addTask { [self] in
                        await ensurePrint(for: asset)
                        onProgress()
                    }
                } else {
                    // Full, or cancelled: drain what is running, start nothing new.
                    await group.next()
                    inFlight -= 1
                    if Task.isCancelled { next = assets.count }
                }
            }
        }
    }

    private func ensurePrint(for asset: PHAsset) async {
        let id = asset.localIdentifier
        lock.lock()
        let known = memory[id] != nil
        lock.unlock()
        if known || Task.isCancelled { return }

        let file = directory.appendingPathComponent(Self.hashedKey(for: id))
        if let data = try? Data(contentsOf: file),
           let print = try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: data) {
            store(print, for: id)
            return
        }
        guard let image = await ThumbnailLoader.localThumbnail(for: asset, targetSize: Self.thumbSize),
              let cgImage = image.cgImage else { return }
        let computed: VNFeaturePrintObservation? = await Task.detached(priority: .utility) {
            let request = VNGenerateImageFeaturePrintRequest()
            request.revision = Self.revision
            try? VNImageRequestHandler(cgImage: cgImage).perform([request])
            return request.results?.first as? VNFeaturePrintObservation
        }.value
        guard let computed else { return }
        store(computed, for: id)
        if let data = try? NSKeyedArchiver.archivedData(withRootObject: computed, requiringSecureCoding: true) {
            try? data.write(to: file, options: .atomic)
        }
    }

    private func store(_ print: VNFeaturePrintObservation, for id: String) {
        lock.lock()
        memory[id] = print
        lock.unlock()
    }

    /// localIdentifiers contain "/" so they can't be file names as-is; the same
    /// hash is the photo key in the similarity upload.
    static func hashedKey(for id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Fire-and-forget upload of a month's photos (small local thumbnails, keyed by
/// a hash of the localIdentifier) and adjacent-pair feature-print distances to
/// /similarity/upload, where Oliver labels pairs same/different so
/// `GroupingService.similarityThreshold` can be calibrated against ground truth.
enum CompareDistanceReport {
    private struct Photo: Encodable {
        let key: String
        let date: String
        let thumb: String
    }

    private struct Pair: Encodable {
        let a: String
        let b: String
        let gapSeconds: Int
        let distance: Float
    }

    private struct Body: Encodable {
        let month: String
        let photos: [Photo]
        let pairs: [Pair]
    }

    private static let thumbSize = CGSize(width: 320, height: 320)

    /// Pairs sent per month this launch: a later pass that has scored more
    /// of the month re-sends (the server keeps the latest upload, and labels
    /// live in their own file keyed by photo pair, so nothing is lost).
    @MainActor private static var sentPairCount: [String: Int] = [:]

    /// Uploads the month's thumbnails and every scored adjacent pair to the
    /// mirror server's similarity reviewer, if more pairs are scored than the
    /// last upload had. Pairs are cheap to compute here (cached distances
    /// only); the thumbnail encode + POST run detached.
    @MainActor
    static func sendIfGrown(monthKey: String, assets: [PHAsset]) {
        let dated = assets.compactMap { a in a.creationDate.map { (asset: a, date: $0) } }
            .sorted { $0.date < $1.date }
        var pairs: [Pair] = []
        for (prev, cur) in zip(dated, dated.dropFirst()) {
            let gap = cur.date.timeIntervalSince(prev.date)
            let aID = prev.asset.localIdentifier, bID = cur.asset.localIdentifier
            guard gap <= GroupingService.maxGapSeconds, Calendar.current.isDate(prev.date, inSameDayAs: cur.date),
                  let d = FeaturePrintStore.shared.cachedDistance(aID, bID) else { continue }
            pairs.append(Pair(a: FeaturePrintStore.hashedKey(for: aID), b: FeaturePrintStore.hashedKey(for: bID),
                              gapSeconds: Int(gap), distance: d))
        }
        guard pairs.count > (sentPairCount[monthKey] ?? 0) else { return }
        sentPairCount[monthKey] = pairs.count
        let finalPairs = pairs
        Task.detached {
            let iso = ISO8601DateFormatter()
            var photos: [Photo] = []
            for item in dated {
                guard let image = await ThumbnailLoader.localThumbnail(for: item.asset, targetSize: thumbSize),
                      let jpeg = image.jpegData(compressionQuality: 0.6) else { continue }
                photos.append(Photo(key: FeaturePrintStore.hashedKey(for: item.asset.localIdentifier),
                                    date: iso.string(from: item.date),
                                    thumb: jpeg.base64EncodedString()))
            }
            var request = URLRequest(url: Config.mirrorQueueURL.deletingLastPathComponent().appendingPathComponent("similarity/upload"))
            request.httpMethod = "POST"
            request.timeoutInterval = 60
            request.setValue("Bearer \(MirrorToken.value)", forHTTPHeaderField: "Authorization")
            ServerHeaders.apply(to: &request)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            do {
                request.httpBody = try JSONEncoder().encode(Body(month: monthKey, photos: photos, pairs: finalPairs))
                let (_, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                // A non-2xx used to count as sent. Forget the count so the next pass retries.
                if !(200..<300).contains(status) {
                    NSLog("similarity upload HTTP \(status)")
                    await MainActor.run { sentPairCount[monthKey] = nil }
                }
            } catch {
                NSLog("similarity upload failed: \(error)")
                await MainActor.run { sentPairCount[monthKey] = nil }
            }
        }
    }
}
