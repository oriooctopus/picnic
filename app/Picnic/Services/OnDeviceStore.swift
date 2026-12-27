import Foundation

/// Ids of unsorted photos known to be full-quality on this phone, kept across
/// launches.
///
/// Why: `OfflineMonthScanner` and `OfflineKeeper` kept their answers in memory,
/// so every cold launch re-probed the whole library (offline mode sat on
/// "Checking" with counts climbing from 0) and the keeper's background refill
/// had nothing to start from. Positives only: a negative goes stale the moment
/// the deck prefetcher downloads the photo, and the positives are the few
/// hundred that matter. Positives go stale too (iOS "Optimize Storage" evicts
/// originals), so an id here is a hint, never proof: readers count it only if
/// `WarmThumbCache.existing` has its file or a probe passes this session.
///
/// Negatives (probed, NOT on the phone) live in a second file. They used to be
/// in-memory only, so every launch re-probed every negative (thousands). Now a
/// relaunch trusts the saved list and only probes photos never probed. A
/// negative goes stale when something downloads the photo, so `add` (the
/// keeper's and deck's downloads, via `markAvailable`) drops it from them.
@MainActor
final class OnDeviceStore {
    private(set) var ids: Set<String>
    private(set) var negativeIDs: Set<String>
    private let url: URL
    private let negativesURL: URL

    nonisolated static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OnDeviceIDs.json")
    }

    nonisolated static func negativesURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("negatives.json")
    }

    /// `--reset-offline-download` (UI tests): a leftover negatives file from an
    /// earlier test (e.g. one run with every photo simulated missing) would
    /// make the next launch skip probing and find nothing.
    nonisolated static func resetNegatives(url: URL = defaultURL) {
        try? FileManager.default.removeItem(at: negativesURL(for: url))
    }

    /// `--simulate-slow-probe` (UI tests): start with nothing known, so the
    /// sweep has unknown photos to probe (every simulator photo is local and
    /// would otherwise already be a stored positive from an earlier test).
    nonisolated static func resetAll(url: URL = defaultURL) {
        try? FileManager.default.removeItem(at: url)
        resetNegatives(url: url)
    }

    /// A missing file is a first launch. An unreadable one is data loss worth
    /// shouting about, then starts empty so the pass rebuilds it.
    init(url: URL = OnDeviceStore.defaultURL) {
        self.url = url
        negativesURL = Self.negativesURL(for: url)
        ids = Self.load(url)
        negativeIDs = Self.load(negativesURL)
    }

    private static func load(_ url: URL) -> Set<String> {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            return Set(try JSONDecoder().decode([String].self, from: Data(contentsOf: url)))
        } catch {
            print("OnDeviceStore: could not read \(url.path), starting empty: \(error)")
            return []
        }
    }

    func add<S: Sequence>(_ new: S) where S.Element == String {
        let before = ids.count
        ids.formUnion(new)
        if ids.count != before { save() }
        // Now on the phone, so no longer a negative.
        removeNegatives(new)
    }

    func addNegatives<S: Sequence>(_ new: S) where S.Element == String {
        let before = negativeIDs.count
        negativeIDs.formUnion(new)
        if negativeIDs.count != before { save(negativeIDs, to: negativesURL) }
    }

    func removeNegatives<S: Sequence>(_ gone: S) where S.Element == String {
        let before = negativeIDs.count
        negativeIDs.subtract(gone)
        if negativeIDs.count != before { save(negativeIDs, to: negativesURL) }
    }

    func remove<S: Sequence>(_ gone: S) where S.Element == String {
        let before = ids.count
        ids.subtract(gone)
        if ids.count != before { save() }
    }

    private func save() { save(ids, to: url) }

    private func save(_ set: Set<String>, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(set.sorted()).write(to: url, options: .atomic)
        } catch {
            print("OnDeviceStore: FAILED to write \(url.path): \(error)")
        }
    }
}
