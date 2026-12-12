import Foundation
import SwiftData
import Photos

/// Owns all per-asset / per-month persisted state: sort marks, manual
/// "mark sorted" overrides, the streak counter, and resolved compare groups.
@MainActor
final class SortStore: ObservableObject {
    private let context: ModelContext
    @Published var streakCount: Int = 0

    /// `state(for:)` and `isGroupResolved(_:)` are called from view bodies —
    /// once per asset per render, so on every drag frame while swiping a
    /// deck. A SwiftData fetch per call there was the actual cause of the
    /// laggy swipe (a disk round-trip per asset, 60+ times a second while
    /// dragging). Kept as the in-memory read path; every write still goes
    /// through `context` first so it stays the source of truth.
    private var stateCache: [String: SortState] = [:]
    private var resolvedGroupCache: Set<String> = []

    /// Published, unlike the caches above: MonthCardView observes SortStore
    /// and reads this in its body, so the long-press "Mark as sorted /
    /// unsorted" menu has to trigger a redraw. Reading MonthSortMeta straight
    /// from SwiftData published nothing, so the card kept its old label.
    @Published private(set) var manuallySortedMonths: Set<String> = []

    /// UserDefaults, not SwiftData: this is a single "where was I" pointer,
    /// not sort-of-record data, so it doesn't need a model/migration. Read by
    /// AppState on cold launch to reopen the month the user was actually
    /// swiping in, instead of always the calendar-latest one.
    static let lastSwipedMonthKeyDefaultsKey = "SortStore.lastSwipedMonthKey"

    var lastSwipedMonthKey: String? {
        UserDefaults.standard.string(forKey: Self.lastSwipedMonthKeyDefaultsKey)
    }

    /// nil = no journaling (previews, unit tests that don't care); AppState always passes one.
    private let journal: SwipeJournal?

    init(context: ModelContext, journal: SwipeJournal? = nil) {
        self.context = context
        self.journal = journal
        let streak = try? fetchOrCreateStreak()
        streakCount = streak?.count ?? 0
        streakCountedDay = streak.map { Calendar.current.startOfDay(for: $0.lastActiveDay) }
        stateCache = Dictionary(
            uniqueKeysWithValues: ((try? context.fetch(FetchDescriptor<AssetSortRecord>())) ?? [])
                .map { ($0.assetLocalID, $0.state) }
        )
        resolvedGroupCache = Set(
            ((try? context.fetch(FetchDescriptor<CompareGroupResolution>())) ?? []).map(\.groupKey)
        )
        manuallySortedMonths = Set(
            ((try? context.fetch(FetchDescriptor<MonthSortMeta>())) ?? [])
                .filter(\.manuallyMarkedSorted)
                .map(\.monthKey)
        )
        if stateCache.isEmpty, let journal { restore(from: journal.latestStates()) }
        if let journal { backfillIfFirstRun(journal) }
    }

    /// One-time: history made before the journal existed lives only in SwiftData, so the
    /// first launch with records and no journal file copies it in (and so to the server).
    private func backfillIfFirstRun(_ journal: SwipeJournal) {
        guard !FileManager.default.fileExists(atPath: journal.url.path) else { return }
        let records = (try? context.fetch(FetchDescriptor<AssetSortRecord>())) ?? []
        let metas = (try? context.fetch(FetchDescriptor<MonthSortMeta>())) ?? []
        let items = records.filter { $0.state != .unsorted }
            .map { (itemId: $0.assetLocalID, monthKey: $0.monthKey, state: $0.stateRaw, at: $0.updatedAt) }
            + metas.map { (itemId: SwipeJournal.monthItemPrefix + $0.monthKey, monthKey: $0.monthKey,
                           state: $0.manuallyMarkedSorted ? "sorted" : "unsorted", at: $0.updatedAt) }
        guard !items.isEmpty else { return }
        journal.appendBackfill(items)
        print("SortStore: backfilled \(items.count) pre-journal item(s) into the swipe journal")
    }

    // MARK: Restore from the swipe journal

    /// Rebuilds sort state from the journal's latest-per-item map, only when
    /// no AssetSortRecord exists (a lost or quarantined SwiftData store).
    /// Not a user action: no streak bump, no journaling, one save.
    /// Returns how many items were restored.
    @discardableResult
    func restore(from latest: [String: SwipeJournal.Latest]) -> Int {
        guard stateCache.isEmpty, !latest.isEmpty else { return 0 }
        var restored = 0
        for (id, entry) in latest {
            let at = SwipeJournal.date(fromISO: entry.at) ?? Date()
            if id.hasPrefix(SwipeJournal.monthItemPrefix) {
                let key = String(id.dropFirst(SwipeJournal.monthItemPrefix.count))
                let meta = MonthSortMeta(monthKey: key, manuallyMarkedSorted: entry.state == "sorted")
                meta.updatedAt = at
                context.insert(meta)
                if meta.manuallyMarkedSorted { manuallySortedMonths.insert(key) }
            } else if let state = SortState(rawValue: entry.state) {
                let record = AssetSortRecord(assetLocalID: id, monthKey: entry.monthKey, state: state)
                record.updatedAt = at
                context.insert(record)
                stateCache[id] = state
            } else {
                print("SortStore.restore: skipping \(id), unknown state \(entry.state)")
                continue
            }
            restored += 1
        }
        do { try context.save() } catch { print("SortStore.restore: SAVE FAILED, restored state is in memory only: \(error)") }
        print("SortStore.restore: rebuilt \(restored) item(s) from the swipe journal")
        objectWillChange.send()
        return restored
    }

    /// Last resort when the local journal is gone too: ask the server's log.
    /// Skipped (loudly) if the fetch fails; skipped silently if the store filled in meanwhile.
    @discardableResult
    func restoreFromServerIfEmpty(fetch: () async throws -> [String: SwipeJournal.Latest]) async -> Int {
        guard stateCache.isEmpty else { return 0 }
        do { return restore(from: try await fetch()) } catch {
            print("SortStore: server swipe restore skipped, fetch failed: \(error)")
            return 0
        }
    }

    // MARK: Streak

    private func fetchOrCreateStreak() throws -> StreakRecord {
        let descriptor = FetchDescriptor<StreakRecord>()
        if let existing = try context.fetch(descriptor).first {
            return existing
        }
        let record = StreakRecord()
        context.insert(record)
        try context.save()
        return record
    }

    /// The day the streak record was last bumped, mirrored in memory so the
    /// common case (another swipe on a day already counted) costs nothing.
    private var streakCountedDay: Date?

    /// Called on every sort write, i.e. every swipe. LOAD-BEARING early
    /// return: this used to fetch the StreakRecord, save the context and
    /// re-assign `streakCount` on every swipe. Assigning a @Published var
    /// fires `objectWillChange` even when the value is unchanged, and every
    /// MonthCardView in the grid behind the deck observes SortStore, so each
    /// swipe re-rendered the grid (each card scanning all of its month's
    /// assets) on the main thread mid-animation, the prime suspect for the
    /// ~1s freeze after each swipe reported on the phone (Dec 2026).
    func recordActivity() {
        let today = Calendar.current.startOfDay(for: Date())
        if streakCountedDay == today { return }
        guard let record = try? fetchOrCreateStreak() else { return }
        let lastDay = Calendar.current.startOfDay(for: record.lastActiveDay)
        if lastDay == today {
            // already counted today, no-op
        } else if let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: today),
                  lastDay == yesterday {
            record.count += 1
            record.lastActiveDay = today
        } else {
            record.count = 1
            record.lastActiveDay = today
        }
        try? context.save()
        streakCountedDay = today
        // Only on a real change, for the same reason as the early return above.
        if streakCount != record.count { streakCount = record.count }
    }

    // MARK: Per-asset sort state

    private func record(forID id: String) -> AssetSortRecord? {
        let descriptor = FetchDescriptor<AssetSortRecord>(predicate: #Predicate { $0.assetLocalID == id })
        return try? context.fetch(descriptor).first
    }

    func state(for asset: PHAsset) -> SortState {
        state(forID: asset.localIdentifier)
    }

    /// String-key read path. Local assets use their PHAsset localIdentifier;
    /// remote-album items use "gphotos:<albumId>:<mediaKey>" (DeckItem.id).
    /// For remote ids this is only a CACHE of the server's decision: the
    /// server is the source of truth and the deck re-seeds this on every load.
    func state(forID id: String) -> SortState {
        stateCache[id] ?? .unsorted
    }

    /// IDs of assets sorted (any state but unsorted) at or before `cutoff`;
    /// used to expire their cached warm-up thumbnails.
    func assetIDsSorted(before cutoff: Date) -> Set<String> {
        let unsorted = SortState.unsorted.rawValue
        let descriptor = FetchDescriptor<AssetSortRecord>(
            predicate: #Predicate { $0.stateRaw != unsorted && $0.updatedAt <= cutoff })
        return Set(((try? context.fetch(descriptor)) ?? []).map(\.assetLocalID))
    }

    /// When each asset was last sorted (any state but unsorted) since `cutoff`;
    /// the sorting-pace history for OfflineDownloadPlan.
    func sortTimestamps(since cutoff: Date) -> [Date] {
        let unsorted = SortState.unsorted.rawValue
        let descriptor = FetchDescriptor<AssetSortRecord>(
            predicate: #Predicate { $0.stateRaw != unsorted && $0.updatedAt >= cutoff })
        return ((try? context.fetch(descriptor)) ?? []).map(\.updatedAt)
    }

    func setState(_ state: SortState, for asset: PHAsset, monthKey: String) {
        setState(state, forID: asset.localIdentifier, monthKey: monthKey, assetMeta: .init(
            creationDate: asset.creationDate.map(SwipeJournal.isoString),
            pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight, mediaType: asset.mediaType.rawValue))
    }

    /// `recordsActivity: false` is for re-seeding the cache from the server
    /// when a remote deck opens: that is not the user sorting anything, so it
    /// must not bump the streak.
    ///
    /// Every call is journaled first (undo included: it is a user action).
    func setState(_ state: SortState, forID id: String, monthKey: String, recordsActivity: Bool = true,
                  assetMeta: SwipeJournal.Event.Asset? = nil) {
        journal?.append(itemId: id, monthKey: monthKey, state: state.rawValue, asset: assetMeta)
        if let existing = record(forID: id) {
            existing.state = state
            existing.updatedAt = Date()
        } else {
            context.insert(AssetSortRecord(assetLocalID: id, monthKey: monthKey, state: state))
        }
        try? context.save()
        stateCache[id] = state
        // "remote:<albumId>" keys are recorded too: MyLifeView's cold-launch
        // resume (AutoOpenTarget) reopens the remote deck from them.
        UserDefaults.standard.set(monthKey, forKey: Self.lastSwipedMonthKeyDefaultsKey)
        if state != .unsorted && recordsActivity { recordActivity() }
    }

    /// Bulk re-seed of cached states, used when a remote deck opens and
    /// copies the server's decisions in (never the user sorting, so no
    /// streak bump). Per-item `setState` here was a SwiftData fetch plus a
    /// `context.save()` per item on the main actor: ~1600 of each for the
    /// Oliver! album, which froze the deck (X and drag-to-dismiss dead) for
    /// seconds while its spinner showed. This skips ids whose cached state
    /// already matches (the usual reopen: nearly every item), fetches the
    /// month's records once, and saves once. Later pairs win for a repeated id.
    func seedStates(_ states: [(id: String, state: SortState)], monthKey: String) {
        var changed: [String: SortState] = [:]
        for (id, state) in states { changed[id] = state }
        changed = changed.filter { stateCache[$0.key] != $0.value }
        guard !changed.isEmpty else { return }
        let descriptor = FetchDescriptor<AssetSortRecord>(predicate: #Predicate { $0.monthKey == monthKey })
        var existing: [String: AssetSortRecord] = [:]
        for record in (try? context.fetch(descriptor)) ?? [] { existing[record.assetLocalID] = record }
        let now = Date()
        for (id, state) in changed {
            // A record filed under another monthKey (shouldn't happen for
            // remote ids, which embed the album) falls back to the single
            // fetch rather than inserting a duplicate @unique id.
            if let record = existing[id] ?? record(forID: id) {
                record.state = state
                record.updatedAt = now
            } else {
                context.insert(AssetSortRecord(assetLocalID: id, monthKey: monthKey, state: state))
            }
            stateCache[id] = state
        }
        try? context.save()
    }

    static let remoteMonthKeyPrefix = "remote:"

    /// Reads `stateCache`, the same in-memory map `state(for:)` uses — not a
    /// SwiftData fetch. This is called from MonthCardView's body (three times
    /// per render: `isSorted`, the count label, and the accessibility label),
    /// so for a month with hundreds of assets a live `#Predicate` fetch with a
    /// captured ID set here was a synchronous disk round-trip on the main
    /// thread every time the grid redrew — including the redraw the tap that
    /// opens the deck triggers, which is what stalled deck-open on a large
    /// month.
    func addressedCount(for assets: [PHAsset]) -> Int {
        assets.reduce(into: 0) { count, asset in
            if let state = stateCache[asset.localIdentifier], state != .unsorted {
                count += 1
            }
        }
    }

    // MARK: Per-month manual override

    func isMonthManuallySorted(_ monthKey: String) -> Bool {
        manuallySortedMonths.contains(monthKey)
    }

    func setMonthManuallySorted(_ sorted: Bool, monthKey: String) {
        journal?.append(itemId: SwipeJournal.monthItemPrefix + monthKey, monthKey: monthKey, state: sorted ? "sorted" : "unsorted")
        let descriptor = FetchDescriptor<MonthSortMeta>(predicate: #Predicate { $0.monthKey == monthKey })
        if let existing = try? context.fetch(descriptor).first {
            existing.manuallyMarkedSorted = sorted
            existing.updatedAt = Date()
        } else {
            context.insert(MonthSortMeta(monthKey: monthKey, manuallyMarkedSorted: sorted))
        }
        try? context.save()
        if sorted {
            manuallySortedMonths.insert(monthKey)
        } else {
            manuallySortedMonths.remove(monthKey)
        }
    }

    /// "Mark as unsorted" needs more than clearing the manual flag: once
    /// every asset in the month has been individually swiped
    /// (.kept/.markedForDelete), MonthCardView's remainingCount is already 0
    /// on its own, so the card kept reading "Sorted" even with the flag
    /// cleared — clearing a flag that isn't what's holding it sorted is a
    /// no-op. This resets every non-.unsorted, non-.deleted asset in the
    /// month back to .unsorted so remainingCount becomes true again.
    /// .deleted is left alone — those assets are actually gone from
    /// PhotoKit, re-surfacing them as "to sort" would dangle.
    func markMonthUnsorted(monthKey: String, assets: [PHAsset]) {
        setMonthManuallySorted(false, monthKey: monthKey)
        for asset in assets {
            let state = stateCache[asset.localIdentifier] ?? .unsorted
            guard state != .unsorted, state != .deleted else { continue }
            setState(.unsorted, for: asset, monthKey: monthKey)
        }
        // setMonthManuallySorted only republishes manuallySortedMonths, and
        // setState above doesn't touch any @Published property at all (see
        // stateCache's own doc comment) — so without an explicit republish
        // here, a month whose assets were all reset but whose manual flag
        // was never set would show no observable change and the card would
        // stay stuck on its stale "Sorted" label, same class of bug commit
        // 3ebf330 fixed for the flag-only case.
        objectWillChange.send()
    }

    // MARK: Compare group resolution

    func isGroupResolved(_ groupKey: String) -> Bool {
        resolvedGroupCache.contains(groupKey)
    }

    func markGroupResolved(_ groupKey: String) {
        context.insert(CompareGroupResolution(groupKey: groupKey))
        try? context.save()
        resolvedGroupCache.insert(groupKey)
    }

    /// Inverse of `markGroupResolved` — for undoing a Compare confirm, so the
    /// group goes back to offering its "Compare" pill instead of staying
    /// permanently resolved. Deletes the persisted row AND drops the key
    /// from `resolvedGroupCache`: `isGroupResolved` below reads exclusively
    /// from the cache (see its own doc comment on why), so a version of this
    /// that only deleted the SwiftData row would leave the cache stale and
    /// undo would silently do nothing — the exact class of cache/read-path
    /// split that bit `AppState.init`'s SortStore construction ordering
    /// earlier this project.
    func unresolveGroup(_ groupKey: String) {
        let descriptor = FetchDescriptor<CompareGroupResolution>(predicate: #Predicate { $0.groupKey == groupKey })
        for resolution in (try? context.fetch(descriptor)) ?? [] {
            context.delete(resolution)
        }
        try? context.save()
        resolvedGroupCache.remove(groupKey)
    }
}
