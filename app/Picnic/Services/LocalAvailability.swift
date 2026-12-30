import Photos
import UIKit

/// Answers "can this deck card render at full quality with no network?" for
/// offline-only mode, and remembers the answers.
///
/// Why a probe at all: PhotoKit has no public "is this asset's original on
/// the device" flag. The only honest test is to ask for the exact derivative
/// the card will ask for, with the network switched off, and see whether it
/// comes back complete. The request shape (`.highQualityFormat`, `.exact`,
/// `ThumbnailLoader.screenPixelSize`, `.aspectFit`) deliberately matches
/// `DeckPrefetcher.start`, so the derivative probed here is the same one the
/// prefetcher downloads; a prefetch that finishes therefore really does turn
/// a probe from "no" to "yes".
///
/// Unprobed means unavailable. Offline-only mode must never show a card that
/// turns out blank, so the safe default for "don't know yet" is hidden. A probe answer is final for the deck's lifetime;
/// a negative one also removes an id that `seed` put in, and `markMissing`
/// removes one whose card then failed to load.
///
/// Results are cached for the deck's lifetime and never re-asked: a photo the
/// probe called missing but the card load later downloaded stays "missing"
/// until the deck is reopened. The prefetcher reports its own downloads via
/// `markAvailable`, which is the path that matters in practice.
@MainActor
final class LocalAvailability {
    /// Concurrent probes. Each is a local-store lookup plus a screen-size
    /// decode; 4 keeps the main-queue completion handlers from piling up.
    /// A guess, not a measurement.
    static let maxConcurrent = 4
    /// `onChange` fires after this many newly-available items during a probe
    /// pass, not once per item: every fire makes the deck rebuild its visible
    /// list (and re-cluster Compare groups over the whole month), which is far
    /// too much work to repeat per photo across a few thousand probes.
    static let flushEvery = 25

    /// The first hit of a pass flushes at once so a fresh deck fills in
    /// immediately instead of waiting for flushEvery finds; then every flushEvery.
    nonisolated static func shouldFlush(pending: Int, flushedFirst: Bool) -> Bool {
        !flushedFirst || pending >= flushEvery
    }

    private(set) var availableIDs: Set<String> = []
    private(set) var probedIDs: Set<String> = []
    /// Ids that came from `seed` (the grid's claim). Kept apart from
    /// availableIDs, which a negative probe shrinks, so the diagnostic report can
    /// split probe outcomes into "grid said yes" vs "grid never claimed it".
    private var seededIDs: Set<String> = []
    /// True while a `probe` pass is running, so the deck can say "checking"
    /// instead of "nothing downloaded" while the answer is still arriving.
    private(set) var isProbing = false
    /// Fired when the answers changed (or probing started/stopped). The deck
    /// view model re-derives its visible list from it.
    var onChange: (() -> Void)?

    func isAvailable(_ id: String) -> Bool { availableIDs.contains(id) }

    /// Starts from the ids the My Life grid counts, but shows at once only
    /// those whose copy is on disk now; the rest wait for the deck's own probe.
    /// Load-bearing: taking the grid's word for all of them put photos iOS had
    /// evicted into an offline-only deck, where the card then went to iCloud
    /// and sat on "Downloading" (phone, 2026-12-07 and 2026-12-27). Seeding
    /// nothing is no better: a month listed as offline opened on "No downloaded
    /// photos" (phone, 2026-12-06).
    func seed(_ ids: Set<String>) {
        seededIDs.formUnion(ids)
        availableIDs.formUnion(WarmThumbCache.existing(in: ids))
    }

    /// The card's own network-off load came back without a full image, so an
    /// earlier "yes" is out of date (evicted since). Hides it like a negative
    /// probe; a later finished download brings it back via `markAvailable`.
    func markMissing(_ id: String) {
        probedIDs.insert(id)
        if availableIDs.remove(id) != nil { onChange?() }
    }

    /// Records a positive answer without probing, e.g. a prefetch that just
    /// finished downloading the card's derivative.
    func markAvailable(_ id: String) {
        probedIDs.insert(id)
        if availableIDs.insert(id).inserted { onChange?() }
    }

    /// Probes `items` in month order starting at `startIndex` (wrapping), so
    /// the cards the user is about to swipe to are answered first. Skips ids
    /// already probed. Cancellable: a cancelled pass keeps what it learned.
    func probe(items: [DeckItem], startIndex: Int, reportMonthKey: String? = nil,
               deckContext: (@MainActor () -> ProbeDeckContext?)? = nil) async {
        guard !items.isEmpty else { return }
        let start = min(max(startIndex, 0), items.count - 1)
        // (index in month order, item). The index travels with the item so the
        // DEBUG partial simulation is stable regardless of where the pass starts.
        let indexed = Array(items.enumerated())
        let queue = (indexed[start...] + indexed[..<start]).filter { !probedIDs.contains($0.element.id) }
        guard !queue.isEmpty else { return }

        isProbing = true
        onChange?()
        var pendingFlush = 0
        var flushedFirst = false
        var tally = ProbeTally()
        defer {
            isProbing = false
            onChange?()
            // Diagnostic only (offline count mismatch, 2026-12): which probe
            // outcome removes the grid's seeded ids. Local months only.
            if let reportMonthKey, tally.total > 0 {
                OfflineProbeReport.send(monthKey: reportMonthKey, tally: tally, seededCount: seededIDs.count,
                                        queued: queue.count, cancelled: Task.isCancelled, done: tally.total, deck: deckContext?())
            }
        }
        await withTaskGroup(of: (String, ProbeResult).self) { group in
            var next = 0
            while next < min(Self.maxConcurrent, queue.count) {
                let (index, item) = queue[next]
                next += 1
                group.addTask { (item.id, await Self.probeResult(item, monthIndex: index)) }
            }
            while let (id, result) = await group.next() {
                let ok = result.reason.isAvailable
                tally.record(result, seeded: seededIDs.contains(id))
                // Incremental: a long pass on the phone never reached the end
                // send (app suspended first). Cumulative, server keeps the latest.
                if let reportMonthKey, tally.total == 20 || (tally.total > 20 && tally.total % 100 == 0) {
                    OfflineProbeReport.send(monthKey: reportMonthKey, tally: tally, seededCount: seededIDs.count,
                                            queued: queue.count, cancelled: false, done: tally.total, deck: deckContext?())
                }
                probedIDs.insert(id)
                // A negative answer also drops a SEEDED id: the grid's ids can
                // be stale (the OS reclaims WarmThumbCache, iOS offloads an
                // original), and keeping one put a card in a loaded-only deck
                // that then had to download.
                let changed = ok ? availableIDs.insert(id).inserted : availableIDs.remove(id) != nil
                if changed {
                    pendingFlush += 1
                    if Self.shouldFlush(pending: pendingFlush, flushedFirst: flushedFirst) { pendingFlush = 0; flushedFirst = true; onChange?() }
                }
                // A cancelled pass stops feeding the group; the few probes
                // already in flight finish and are recorded.
                if !Task.isCancelled, next < queue.count {
                    let (index, item) = queue[next]
                    next += 1
                    group.addTask { (item.id, await Self.probeResult(item, monthIndex: index)) }
                }
            }
        }
    }

    /// The probe for one item, as a Bool. Existing callers (grid scanner,
    /// keeper, tests) keep this API; it is derived from `probeResult`.
    /// `countWarm: false` asks the stricter "full-quality original is on the
    /// device" question, which the offline keeper needs (a WarmThumbCache copy
    /// is enough to show a card offline but is not what the keeper maintains).
    nonisolated static func probeOne(_ item: DeckItem, monthIndex: Int, countWarm: Bool = true) async -> Bool {
        await probeResult(item, monthIndex: monthIndex, countWarm: countWarm).reason.isAvailable
    }

    /// The probe for one item with the reason behind the answer. nonisolated so
    /// the task group runs the PhotoKit/disk calls off the main actor.
    /// Remote items, videos and DEBUG simulations have no PhotoKit image to
    /// explain, so they report just `.ok` / `.nilImage`.
    nonisolated static func probeResult(_ item: DeckItem, monthIndex: Int, countWarm: Bool = true) async -> ProbeResult {
        func plain(_ ok: Bool) -> ProbeResult { ProbeResult(reason: ok ? .ok : .nilImage, error: nil) }
        #if DEBUG
        if ThumbnailLoader.simulateUndownloaded { return plain(false) }
        if ThumbnailLoader.simulatePartiallyDownloaded { return plain(monthIndex % 2 == 0) }
        #endif
        switch item {
        case .remote(let remote):
            // A remote video is on the device once its whole file is in
            // RemoteVideoCache; with no server copy yet it never is.
            if remote.isVideo {
                guard let url = remote.videoURL else { return plain(false) }
                return plain(RemoteVideoCache.isCached(url))
            }
            guard let url = remote.displayURL else { return plain(false) }
            return plain(RemoteDisplayCache.isCached(url))
        case .local(let asset):
            if asset.mediaType == .video { return plain(await localVideoIsOnDevice(asset)) }
            // A photo whose screen-width copy sits in WarmThumbCache renders
            // offline: DeckView puts that copy up as the card's placeholder
            // and keeps it when the full image can't load. Without this the
            // phone's offline mode found only the photos PhotoKit itself held.
            if countWarm, WarmThumbCache.contains(asset.localIdentifier) { return ProbeResult(reason: .warm, error: nil) }
            return await localPhotoProbe(asset)
        }
    }

    /// Complete, non-degraded, not-in-cloud image with the network off. A
    /// degraded stand-in or an in-cloud flag means the full image would need
    /// iCloud, which is exactly what offline-only mode exists to exclude.
    private nonisolated static func localPhotoProbe(_ asset: PHAsset) async -> ProbeResult {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = false
            options.resizeMode = .exact
            // .highQualityFormat calls back once, but a defensive single-resume
            // guard is cheap and a double resume of a checked continuation crashes.
            var didResume = false
            PHImageManager.default().requestImage(
                for: asset, targetSize: ThumbnailLoader.screenPixelSize, contentMode: .aspectFit, options: options
            ) { image, info in
                guard !didResume else { return }
                didResume = true
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
                let inCloud = (info?[PHImageResultIsInCloudKey] as? Bool) == true
                let error = (info?[PHImageErrorKey] as? NSError).map { "\($0.domain) \($0.code): \($0.localizedDescription)" }
                continuation.resume(returning: ProbeResult(
                    reason: ProbeReason.classify(hasImage: image != nil, degraded: degraded, inCloud: inCloud), error: error))
            }
        }
    }

    /// A video is on the device iff PhotoKit hands back its AVAsset without
    /// network access.
    private nonisolated static func localVideoIsOnDevice(_ asset: PHAsset) async -> Bool {
        await withCheckedContinuation { continuation in
            let options = PHVideoRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = false
            var didResume = false
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                guard !didResume else { return }
                didResume = true
                continuation.resume(returning: avAsset != nil)
            }
        }
    }
}

/// Why a local-photo probe answered yes or no. Exists only so the on-phone
/// diagnostic can tell "image came back but flagged in-cloud" (probe too strict)
/// from "no image at all" (really not on the device).
enum ProbeReason: String, CaseIterable {
    case warm, ok, nilImage, degraded, inCloudWithImage, inCloudNoImage

    var isAvailable: Bool { self == .warm || self == .ok }

    /// Same precedence the old Bool had: available iff image && !degraded && !inCloud.
    nonisolated static func classify(hasImage: Bool, degraded: Bool, inCloud: Bool) -> ProbeReason {
        if inCloud { return hasImage ? .inCloudWithImage : .inCloudNoImage }
        if !hasImage { return .nilImage }
        return degraded ? .degraded : .ok
    }
}

struct ProbeResult: Sendable {
    let reason: ProbeReason
    /// PHImageErrorKey description, when PhotoKit gave one.
    let error: String?
}

/// Per-reason counts for one probe pass, split by whether the grid's seed
/// already claimed the id.
struct ProbeTally {
    private(set) var seeded: [String: Int] = [:]
    private(set) var unseeded: [String: Int] = [:]
    private(set) var sampleErrors: [String] = []
    static let maxSampleErrors = 5

    var total: Int { seeded.values.reduce(0, +) + unseeded.values.reduce(0, +) }

    mutating func record(_ result: ProbeResult, seeded isSeeded: Bool) {
        if isSeeded { seeded[result.reason.rawValue, default: 0] += 1 } else { unseeded[result.reason.rawValue, default: 0] += 1 }
        if let e = result.error, sampleErrors.count < Self.maxSampleErrors, !sampleErrors.contains(e) { sampleErrors.append(e) }
    }
}

/// Fire-and-forget POST of a probe pass summary to /diag/offline-probe, built
/// the same way as `HangRecorder.report()` (mirror queue host + MirrorToken).
enum OfflineProbeReport {
    private struct Body: Encodable, Sendable {
        let monthKey: String
        let timestamp: String
        let total: Int
        let queued: Int
        let done: Int
        let deck: ProbeDeckContext?
        let cancelled: Bool
        let seededCount: Int
        let seeded: [String: Int]
        let unseeded: [String: Int]
        let warmThumbFiles: Int
        let warmThumbBytes: Int
        let sampleErrors: [String]
    }

    @MainActor
    static func send(monthKey: String, tally: ProbeTally, seededCount: Int, queued: Int, cancelled: Bool, done: Int, deck: ProbeDeckContext?) {
        let warm = WarmThumbCache.stats()
        let body = Body(
            monthKey: monthKey, timestamp: ISO8601DateFormatter().string(from: Date()), total: tally.total,
            queued: queued, done: done, deck: deck, cancelled: cancelled, seededCount: seededCount, seeded: tally.seeded,
            unseeded: tally.unseeded, warmThumbFiles: warm.files, warmThumbBytes: warm.bytes,
            sampleErrors: tally.sampleErrors)
        post(path: "diag/offline-probe", body: body)
    }

    private struct KeeperBody: Encodable, Sendable {
        let timestamp: String
        let requests: Int
        let counts: [String: Int]
        let inCloudCount: Int
        let sampleErrors: [String]
        let minMs: Double?
        let medianMs: Double?
        let maxMs: Double?
        let batches: Int
        let availableReached: Int
        let cancelled: Bool
        let batch: KeeperBatchInfo?
        let storeCount: Int
        let warmThumbFiles: Int
        let warmThumbBytes: Int
    }

    /// Keeper pass summary (OfflineKeeper.run): after every batch and at pass
    /// end including cancel (the end alone never arrived from the phone).
    @MainActor
    static func sendKeeper(_ t: KeeperTally, availableReached: Int, batch: KeeperBatchInfo?, storeCount: Int) {
        let warm = WarmThumbCache.stats()
        post(path: "diag/offline-keeper", body: KeeperBody(
            timestamp: ISO8601DateFormatter().string(from: Date()), requests: t.requests, counts: t.counts,
            inCloudCount: t.inCloudCount, sampleErrors: t.sampleErrors, minMs: t.minMs, medianMs: t.medianMs,
            maxMs: t.maxMs, batches: t.batches, availableReached: availableReached, cancelled: t.cancelled,
            batch: batch, storeCount: storeCount, warmThumbFiles: warm.files, warmThumbBytes: warm.bytes))
    }

    private static func post<B: Encodable & Sendable>(path: String, body: B) {
        Task.detached {
            var request = URLRequest(url: Config.mirrorQueueURL.deletingLastPathComponent().appendingPathComponent(path))
            request.httpMethod = "POST"
            request.timeoutInterval = Config.requestTimeout
            request.setValue("Bearer \(MirrorToken.value)", forHTTPHeaderField: "Authorization")
            ServerHeaders.apply(to: &request)
            do {
                request.httpBody = try JSONEncoder().encode(body)
                _ = try await URLSession.shared.data(for: request)
            } catch {
                NSLog("\(path) report failed: \(error)")
            }
        }
    }
}

/// The deck's filter state and what is in it, attached to each probe report to
/// explain a deck counter that disagrees with the probe's available count
/// (14 shown vs ~187 available, phone 2026-12-12).
struct ProbeDeckContext: Encodable, Sendable {
    let orderedCount: Int
    let visibleCount: Int
    let currentIndex: Int
    let hideSorted: Bool
    let hideScreenshots: Bool
    let offlineOnly: Bool
    let loadedOnly: Bool
    /// Counts among AVAILABLE items only.
    let availableUnsorted: Int
    let availableSorted: Int
    let availableScreenshots: Int
    let availableVideos: Int
    let availableUnsortedNonScreenshot: Int
}
