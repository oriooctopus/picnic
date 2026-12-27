import Foundation
import Photos
import UIKit

/// Keeps a floor of unsorted photos at full quality on the phone, so offline
/// mode always has something to sort.
///
/// Why: full-quality iCloud downloads used to happen only while a deck was
/// open (`DeckPrefetcher`), so on the phone offline mode settled at 152 photos,
/// all from the one month being sorted. This walks the months newest-first,
/// counts a photo that has our own copy on disk (`WarmThumbCache`), probes the
/// others with a network-off request, and downloads the missing ones, until
/// `targetCount` are on the device or the library runs out. Downloads are saved
/// as our own copy, and the pass then renders one for the photos that were
/// already local, so all 300 survive PhotoKit evicting its originals. The saved
/// id list is deliberately NOT trusted: it kept counting evicted photos, so the
/// keeper reported 300 with only 150 really usable (phone, 2026-12-27).
///
/// Foreground starts only (`setActive`), 2 requests at a time so it doesn't
/// fight an open deck's prefetcher, restarted whenever the months change (a
/// sort moves photos out of the unsorted pool). Leaving the foreground does not
/// cut a pass off: `beginGracePeriod` asks iOS for its ~30 s of background
/// time, and `OfflineKeeperBackground`'s BGProcessingTask refills later via
/// `runInBackground`. A photo with a copy is never probed again, so restarts
/// and relaunches stay cheap.
@MainActor
final class OfflineKeeper: ObservableObject {
    /// The user's ask, verbatim: "we should always have at least 300 full
    /// quality photos."
    static let targetCount = 300
    /// Requests at once. 2 so the open deck's own loads and prefetch (4) keep
    /// the bandwidth. A guess, not a measurement.
    static let maxConcurrent = 2
    /// Photos probed per round. A round probes, then downloads just enough of
    /// the missing ones to reach the target, so a library with 20k unsorted
    /// photos is never probed past the point where 300 are secured.
    static let batchSize = 50
    /// Of the secured photos, how many (newest-first) get their own copy in
    /// `WarmThumbCache`: all of them. It was 150, and the other half depended on
    /// PhotoKit keeping its downloads, which it does not. ~300-500 KB each
    /// (estimate, see WarmThumbCache), so ~60 MB more than before.
    /// Each pass tops it back up: sorted photos drop out of `candidates` (and
    /// DeckView purges their files after a day), so the next ones move in.
    static let warmCount = targetCount

    /// Unsorted full-quality photos secured so far in the current pass.
    @Published private(set) var availableCount = 0

    private var isActive = true
    private var task: Task<Void, Never>?
    private let store: OnDeviceStore
    private var graceTask: UIBackgroundTaskIdentifier = .invalid

    /// The two PhotoKit calls a pass makes, injectable because a unit test has
    /// no iCloud library.
    typealias Probe = @Sendable (PHAsset) async -> Bool
    typealias Download = @Sendable (PHAsset, KeeperDownloadLog) async -> Bool
    private let probe: Probe
    private let download: Download

    init(store: OnDeviceStore,
         probe: @escaping Probe = { await LocalAvailability.probeOne(.local($0), monthIndex: 0, countWarm: false) },
         download: @escaping Download = { await OfflineKeeper.download($0, log: $1) }) {
        self.store = store
        self.probe = probe
        self.download = download
    }

    /// Of `ordered` (newest-first candidates probed so far), which ids to
    /// download so that `target` of them are available: the first unavailable
    /// ones, as many as the shortfall. Pure, so it is unit-tested.
    nonisolated static func idsToDownload(ordered: [String], available: Set<String>, target: Int) -> [String] {
        let have = ordered.filter { available.contains($0) }.count
        let need = max(0, target - have)
        return Array(ordered.filter { !available.contains($0) }.prefix(need))
    }

    /// Which ids to pre-render: the first `limit` of `ordered` that are on the
    /// device. Pure, so it is unit-tested.
    nonisolated static func idsToWarm(ordered: [String], available: Set<String>, limit: Int) -> [String] {
        Array(ordered.filter { available.contains($0) }.prefix(limit))
    }

    func setActive(_ active: Bool) {
        isActive = active
    }

    /// Called as the app enters the background: lets an in-flight pass keep
    /// going for iOS's grace period instead of being cut instantly. The
    /// expiration handler cancels the pass; either way the grace is returned.
    func beginGracePeriod() {
        guard let pass = task, graceTask == .invalid else { return }
        graceTask = UIApplication.shared.beginBackgroundTask(withName: "offlineKeeper") { [weak self] in
            Task { @MainActor in self?.stop(); self?.endGracePeriod() }
        }
        Task { await pass.value; endGracePeriod() }
    }

    private func endGracePeriod() {
        guard graceTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(graceTask)
        graceTask = .invalid
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// Restarts the pass. Does nothing while backgrounded, with no months yet,
    /// or under a DEBUG simulation flag (real downloads would "repair" the
    /// simulated-missing photos, same reason DeckPrefetcher stands down).
    func start(months: [MonthBucket], isMonthSorted: (String) -> Bool, isUnsorted: (PHAsset) -> Bool,
               onAvailable: @escaping ([String]) -> Void) {
        task?.cancel()
        task = nil
        guard isActive, !months.isEmpty else { return }
        #if DEBUG
        if ThumbnailLoader.simulatedUpdates() != nil || ThumbnailLoader.simulatePartiallyDownloaded { return }
        // Slow-probe UI tests capture the grid's sweep, which skips photos with a
        // copy; the keeper would copy the whole seeded library before they look.
        if ThumbnailLoader.simulateSlowProbe { return }
        #endif
        HangRecorder.shared.mark("keeper.start")
        let candidates = Self.candidates(months: months, isMonthSorted: isMonthSorted, isUnsorted: isUnsorted)
        HangRecorder.shared.mark("keeper.candidates \(candidates.count)")
        task = Task { await run(candidates: candidates, onAvailable: onAvailable) }
    }

    /// The BGProcessingTask's pass: same as `start` but allowed while the app
    /// is backgrounded, and awaited so the caller can complete the task. False
    /// if `stop()` (the task's expiration) cut it short.
    func runInBackground(months: [MonthBucket], isMonthSorted: (String) -> Bool, isUnsorted: (PHAsset) -> Bool,
                         onAvailable: @escaping ([String]) -> Void) async -> Bool {
        task?.cancel()
        let candidates = Self.candidates(months: months, isMonthSorted: isMonthSorted, isUnsorted: isUnsorted)
        let pass = Task { await run(candidates: candidates, onAvailable: onAvailable) }
        task = pass
        await pass.value
        return !pass.isCancelled
    }

    private static func candidates(months: [MonthBucket], isMonthSorted: (String) -> Bool, isUnsorted: (PHAsset) -> Bool) -> [PHAsset] {
        months.filter { !isMonthSorted($0.key) }.flatMap { month in
            month.assets.filter { $0.mediaType != .video && isUnsorted($0) }
        }
    }

    private func run(candidates: [PHAsset], onAvailable: ([String]) -> Void) async {
        var ordered: [String] = []
        var available: Set<String> = []
        var failed: Set<String> = []
        var index = 0
        // Diagnostic only (keeper downloads all failing in ~50 ms on the phone,
        // 2026-12-12): per-request failure reasons, reported once per pass.
        let log = KeeperDownloadLog()
        var passTally = KeeperTally()
        var lastBatch: KeeperBatchInfo?
        defer {
            passTally.cancelled = Task.isCancelled
            OfflineProbeReport.sendKeeper(passTally, availableReached: available.count, batch: lastBatch, storeCount: store.ids.count)
        }
        while !Task.isCancelled, available.count < Self.targetCount, index < candidates.count {
            let batch = Array(candidates[index..<min(index + Self.batchSize, candidates.count)])
            index += batch.count
            HangRecorder.shared.mark("keeper.batch \(index)")
            let knownBefore = WarmThumbCache.existing(in: batch.map(\.localIdentifier))
            let unknown = batch.filter { !knownBefore.contains($0.localIdentifier) }
            let probedOK = await Self.succeeded(in: unknown, work: probe)
            for asset in batch {
                let id = asset.localIdentifier
                ordered.append(id)
                if knownBefore.contains(id) || probedOK.contains(id) { available.insert(id) }
            }
            HangRecorder.shared.mark("keeper.probed \(probedOK.count)")
            store.add(probedOK.union(knownBefore))
            HangRecorder.shared.mark("keeper.stored")

            let wanted = Set(Self.idsToDownload(ordered: ordered.filter { !failed.contains($0) },
                                                available: available, target: Self.targetCount))
            // Nearly full phone: no iCloud downloads (nor warm copies) this pass.
            if !wanted.isEmpty, FreeSpace.isLow(free: FreeSpace.bytes()) { return }
            // No connection: every download would fail and the pass would go on
            // to probe the entire library, again on each sort. Stop looking for
            // more, but still save copies of what was found.
            if !wanted.isEmpty, !Connectivity.shared.isOnline {
                availableCount = available.count
                break
            }
            let toDownload = batch.filter { wanted.contains($0.localIdentifier) }
            let downloaded = await Self.succeeded(in: toDownload) { [download] in await download($0, log) }
            var batchTally = KeeperTally()
            for o in log.drain() { batchTally.record(o) }
            if batchTally.requests > 0 { HangRecorder.shared.mark("keeper.dl \(batchTally.compact)") }
            passTally.merge(batchTally)
            passTally.batches += 1
            failed.formUnion(wanted.subtracting(downloaded))
            available.formUnion(downloaded)
            store.add(downloaded)
            HangRecorder.shared.mark("keeper.downloaded \(downloaded.count)")
            availableCount = available.count
            lastBatch = KeeperBatchInfo(
                index: passTally.batches, unknown: unknown.count, probedOK: probedOK.count,
                knownBeforeHit: batch.count - unknown.count, wanted: wanted.count, toDownload: toDownload.count,
                available: available.count)
            OfflineProbeReport.sendKeeper(passTally, availableReached: available.count,
                                          batch: lastBatch, storeCount: store.ids.count)
            if !downloaded.isEmpty { onAvailable(Array(downloaded)) }
        }
        // After the floor is secured, so the downloads that make photos usable
        // offline come first. Only on-device photos are warmed, so this never
        // starts a fresh iCloud fetch; warmCache skips ids already on disk, so
        // a restarted pass (every sort restarts it) only renders the newcomers.
        guard !Task.isCancelled else { return }
        let warmIDs = Set(Self.idsToWarm(ordered: ordered, available: available, limit: Self.warmCount))
        HangRecorder.shared.mark("keeper.warm.start")
        await ThumbnailLoader.warmCache(for: candidates.filter { warmIDs.contains($0.localIdentifier) })
        HangRecorder.shared.mark("keeper.warm.end")
    }

    /// Ids in `assets` for which `work` returned true, run `maxConcurrent` at a
    /// time. A cancelled pass stops feeding the group; requests in flight finish.
    private nonisolated static func succeeded(in assets: [PHAsset], work: @escaping @Sendable (PHAsset) async -> Bool) async -> Set<String> {
        var ok: Set<String> = []
        await withTaskGroup(of: (String, Bool).self) { group in
            var next = 0
            while next < min(Self.maxConcurrent, assets.count) {
                let asset = assets[next]
                next += 1
                group.addTask { (asset.localIdentifier, await work(asset)) }
            }
            while let (id, good) = await group.next() {
                if good { ok.insert(id) }
                if !Task.isCancelled, next < assets.count {
                    let asset = assets[next]
                    next += 1
                    group.addTask { (asset.localIdentifier, await work(asset)) }
                }
            }
        }
        return ok
    }

    /// Downloads the screen-size image, exactly the request
    /// `DeckPrefetcher.start` makes, and saves it as our own copy. True only
    /// once a complete image is on disk.
    private nonisolated static func download(_ asset: PHAsset, log: KeeperDownloadLog) async -> Bool {
        let started = DispatchTime.now().uptimeNanoseconds
        let image: UIImage? = await withCheckedContinuation { continuation in
            var didResume = false
            PHImageManager.default().requestImage(
                for: asset, targetSize: ThumbnailLoader.screenPixelSize, contentMode: .aspectFit,
                options: DeckPrefetcher.screenDownloadOptions()
            ) { image, info in
                guard !didResume else { return }
                didResume = true
                let ok = DeckPrefetcher.isCompleteScreenImage(image, info)
                let error = (info?[PHImageErrorKey] as? NSError).map { "\($0.domain) \($0.code): \($0.localizedDescription)" }
                log.add(DownloadOutcome(
                    kind: DownloadOutcome.classify(hasImage: image != nil,
                                                   degraded: (info?[PHImageResultIsDegradedKey] as? Bool) == true,
                                                   cancelled: (info?[PHImageCancelledKey] as? Bool) == true),
                    inCloud: (info?[PHImageResultIsInCloudKey] as? Bool) == true,
                    error: error,
                    elapsedMs: Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000))
                continuation.resume(returning: ok ? image : nil)
            }
        }
        guard let image else { return false }
        return await DeckPrefetcher.keepCopy(image, for: asset.localIdentifier)
    }
}

/// Bytes the offline photos take: the available unsorted photos' original
/// sizes (PHAssetResource metadata) plus `WarmThumbCache`. Computed on a GCD
/// queue like `OfflineDownloader.loadSizes`, since the reads block and starve
/// the cooperative pool. `bytes` stays nil until the first answer; the UI shows
/// the photo count meanwhile, with a spinner where the size goes.
@MainActor
final class OfflineStorageMeter: ObservableObject {
    @Published private(set) var bytes: Int64?
    private var sizes: [String: Int64] = [:]
    private var generation = 0
    /// Generation of the answer currently in `bytes`.
    private var publishedGeneration = 0

    /// Reads (per-photo sizes for the ids not yet sized, warm-cache total).
    /// Blocking; injectable for tests.
    typealias Load = @Sendable ([String]) -> ([String: Int64], Int)
    private let load: Load

    init(load: @escaping Load = { (OfflineDownloader.fileSizes($0), WarmThumbCache.totalBytes()) }) {
        self.load = load
    }

    /// Starts a size read for `ids`. Load-bearing: a finished read publishes
    /// whenever it is newer than what is shown, NOT only when it is the newest
    /// read started. The scan grows the id list every 25 positives, faster than
    /// a read over a few thousand photos finishes, so "newest only" discarded
    /// every answer and the line sat on "Checking" for the whole scan (phone,
    /// 2026-12-05, with hundreds of photos already counted in the grid).
    func update(ids: [String]) {
        generation += 1
        let myGeneration = generation
        let missing = ids.filter { sizes[$0] == nil }
        let load = load
        Task {
            let (loaded, warm) = await withCheckedContinuation { (cont: CheckedContinuation<([String: Int64], Int), Never>) in
                DispatchQueue.global(qos: .utility).async { cont.resume(returning: load(missing)) }
            }
            sizes.merge(loaded) { _, new in new }
            // An older read finishing after a newer one has published must not
            // overwrite it with a stale total.
            guard myGeneration > publishedGeneration else { return }
            publishedGeneration = myGeneration
            bytes = ids.reduce(Int64(0)) { $0 + (sizes[$1] ?? 0) } + Int64(warm)
        }
    }
}

/// One keeper download request's outcome, for the diagnostic report only.
struct DownloadOutcome: Sendable {
    enum Kind: String { case ok, nilImage, degraded, cancelled }
    let kind: Kind
    let inCloud: Bool
    let error: String?
    let elapsedMs: Double

    /// Precedence cancelled > nil > degraded; `ok` matches isCompleteScreenImage.
    nonisolated static func classify(hasImage: Bool, degraded: Bool, cancelled: Bool) -> Kind {
        if cancelled { return .cancelled }
        if !hasImage { return .nilImage }
        return degraded ? .degraded : .ok
    }
}

/// Collects outcomes from the concurrent download callbacks.
final class KeeperDownloadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [DownloadOutcome] = []
    func add(_ o: DownloadOutcome) { lock.lock(); outcomes.append(o); lock.unlock() }
    func drain() -> [DownloadOutcome] { lock.lock(); defer { lock.unlock() }; let o = outcomes; outcomes = []; return o }
}

struct KeeperTally {
    private(set) var counts: [String: Int] = [:]
    private(set) var inCloudCount = 0
    private(set) var sampleErrors: [String] = []
    private(set) var elapsedMs: [Double] = []
    var batches = 0
    var cancelled = false
    static let maxSampleErrors = 5

    var requests: Int { counts.values.reduce(0, +) }
    var minMs: Double? { elapsedMs.min() }
    var maxMs: Double? { elapsedMs.max() }
    var medianMs: Double? { elapsedMs.isEmpty ? nil : elapsedMs.sorted()[elapsedMs.count / 2] }

    mutating func record(_ o: DownloadOutcome) {
        counts[o.kind.rawValue, default: 0] += 1
        if o.inCloud { inCloudCount += 1 }
        if let e = o.error, sampleErrors.count < Self.maxSampleErrors, !sampleErrors.contains(e) { sampleErrors.append(e) }
        elapsedMs.append(o.elapsedMs)
    }

    mutating func merge(_ other: KeeperTally) {
        for (k, v) in other.counts { counts[k, default: 0] += v }
        inCloudCount += other.inCloudCount
        for e in other.sampleErrors where sampleErrors.count < Self.maxSampleErrors && !sampleErrors.contains(e) { sampleErrors.append(e) }
        elapsedMs += other.elapsedMs
    }

    /// HangRecorder mark text, e.g. `ok=0 nil=50 cancelled=0 degraded=0 cloud=0 err=NSCocoaErrorDomain 3: ...`.
    var compact: String {
        let c = { (k: DownloadOutcome.Kind) in counts[k.rawValue, default: 0] }
        return "ok=\(c(.ok)) nil=\(c(.nilImage)) cancelled=\(c(.cancelled)) degraded=\(c(.degraded)) cloud=\(inCloudCount) err=\(sampleErrors.first ?? "-")"
    }
}

/// What one keeper batch saw, for the diagnostic report.
struct KeeperBatchInfo: Encodable, Sendable {
    let index: Int
    let unknown: Int
    let probedOK: Int
    let knownBeforeHit: Int
    let wanted: Int
    let toDownload: Int
    let available: Int
}
