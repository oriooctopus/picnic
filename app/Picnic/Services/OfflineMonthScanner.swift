import Foundation
import Photos

/// Finds which unsorted photos are really on this phone, month by month, for
/// the My Life grid in offline mode.
///
/// Why this exists: the grid first counted only `OfflineDownloader.completed`,
/// i.e. photos fetched through the Download screen. Photos that were already
/// on the phone (recent shots, anything iCloud has not offloaded) and photos
/// the deck's prefetcher pulled down never appear in that list, so on the
/// phone offline mode said "Nothing downloaded" for a library that was largely
/// on the device. This runs the same network-off probe the deck's offline-only
/// filter uses (`LocalAvailability.probeOne`), so the grid and the deck agree
/// on what counts as offline.
///
/// Cost: one network-off screen-size request per unsorted photo, 4 at a time,
/// newest month first so the months at the top of the grid fill in first.
/// Positives AND negatives persist in `OnDeviceStore`: a launch seeds
/// `availableIDs` from it so the count shows at once, and trusts the saved
/// negatives, so a relaunch probes only photos never probed before ("unknown")
/// rather than every negative again. Stored positives are re-verified quietly
/// AFTER the unknowns (dropping any iOS has since offloaded); that re-verify
/// is not part of `progress` and does not keep `isScanning` on, so the UI
/// reads "done" as soon as the unknowns are answered.
@MainActor
final class OfflineMonthScanner: ObservableObject {
    /// Probes at once. Matches `LocalAvailability.maxConcurrent`.
    static let maxConcurrent = 4
    /// Publish after this many new positives, not per item, so the grid is not
    /// re-filtered a few thousand times during one pass. Matches
    /// `LocalAvailability.flushEvery`.
    static let flushEvery = 25

    @Published private(set) var availableIDs: Set<String> = []
    /// Starts true: until the first pass has run, "nothing found" is unknown,
    /// not empty. Starting false showed "Nothing downloaded" on the phone for
    /// the moment between launch and the first scan (buckets not loaded yet).
    @Published private(set) var isScanning = true
    /// True while the storage line should read "Checking": a scan is running
    /// and there is no stored or found count to show yet. Seeded counts are a
    /// real (if slightly stale) answer, so they never wait on the scan.
    @Published private(set) var showsChecking: Bool
    /// Unknown-photo sweep progress (probed so far / to probe), nil when not
    /// sweeping unknowns. Re-verifying stored positives is never counted.
    /// Published every `flushEvery` probes, not per probe.
    @Published private(set) var progress: (done: Int, total: Int)?
    /// Bumped per `scan`, so a cancelled pass finishing late can't clear
    /// `isScanning` while its replacement is still running.
    private var generation = 0
    private var probedIDs: Set<String> = []
    private var pendingAvailable: Set<String> = []
    private var pendingNegative: Set<String> = []
    private var task: Task<Void, Never>?
    /// Called with photos a probe found NOT on the phone. AppState routes it
    /// to `OfflineDownloader.forget`, so an evicted download stops counting.
    var onMissing: (([String]) -> Void)?

    /// The probe. Injectable for tests.
    typealias Probe = @Sendable (PHAsset, Int) async -> Bool
    private let probe: Probe

    nonisolated static let defaultProbe: Probe = { asset, index in
        #if DEBUG
        if ThumbnailLoader.simulateSlowProbe { try? await Task.sleep(nanoseconds: 400_000_000) }
        #endif
        return await LocalAvailability.probeOne(.local(asset), monthIndex: index)
    }
    private let store: OnDeviceStore

    init(store: OnDeviceStore,
         probe: @escaping Probe = OfflineMonthScanner.defaultProbe) {
        self.store = store
        self.probe = probe
        availableIDs = store.ids
        showsChecking = store.ids.isEmpty
    }

    /// Restarts the pass over `months` (newest first, as the grid lists them),
    /// skipping manually sorted months, sorted items and anything already
    /// probed. Cancels a pass already running; what it learned is kept.
    /// `recheck`: ids some other record claims are on the phone (the
    /// downloader's `completed`). Any of them not already a known positive
    /// is probed again even if stored as a negative, so a stale claim is
    /// settled one way or the other instead of lingering.
    func scan(months: [MonthBucket], recheck: Set<String> = [],
              isMonthSorted: @escaping (String) -> Bool, isUnsorted: @escaping (PHAsset) -> Bool) {
        HangRecorder.shared.mark("offlineScanner.scan")
        task?.cancel()
        // Months not loaded yet (PhotoKit still answering): stay "checking";
        // the grid calls scan again when the buckets arrive.
        guard !months.isEmpty else { return }
        isScanning = true
        showsChecking = availableIDs.isEmpty
        // Bumped here, synchronously, not inside the task: otherwise the old
        // pass could finish between this call and the new task starting, still
        // match the generation, and clear isScanning mid-scan.
        generation += 1
        let myGeneration = generation
        let unsettled = recheck.subtracting(availableIDs)
        probedIDs.subtract(unsettled)
        store.removeNegatives(unsettled)
        task = Task { await run(months: months, generation: myGeneration, isMonthSorted: isMonthSorted, isUnsorted: isUnsorted) }
    }

    /// Records photos another service (the offline keeper) just downloaded, so
    /// the grid shows them without re-probing: probed ids are never re-asked.
    /// `store.add` also drops them from the stored negatives; the pending
    /// negatives are cleared here too, or a flush would re-save a stale one.
    func markAvailable(_ ids: [String]) {
        HangRecorder.shared.mark("scanner.markAvailable \(ids.count)")
        probedIDs.formUnion(ids)
        pendingNegative.subtract(ids)
        availableIDs.formUnion(ids)
        store.add(ids)
    }

    /// Resolves when the current pass, including the quiet re-verify of stored
    /// positives that runs after `isScanning` turns false, has finished.
    func waitForCompletion() async { await task?.value }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// One pass; `myGeneration` is the `scan` call that started it.
    private func run(months: [MonthBucket], generation myGeneration: Int,
                     isMonthSorted: (String) -> Bool, isUnsorted: (PHAsset) -> Bool) async {
        defer {
            finishUnknownPhase(generation: myGeneration)
        }
        // (asset, index in its month): the index only feeds the DEBUG
        // partially-downloaded simulation, which keys off month position.
        let candidates: [(PHAsset, Int)] = months.filter { !isMonthSorted($0.key) }.flatMap { month in
            month.assets.enumerated().compactMap { index, asset in
                isUnsorted(asset) ? (asset, index) : nil
            }
        }
        // Sorted since the last launch: no longer part of the offline pool.
        let stillUnsorted = Set(candidates.map { $0.0.localIdentifier })
        let sortedAway = store.ids.subtracting(stillUnsorted)
        store.remove(sortedAway)
        availableIDs.subtract(sortedAway)
        store.removeNegatives(store.negativeIDs.subtracting(stillUnsorted))
        // Trust the saved list: a stored negative is not probed again (a later
        // download reaches it through `markAvailable`). Unknown photos first
        // (they fill the grid), then re-verify stored positives, which may
        // have been offloaded since they were saved.
        let todo = candidates.filter {
            !probedIDs.contains($0.0.localIdentifier) && !store.negativeIDs.contains($0.0.localIdentifier)
        }
        let unknown = todo.filter { !availableIDs.contains($0.0.localIdentifier) }
        let unknownIDs = Set(unknown.map { $0.0.localIdentifier })
        let queue = unknown + todo.filter { availableIDs.contains($0.0.localIdentifier) }
        guard !queue.isEmpty else { return }
        var done = 0
        if !unknown.isEmpty, generation == myGeneration { progress = (0, unknown.count) }
        let probe = self.probe
        await withTaskGroup(of: (String, Bool).self) { group in
            var next = 0
            while next < min(Self.maxConcurrent, queue.count) {
                let (asset, index) = queue[next]
                next += 1
                group.addTask { (asset.localIdentifier, await probe(asset, index)) }
            }
            while let (id, ok) = await group.next() {
                probedIDs.insert(id)
                if ok {
                    pendingAvailable.insert(id)
                    if pendingAvailable.count >= Self.flushEvery { flush() }
                } else if !Task.isCancelled {
                    // (not a probe cut short by cancel, which says nothing)
                    if availableIDs.contains(id) {
                        // Offloaded since it was stored.
                        availableIDs.remove(id)
                        store.remove([id])
                    }
                    pendingNegative.insert(id)
                    // Batched like positives: one file write per probe would
                    // rewrite a multi-thousand-id file thousands of times.
                    if pendingNegative.count >= Self.flushEvery { flush() }
                }
                if unknownIDs.contains(id), !Task.isCancelled {
                    done += 1
                    if generation == myGeneration {
                        if done == unknown.count {
                            // Unknowns answered: the line reads done even
                            // though the quiet re-verify continues.
                            finishUnknownPhase(generation: myGeneration)
                        } else if done % Self.flushEvery == 0 {
                            progress = (done, unknown.count)
                        }
                    }
                }
                if !Task.isCancelled, next < queue.count {
                    let (asset, index) = queue[next]
                    next += 1
                    group.addTask { (asset.localIdentifier, await probe(asset, index)) }
                }
            }
        }
    }

    /// Ends the unknown-photo phase (idempotent; also the cancel/early-exit
    /// path): publishes what was found, then clears the spinner and progress.
    /// Only the latest `scan`'s pass may clear them.
    private func finishUnknownPhase(generation myGeneration: Int) {
        flush()
        if generation == myGeneration { isScanning = false; showsChecking = false; progress = nil }
    }

    private func flush() {
        if !pendingNegative.isEmpty {
            store.addNegatives(pendingNegative)
            onMissing?(Array(pendingNegative))
            pendingNegative.removeAll()
        }
        guard !pendingAvailable.isEmpty else { return }
        availableIDs.formUnion(pendingAvailable)
        store.add(pendingAvailable)
        pendingAvailable.removeAll()
    }
}
