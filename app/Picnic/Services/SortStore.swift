import CryptoKit
import Foundation
import SwiftData
import Photos

/// The photo library as a restore sees it. Both answers are nil without photo
/// access, when nothing can be said about which photos are here.
struct RestoreLibrary: Sendable {
    /// Which of these ids are in the library.
    var present: @Sendable (Set<String>) -> Set<String>?
    /// Every item, with what travels with it from phone to phone.
    var all: @Sendable () -> [(id: String, asset: JournalEvent.Asset)]?

    static let photos = RestoreLibrary(
        present: { ids in
            guard canRead else { return nil }
            var out: Set<String> = []
            PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil)
                .enumerateObjects { asset, _, _ in out.insert(asset.localIdentifier) }
            return out
        },
        all: {
            guard canRead else { return nil }
            var out: [(id: String, asset: JournalEvent.Asset)] = []
            PHAsset.fetchAssets(with: nil)
                .enumerateObjects { asset, _, _ in out.append((asset.localIdentifier, .of(asset))) }
            return out
        })

    private static var canRead: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }
}

extension JournalEvent.Asset {
    static func of(_ asset: PHAsset) -> Self {
        Self(creationDate: asset.creationDate.map(EventJournal.isoString),
             pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight, mediaType: asset.mediaType.rawValue)
    }
}

/// Owns all per-asset / per-month persisted state: sort marks, manual
/// "mark sorted" overrides, the streak counter, and resolved compare groups.
@MainActor
final class SortStore: ObservableObject {
    private let context: ModelContext
    private let library: RestoreLibrary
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
    let journal: EventJournal?
    private var legacy = LegacySources.none
    /// The old records could not be read or copied yet. Nothing new may be
    /// numbered until they are, or an old choice would outrank a newer one.
    private var importBlocked = false
    /// The journal was unreadable at launch, so the store is still to be
    /// brought up to date from it.
    private var rebuildPending = false

    /// Set when something could not be written or imported; views show "Not saved".
    @Published var saveError: String?

    init(context: ModelContext, journal: EventJournal? = nil, legacy: LegacySources = .none,
         library: RestoreLibrary = .photos) {
        self.context = context
        self.library = library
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
        guard let journal else { return }
        self.legacy = legacy
        importLegacy(legacy, into: journal)
        // The journal is the truth and SwiftData a cache of it: a kill between
        // the two writes, or a lost store, is made good here.
        if journal.ensureLoaded() { rebuild(from: journal) } else { rebuildPending = true }
    }

    // MARK: Import of pre-journal history

    private struct OldSwipe: Decodable {
        let eventId: String
        let itemId: String
        let monthKey: String
        let state: String
        let at: String
        let asset: JournalEvent.Asset?
    }

    /// First run: copies the old swipe journal, the queued album decisions and
    /// (when there is no old journal) SwiftData's own history into the journal.
    /// The old files are left where they are. Every draft has an id that comes
    /// out the same on every run, so a kill half way just finishes next launch.
    private func importLegacy(_ legacy: LegacySources, into journal: EventJournal) {
        guard !journal.importFinished,
              legacy.swipeJournalURL != nil || legacy.albumsDirectory != nil else {
            // A journal that could not be read at launch may turn out to have
            // been imported long ago.
            importBlocked = false
            return
        }
        var drafts: [JournalDraft] = []
        var failures: [String] = []
        // Failures a later try can get past. Bad content is only reported.
        var unread: [String] = []
        var skipped = 0
        importBlocked = false
        let fm = FileManager.default

        let oldURL = legacy.swipeJournalURL.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil }
        if let oldURL {
            do {
                for line in try Data(contentsOf: oldURL).split(separator: 0x0A) {
                    do {
                        let old = try JSONDecoder().decode(OldSwipe.self, from: Data(line))
                        var draft = JournalDraft.swipe(itemId: old.itemId, monthKey: old.monthKey,
                                                       state: old.state, asset: old.asset)
                        draft.eventId = old.eventId
                        draft.at = old.at
                        drafts.append(draft)
                    } catch {
                        // A torn line from a kill; the old file keeps it.
                        skipped += 1
                        print("SortStore.import: skipping unparsable old line: \(error)")
                    }
                }
            } catch { unread.append("old journal: \(error)") }
        }
        let latest = Dictionary(drafts.compactMap { d in d.itemId.map { ($0, d) } },
                                uniquingKeysWith: { a, b in (b.at ?? "") >= (a.at ?? "") ? b : a })
        do {
            drafts += try swiftDataHistory(missingFrom: oldURL == nil ? nil : latest)
        } catch { unread.append("saved marks: \(error)") }

        var queuedKeys: Set<String> = []
        if let root = legacy.albumsDirectory, fm.fileExists(atPath: root.path) {
            do {
                for albumId in try fm.contentsOfDirectory(atPath: root.path).sorted() {
                    let file = root.appendingPathComponent(albumId).appendingPathComponent("pending.json")
                    guard fm.fileExists(atPath: file.path) else { continue }
                    let data: Data
                    do { data = try Data(contentsOf: file) } catch {
                        unread.append("\(albumId) queue: \(error)")
                        continue
                    }
                    do {
                        let queued = try JSONDecoder().decode([PendingRemoteDecision].self, from: data)
                        let written = try fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
                        for entry in queued {
                            var draft = JournalDraft.albumDecision(
                                albumId: albumId, mediaKey: entry.mediaKey, decision: entry.decision?.rawValue)
                            draft.eventId = Self.importID("pending", albumId, entry.mediaKey, entry.decision?.rawValue ?? "")
                            draft.at = written.map(EventJournal.isoString)
                            drafts.append(draft)
                            queuedKeys.insert("\(albumId):\(entry.mediaKey)")
                        }
                    } catch { failures.append("\(albumId) queue: \(error)") }
                }
            } catch { unread.append("album queues: \(error)") }
        }

        // The old build dropped a queued album decision once the server took it.
        // Its swipe journal still has it, as a swipe on "gphotos:<album>:<key>",
        // so send the last keep/skip of each photo again in case the server
        // lost it. A queued one is newer and already covers its photo.
        for (itemId, swipe) in latest.sorted(by: { $0.key < $1.key }) {
            let parts = itemId.split(separator: ":", maxSplits: 2).map(String.init)
            guard parts.count == 3, parts[0] == "gphotos", !queuedKeys.contains("\(parts[1]):\(parts[2])") else { continue }
            let decision: String
            switch swipe.state.flatMap(SortState.init(rawValue:)) {
            case .kept: decision = "keep"
            case .skipped: decision = "skip"
            // Also what a refused swipe was reverted to: sending a clear could
            // wipe a choice made elsewhere.
            default: continue
            }
            var draft = JournalDraft.albumDecision(albumId: parts[1], mediaKey: parts[2], decision: decision)
            draft.eventId = Self.importID("delivered", itemId, decision, swipe.at ?? "")
            draft.at = swipe.at
            drafts.append(draft)
        }

        // All or nothing while something is unreadable, so numbers keep the
        // order the choices were made in.
        if unread.isEmpty {
            do {
                try journal.importDrafts(drafts, finished: failures.isEmpty)
                if skipped > 0 { journal.report("import-lines", "Unreadable old history lines: \(skipped)") }
            } catch { unread.append("\(error)") }
        }
        importBlocked = !unread.isEmpty
        failures += unread
        if !failures.isEmpty {
            saveError = "Import: " + failures.joined(separator: "; ")
            print("SortStore.import: \(saveError ?? "")")
        }
    }

    private struct OldHistoryNotImported: Error {}

    /// Called before anything new is journaled.
    private func requireImport() throws {
        if importBlocked, let journal { importLegacy(legacy, into: journal) }
        if importBlocked { throw OldHistoryNotImported() }
        if rebuildPending, let journal, journal.ensureLoaded() {
            rebuildPending = false
            rebuild(from: journal)
        }
    }

    /// Marks only SwiftData has. With an old journal (`latest`, its newest
    /// entry per item) that is what the journal missed: the old build carried
    /// on after a failed append. Album rows are left out then, because they are
    /// also seeded from the server's listing and nobody swiped those.
    private func swiftDataHistory(missingFrom latest: [String: JournalDraft]?) throws -> [JournalDraft] {
        let records = try context.fetch(FetchDescriptor<AssetSortRecord>())
            .filter { $0.state != .unsorted }
        let metas = try context.fetch(FetchDescriptor<MonthSortMeta>())
        func draft(_ item: String, _ month: String, _ state: String, _ at: Date) -> JournalDraft {
            var draft = JournalDraft.swipe(itemId: item, monthKey: month, state: state)
            draft.eventId = Self.importID("backfill", item, state)
            draft.at = EventJournal.isoString(at)
            return draft
        }
        let all = records.map { draft($0.assetLocalID, $0.monthKey, $0.stateRaw, $0.updatedAt) }
            + metas.map { draft(EventJournal.monthItemPrefix + $0.monthKey, $0.monthKey,
                                $0.manuallyMarkedSorted ? "sorted" : "unsorted", $0.updatedAt) }
        guard let latest else { return all }
        return all.filter { d in
            guard let item = d.itemId, !item.hasPrefix("gphotos:") else { return false }
            guard let old = latest[item] else { return d.state != "unsorted" }
            return old.state != d.state && (d.at ?? "") > (old.at ?? "")
        }
    }

    /// Stable across runs and within the server's 64-character limit.
    private static func importID(_ parts: String...) -> String {
        SHA256.hash(data: Data(parts.joined(separator: "\u{1F}").utf8))
            .prefix(24).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Restore

    private static let albumIDPrefix = "gphotos:"

    private static func albumItemID(_ albumId: String, _ mediaKey: String) -> String {
        "\(albumIDPrefix)\(albumId):\(mediaKey)"
    }

    private static func sortState(forDecision decision: String?) -> SortState {
        switch decision {
        case "keep": return .kept
        case "skip": return .skipped
        default: return .unsorted
        }
    }

    /// The last thing the journal says about each item, group and month.
    private struct LocalChoices {
        var items: [String: (state: SortState, monthKey: String, at: String)] = [:]
        var groups: [String: (resolved: Bool, at: String)] = [:]
        var months: [String: (sorted: Bool, at: String)] = [:]
    }

    private func localChoices(_ journal: EventJournal) -> LocalChoices {
        var out = LocalChoices()
        func item(_ id: String, _ state: SortState, _ month: String, _ at: String) {
            if let current = out.items[id], current.at > at { return }
            out.items[id] = (state, month, at)
        }
        for e in journal.events() {
            switch e.kind {
            case .swipe:
                guard let id = e.itemId, let raw = e.state, let month = e.monthKey else { continue }
                if id.hasPrefix(EventJournal.monthItemPrefix) {
                    let key = String(id.dropFirst(EventJournal.monthItemPrefix.count))
                    if let current = out.months[key], current.at > e.at { continue }
                    out.months[key] = (raw == "sorted", e.at)
                } else if let state = SortState(rawValue: raw) {
                    item(id, state, month, e.at)
                }
            case .group:
                guard let key = e.groupKey, let resolved = e.resolved else { continue }
                if let current = out.groups[key], current.at > e.at { continue }
                out.groups[key] = (resolved, e.at)
            case .albumDecision:
                guard let album = e.albumId, let media = e.mediaKey else { continue }
                item(Self.albumItemID(album, media), Self.sortState(forDecision: e.decision),
                     Self.remoteMonthKeyPrefix + album, e.at)
            case .albumTrim:
                continue
            }
        }
        return out
    }

    /// Applies every journal choice that is newer than its row, or has none. A
    /// row written later (a server restore) is left alone.
    private func rebuild(from journal: EventJournal) {
        let local = localChoices(journal)
        let items: [String: Date], months: [String: Date], groups: [String: Date]
        do {
            items = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<AssetSortRecord>())
                .map { ($0.assetLocalID, $0.updatedAt) })
            months = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<MonthSortMeta>())
                .map { ($0.monthKey, $0.updatedAt) })
            groups = Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<CompareGroupResolution>())
                .map { ($0.groupKey, $0.resolvedAt) })
        } catch {
            saveError = "Restore: \(error)"
            return
        }
        var changed = false
        for (id, choice) in local.items {
            let at = Self.date(choice.at)
            if let row = items[id] { guard at > row else { continue } }
            else if choice.state == .unsorted { continue }
            write(choice.state, id: id, monthKey: choice.monthKey, at: at)
            changed = true
        }
        for (key, choice) in local.months {
            let at = Self.date(choice.at)
            if let row = months[key], at <= row { continue }
            writeMonth(key, sorted: choice.sorted, at: at)
            changed = true
        }
        for (key, choice) in local.groups {
            if let row = groups[key] {
                guard !choice.resolved, Self.date(choice.at) > row else { continue }
            } else if !choice.resolved {
                continue
            }
            writeGroup(key, resolved: choice.resolved)
            changed = true
        }
        if changed { saveRestored() }
    }

    /// Once per launch: fills in what the server knows and the phone does not.
    /// The newer of the two wins; an item the journal never mentions takes the
    /// server's only if the phone has not decided it. Marks only: nothing is
    /// journaled, deleted, uploaded or queued.
    ///
    /// Another phone's choice carries that phone's photo id. It is moved to the
    /// photo here with the same capture time, pixel size and media type, only
    /// when exactly one photo and one choice have them. A photo cropped since it
    /// was sorted has a new size, so its choice stays undecided and is counted.
    func restoreFromServer() async {
        guard let journal, journal.ensureLoaded() else { return }
        let server: RestorePayload
        do { server = try await journal.fetchRestore() } catch {
            print("SortStore: server restore skipped, fetch failed: \(error)")
            return
        }
        let photos = await matchPhotos(server, journal)
        // Read after the awaits, so a swipe made during them counts.
        let local = localChoices(journal)
        var changed = false
        func take(_ serverAt: String, over localAt: String?, undecided: Bool) -> Bool {
            if let localAt { return serverAt > localAt }
            return undecided
        }
        var items = server.items
        var months: [String: RestorePayload.Item] = [:]
        for (id, entry) in server.items where id.hasPrefix(EventJournal.monthItemPrefix) {
            months[String(id.dropFirst(EventJournal.monthItemPrefix.count))] = entry
            items[id] = nil
        }
        var states: [String: (SortState, String, String)] = [:]
        for (id, entry) in items {
            guard let state = SortState(rawValue: entry.state) else {
                print("SortStore.restore: skipping \(id), unknown state \(entry.state)")
                continue
            }
            states[id] = (state, entry.monthKey, entry.at)
        }
        for (album, payload) in server.albums {
            for (media, d) in payload.decisions {
                let id = Self.albumItemID(album, media)
                if let current = states[id], current.2 > d.at { continue }
                states[id] = (Self.sortState(forDecision: d.decision), Self.remoteMonthKeyPrefix + album, d.at)
            }
        }
        for (id, (state, month, at)) in states
        where !photos.foreign.contains(id)
            && take(at, over: local.items[id]?.at, undecided: self.state(forID: id) == .unsorted) {
            write(state, id: id, monthKey: month, at: Self.date(at))
            changed = true
        }
        // A photo here with a choice of its own, or one the server names by this
        // phone's id, is never written over.
        for (old, new) in photos.renamed
        where server.items[new] == nil && local.items[new] == nil && self.state(forID: new) == .unsorted {
            guard let (state, month, at) = states[old] else { continue }
            write(state, id: new, monthKey: month, at: Self.date(at))
            changed = true
        }
        // A compare group is keyed by its members' ids, so it moves with them.
        for (key, group) in server.groups where group.resolved {
            let members = key.split(separator: "|").map(String.init)
            guard members.contains(where: { photos.renamed[$0] != nil }) else { continue }
            let here = members.filter { server.items[$0]?.state != SortState.deleted.rawValue }
                .map { photos.renamed[$0] ?? $0 }
            let newKey = here.sorted().joined(separator: "|")
            guard here.count > 1, !here.contains(where: photos.foreign.contains),
                  local.groups[newKey] == nil, !isGroupResolved(newKey) else { continue }
            writeGroup(newKey, resolved: true)
            changed = true
        }
        for (key, group) in server.groups
        where take(group.at, over: local.groups[key]?.at, undecided: !isGroupResolved(key)) {
            writeGroup(key, resolved: group.resolved)
            changed = true
        }
        for (key, entry) in months
        where take(entry.at, over: local.months[key]?.at, undecided: !isMonthManuallySorted(key)) {
            writeMonth(key, sorted: entry.state == "sorted", at: Self.date(entry.at))
            changed = true
        }
        if changed { saveRestored() }
        journal.choicesWithoutPhoto = photos.foreign.count - photos.renamed.count
    }

    /// `foreign`: ids this phone has not decided and does not have. `renamed`:
    /// those with exactly one match, old id to the id here.
    private func matchPhotos(_ server: RestorePayload, _ journal: EventJournal) async
        -> (foreign: Set<String>, renamed: [String: String]) {
        let local = localChoices(journal)
        // Album items are not in the photo library, and an undone or deleted
        // item has no choice waiting for a photo.
        let undecided = Set(server.items.filter { id, entry in
            !id.hasPrefix(EventJournal.monthItemPrefix) && !id.hasPrefix(Self.albumIDPrefix)
                && entry.state != SortState.unsorted.rawValue && entry.state != SortState.deleted.rawValue
                && local.items[id] == nil && state(forID: id) == .unsorted
        }.keys)
        guard !undecided.isEmpty else { return ([], [:]) }
        let library = self.library
        let assets = server.items.compactMapValues(\.asset)
        return await Task.detached {
            guard let present = library.present(undecided) else { return ([], [:]) }
            let foreign = undecided.subtracting(present)
            let claims = Dictionary(grouping: foreign.filter { assets[$0] != nil }) { assets[$0]! }
            guard !claims.isEmpty, let all = library.all() else { return (foreign, [:]) }
            let photos = Dictionary(grouping: all) { $0.asset }
            var renamed: [String: String] = [:]
            for (asset, ids) in claims {
                if ids.count == 1, let found = photos[asset], found.count == 1 { renamed[ids[0]] = found[0].id }
            }
            return (foreign, renamed)
        }.value
    }

    // MARK: Describing choices

    /// The camera-roll choices no event of ours describes. A deleted or undone
    /// item has no choice waiting for a photo, and album items carry the album's
    /// own key, which is the same on every phone.
    private func undescribedChoices(_ journal: EventJournal) -> [String: (state: SortState, monthKey: String, at: String)] {
        let described = Set(journal.events().filter { $0.asset != nil }.compactMap(\.itemId))
        return localChoices(journal).items.filter { id, choice in
            !id.hasPrefix(Self.albumIDPrefix) && !described.contains(id)
                && choice.state != .unsorted && choice.state != .deleted
        }
    }

    /// Choices brought over from the old build, or made by id alone, hold
    /// nothing another phone could find the photo by: photo ids are per phone.
    /// While the photo is still here, each is journaled once more with its
    /// capture time and size, which is what `restoreFromServer` matches on.
    ///
    /// The choices are read again after the library scan. The server lets an
    /// install's highest number win, so repeating a choice that was changed or
    /// undone during the scan would bring the old one back.
    func describeChoices() async {
        guard let journal, journal.ensureLoaded(), !importBlocked else { return }
        let ids = Set(undescribedChoices(journal).keys)
        guard !ids.isEmpty else { return }
        let library = self.library
        let photos = await Task.detached { () -> [String: JournalEvent.Asset] in
            // Photos deleted since then stay undescribed for good. This check
            // keeps them from costing a full library read on every launch.
            guard let here = library.present(ids), !here.isEmpty, let all = library.all() else { return [:] }
            return Dictionary(uniqueKeysWithValues: all.filter { here.contains($0.id) }.map { ($0.id, $0.asset) })
        }.value
        let drafts = undescribedChoices(journal).compactMap { id, choice -> JournalDraft? in
            guard let asset = photos[id] else { return nil }
            var draft = JournalDraft.swipe(itemId: id, monthKey: choice.monthKey, state: choice.state.rawValue, asset: asset)
            // The time it was made, so a later choice on another phone still wins.
            draft.at = choice.at
            return draft
        }
        do { try journal.append(drafts) } catch {
            saveError = "Photo details: \(error)"
            print("SortStore.describeChoices: \(error)")
        }
    }

    private static func date(_ iso: String) -> Date { EventJournal.date(fromISO: iso) ?? Date() }

    private func saveRestored() {
        do { try context.save() } catch {
            saveError = "Restore: \(error)"
            print("SortStore.restore: SAVE FAILED, restored state is in memory only: \(error)")
        }
        objectWillChange.send()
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
        let record: StreakRecord
        do { record = try fetchOrCreateStreak() } catch {
            saveError = "Streak: \(error)"
            return
        }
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
        do { try context.save() } catch { saveError = "Streak: \(error)" }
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

    /// One asset's new state, as part of a batch.
    struct Mark {
        let id: String
        let state: SortState
        let monthKey: String
        var asset: JournalEvent.Asset?
    }

    static func mark(_ state: SortState, for asset: PHAsset, monthKey: String) -> Mark {
        Mark(id: asset.localIdentifier, state: state, monthKey: monthKey, asset: .of(asset))
    }

    func setState(_ state: SortState, for asset: PHAsset, monthKey: String) throws {
        try setStates([Self.mark(state, for: asset, monthKey: monthKey)])
    }

    func setState(_ state: SortState, forID id: String, monthKey: String) throws {
        try setStates([Mark(id: id, state: state, monthKey: monthKey)])
    }

    /// The one write path for a user's choices, undo included. The journal
    /// comes first and in one fsync: if it throws, nothing here has changed
    /// and the caller must leave the screen as it was.
    ///
    /// "remote:<albumId>" ids are album decisions and journaled as such.
    func setStates(_ marks: [Mark], resolvedGroups: [String] = [], unresolvedGroups: [String] = []) throws {
        var drafts: [JournalDraft] = marks.map { mark in
            let albumPrefix = Self.remoteMonthKeyPrefix
            if mark.monthKey.hasPrefix(albumPrefix) {
                let albumId = String(mark.monthKey.dropFirst(albumPrefix.count))
                let itemPrefix = Self.albumItemID(albumId, "")
                if mark.id.hasPrefix(itemPrefix) {
                    let decision = mark.state == .kept ? "keep" : mark.state == .skipped ? "skip" : nil
                    return .albumDecision(albumId: albumId, mediaKey: String(mark.id.dropFirst(itemPrefix.count)),
                                          decision: decision)
                }
            }
            return .swipe(itemId: mark.id, monthKey: mark.monthKey, state: mark.state.rawValue, asset: mark.asset)
        }
        drafts += resolvedGroups.map { .group($0, resolved: true) }
        drafts += unresolvedGroups.map { .group($0, resolved: false) }

        try commit(drafts) {
            for mark in marks { write(mark.state, id: mark.id, monthKey: mark.monthKey, at: Date(), caching: false) }
            for key in resolvedGroups { writeGroup(key, resolved: true, caching: false) }
            for key in unresolvedGroups { writeGroup(key, resolved: false, caching: false) }
        }

        for mark in marks { stateCache[mark.id] = mark.state }
        resolvedGroupCache.formUnion(resolvedGroups)
        resolvedGroupCache.subtract(unresolvedGroups)
        if let last = marks.last {
            // "remote:<albumId>" keys are recorded too: MyLifeView's cold-launch
            // resume (AutoOpenTarget) reopens the remote deck from them.
            UserDefaults.standard.set(last.monthKey, forKey: Self.lastSwipedMonthKeyDefaultsKey)
        }
        if marks.contains(where: { $0.state != .unsorted }) { recordActivity() }
    }

    /// Journal, then SwiftData. A failed save is rolled back and thrown, so the
    /// screen never shows a mark the phone's store does not have.
    private func commit(_ drafts: [JournalDraft], apply: () -> Void) throws {
        try requireImport()
        try journal?.append(drafts)
        apply()
        do { try context.save() } catch {
            context.rollback()
            throw error
        }
    }

    private func write(_ state: SortState, id: String, monthKey: String, at: Date, caching: Bool = true) {
        if let existing = record(forID: id) {
            existing.state = state
            existing.updatedAt = at
        } else {
            let record = AssetSortRecord(assetLocalID: id, monthKey: monthKey, state: state)
            record.updatedAt = at
            context.insert(record)
        }
        if caching { stateCache[id] = state }
    }

    private func writeGroup(_ key: String, resolved: Bool, caching: Bool = true) {
        let descriptor = FetchDescriptor<CompareGroupResolution>(predicate: #Predicate { $0.groupKey == key })
        let existing = (try? context.fetch(descriptor)) ?? []
        if resolved {
            if existing.isEmpty { context.insert(CompareGroupResolution(groupKey: key)) }
            if caching { resolvedGroupCache.insert(key) }
        } else {
            existing.forEach(context.delete)
            if caching { resolvedGroupCache.remove(key) }
        }
    }

    private func writeMonth(_ monthKey: String, sorted: Bool, at: Date, caching: Bool = true) {
        let descriptor = FetchDescriptor<MonthSortMeta>(predicate: #Predicate { $0.monthKey == monthKey })
        if let existing = try? context.fetch(descriptor).first {
            existing.manuallyMarkedSorted = sorted
            existing.updatedAt = at
        } else {
            let meta = MonthSortMeta(monthKey: monthKey, manuallyMarkedSorted: sorted)
            meta.updatedAt = at
            context.insert(meta)
        }
        guard caching else { return }
        if sorted {
            manuallySortedMonths.insert(monthKey)
        } else {
            manuallySortedMonths.remove(monthKey)
        }
    }

    /// A trim of an album video. Kept only in the journal; the listing brings it back.
    func saveAlbumTrim(_ trim: RemoteTrim, albumId: String, mediaKey: String) throws {
        try requireImport()
        try journal?.append([.albumTrim(albumId: albumId, mediaKey: mediaKey,
                                        startSec: trim.startSec, endSec: trim.endSec)])
    }

    func decideAlbum(_ decision: RemoteDecision?, albumId: String, mediaKey: String) throws {
        try setStates([Mark(id: Self.albumItemID(albumId, mediaKey),
                            state: Self.sortState(forDecision: decision?.rawValue),
                            monthKey: Self.remoteMonthKeyPrefix + albumId)])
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
        do { try context.save() } catch { saveError = "Album marks: \(error)" }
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

    private func monthDraft(_ monthKey: String, sorted: Bool) -> JournalDraft {
        .swipe(itemId: EventJournal.monthItemPrefix + monthKey, monthKey: monthKey,
               state: sorted ? "sorted" : "unsorted")
    }

    func setMonthManuallySorted(_ sorted: Bool, monthKey: String) throws {
        try commit([monthDraft(monthKey, sorted: sorted)]) {
            writeMonth(monthKey, sorted: sorted, at: Date(), caching: false)
        }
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
    func markMonthUnsorted(monthKey: String, assets: [PHAsset]) throws {
        let reset = assets.filter {
            let state = stateCache[$0.localIdentifier] ?? .unsorted
            return state != .unsorted && state != .deleted
        }.map { Self.mark(.unsorted, for: $0, monthKey: monthKey) }
        try commit([monthDraft(monthKey, sorted: false)]) {
            writeMonth(monthKey, sorted: false, at: Date(), caching: false)
        }
        manuallySortedMonths.remove(monthKey)
        try setStates(reset)
        // stateCache is not @Published, so without this a month whose flag was
        // never set would stay stuck on its stale "Sorted" label.
        objectWillChange.send()
    }

    // MARK: Compare group resolution

    func isGroupResolved(_ groupKey: String) -> Bool {
        resolvedGroupCache.contains(groupKey)
    }

    func markGroupResolved(_ groupKey: String) throws {
        try setStates([], resolvedGroups: [groupKey])
    }

    /// Inverse of `markGroupResolved` — for undoing a Compare confirm, so the
    /// group goes back to offering its "Compare" pill. `isGroupResolved` reads
    /// only the cache, so both the row and the cache entry must go.
    func unresolveGroup(_ groupKey: String) throws {
        try setStates([], unresolvedGroups: [groupKey])
    }
}
