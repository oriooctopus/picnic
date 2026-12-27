import Foundation

/// Ambient download of the remote album's card-size images, the remote twin of
/// `OfflineKeeper`.
///
/// Why: the display JPEGs were fetched only by `DeckPrefetcher` while the deck
/// was open, so a deck opened loaded-only (which shows just the cached cards)
/// started with a handful of cards after iOS purged the cache or a long gap.
/// This reads the listing the deck saved last time (`RemoteAlbumService.cachedSnapshot`,
/// the only way to know the album without opening the deck), takes the next
/// `DeckPrefetcher.remoteRadius` unsorted photos in deck order and downloads
/// the missing ones into `RemoteDisplayCache`. Same triggers as the local
/// keeper (foreground, BGProcessingTask), 2 at a time so an open deck's own
/// prefetch (4) keeps the bandwidth. Before the deck was ever opened there is
/// no saved listing, so there is nothing to do yet.
@MainActor
final class RemoteAlbumKeeper {
    static let maxConcurrent = 2

    private var isActive = true
    private var task: Task<Void, Never>?

    func setActive(_ active: Bool) {
        isActive = active
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// URLs to download: the first `limit` unsorted photos in deck order (the
    /// window starts at the first undecided item, the same window the deck's
    /// prefetcher uses), minus the ones already cached. Videos and items with
    /// no display rendition yet are not in the window. Cached items still
    /// count toward `limit`, so the keeper never pulls past the window and
    /// never exceeds `RemoteDisplayCache.maxFiles`. Pure, so it is unit-tested.
    nonisolated static func wanted(items: [RemoteAlbumItem], isUnsorted: (String) -> Bool,
                                   isCached: (URL) -> Bool, limit: Int = DeckPrefetcher.remoteRadius) -> [URL] {
        let window = items.compactMap { item -> URL? in
            guard !item.isVideo, isUnsorted(item.id) else { return nil }
            return item.displayURL
        }.prefix(limit)
        return window.filter { !isCached($0) }
    }

    /// Restarts the pass. Does nothing while backgrounded. `isUnsorted` takes
    /// an item id and reads SortStore, which holds every swipe made on this
    /// phone, sent or queued.
    func start(service: RemoteAlbumService, isUnsorted: @escaping (String) -> Bool) {
        task?.cancel()
        task = nil
        guard isActive else { return }
        task = Task { await run(service: service, isUnsorted: isUnsorted) }
    }

    /// The BGProcessingTask's pass: allowed while backgrounded and awaited.
    /// False if `stop()` (the task's expiration) cut it short.
    func runInBackground(service: RemoteAlbumService, isUnsorted: @escaping (String) -> Bool) async -> Bool {
        task?.cancel()
        let pass = Task { await run(service: service, isUnsorted: isUnsorted) }
        task = pass
        await pass.value
        return !pass.isCancelled
    }

    private func run(service: RemoteAlbumService, isUnsorted: (String) -> Bool) async {
        let snapshot: RemoteAlbumSnapshot?
        do { snapshot = try service.cachedSnapshot() } catch {
            NSLog("RemoteAlbumKeeper: saved listing unreadable: \(error)")
            return
        }
        guard let snapshot else { return }
        // The deck steps newest-first when the user chose that (DeckViewModel.applyRemote).
        let ordered = UserDefaults.standard.bool(forKey: DeckViewModel.newestFirstDefaultsKey)
            ? Array(snapshot.items.reversed()) : snapshot.items
        let urls = Self.wanted(items: ordered, isUnsorted: isUnsorted, isCached: RemoteDisplayCache.isCached)
        if !urls.isEmpty, FreeSpace.isLow(free: FreeSpace.bytes()) { return }
        await Self.download(urls)
    }

    /// `maxConcurrent` at a time. A failed download is logged and skipped (the
    /// deck's own prefetch or the card retries it); a cancelled pass stops
    /// feeding the group and requests in flight finish.
    private nonisolated static func download(_ urls: [URL]) async {
        await withTaskGroup(of: Void.self) { group in
            var next = 0
            let fetch: @Sendable (URL) async -> Void = { url in
                do { try await RemoteDisplayCache.prefetch(url) } catch {
                    if !(error is CancellationError) { NSLog("RemoteAlbumKeeper: download failed: \(error)") }
                }
            }
            while next < min(maxConcurrent, urls.count) {
                let url = urls[next]
                next += 1
                group.addTask { await fetch(url) }
            }
            while await group.next() != nil {
                if !Task.isCancelled, next < urls.count {
                    let url = urls[next]
                    next += 1
                    group.addTask { await fetch(url) }
                }
            }
        }
    }
}
