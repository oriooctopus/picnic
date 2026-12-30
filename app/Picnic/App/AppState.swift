import SwiftUI
import Photos
import SwiftData
import BackgroundTasks

/// Root object wiring together PhotoKit access, local persistence, and the
/// mirror queue. Owned once by PicnicApp and injected as an EnvironmentObject.
@MainActor
final class AppState: ObservableObject {
    let photoLibrary = PhotoLibraryService()
    let sortStore: SortStore
    let journal: EventJournal
    /// Composition root of the durable job queues; see JobRuntime.
    let jobs: JobRuntime
    var mirrorQueue: MirrorQueueStore { jobs.mirrorQueue }
    var reconcileScans: ReconcileScanStore { jobs.reconcileScans }
    var reconcileConfirm: ReconcileConfirmStore { jobs.reconcileConfirm }
    var outfitLog: OutfitLogStore { jobs.outfitLog }
    var trimReplace: TrimReplaceStore { jobs.trimReplace }

    /// Bulk "Download for offline" run; see OfflineDownloader. Constructed at
    /// the end of init, after the debug reset block.
    let offlineDownloader: OfflineDownloader
    let offlineDownloadBackground: OfflineDownloadBackground
    /// Photos known to be on the phone, persisted; shared by scanner and keeper.
    let onDeviceStore: OnDeviceStore
    /// On-device check behind My Life's offline mode; see OfflineMonthScanner.
    let offlineScanner: OfflineMonthScanner
    /// Keeps 300 unsorted photos at full quality on the phone; see OfflineKeeper.
    let offlineKeeper: OfflineKeeper
    /// Keeps the remote album's display images on the phone; see RemoteAlbumKeeper.
    let remoteAlbumKeeper = RemoteAlbumKeeper()

    @Published var monthBuckets: [MonthBucket] = []
    // Set by MonthCardView's "Clean up Google" context-menu button; MyLifeView
    // observes it and presents ReconcileReviewView via a second
    // fullScreenCover(item:). Dismissing that cover sets it back to nil.
    @Published var reconcileMonth: MonthBucket?
    // True from app init through the end of bootstrap()'s seeding work, for
    // any launch that requested a --seed-* stage. MyLifeView's one-shot
    // "scroll to the most recent month" reads this rather than just
    // "monthBuckets is non-empty" — see the comment below for why that
    // distinction is load-bearing. Computed synchronously in init(), not
    // inside bootstrap(): bootstrap's first suspension point is
    // `await photoLibrary.requestAuthorization()`, and MyLifeView's own
    // `.onAppear { appState.refreshMonths() }` can run before that await
    // ever resumes — setting this flag any later than init() reopens the
    // exact race it exists to close.
    @Published private(set) var isSeeding: Bool
    // Launch lands directly in the most recent month's deck (the common
    // case is "sort the newest photos", so skip the grid tap). One-shot per
    // process, and kept here rather than as MyLifeView @State because
    // RootTabView rebuilds MyLifeView on every tab switch — a view-local
    // flag would re-open the deck each time the user came back to My Life.
    var hasAutoOpenedLatestMonth = false
    // Debug-only, UI-test-only: most walkthrough tests script their own
    // navigation from the grid and would otherwise have to dismiss the
    // auto-opened deck first. The one test that covers the auto-open itself
    // launches WITHOUT this flag.
    let skipAutoOpenDeck: Bool

    #if DEBUG
    /// UI-test only (`--check-resource-sizes`): "ok:N" when every one of N real
    /// library assets reports a non-zero PHAssetResource file size.
    @Published private(set) var debugResourceSizeCheck: String?
    #endif

    private let modelContext: ModelContext

    init() {
        modelContext = ModelContext(PersistenceController.container)
        // LOAD-BEARING ORDERING: sortStore/mirrorQueue are constructed AFTER
        // the debug reset block below, not here. SortStore.init eagerly reads
        // every AssetSortRecord into its in-memory `stateCache`, and
        // `state(for:)` serves exclusively from that cache — so constructing
        // it first made --reset-sort-state delete the SwiftData rows while
        // the app went on reporting the deleted marks from memory for the
        // rest of the launch. The reset looked like a no-op and two tests
        // (test29/test30) failed on a "clean" store that wasn't clean.
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        isSeeding = args.contains("--seed-library") || args.contains("--seed-large-month")
        skipAutoOpenDeck = args.contains("--skip-auto-open-deck")
        // Debug-only, UI-test-only: DeckViewModel.hideSorted is backed by a
        // UserDefaults key that survives both app relaunches and — since the
        // simulator's defaults plist isn't wiped between test methods — every
        // earlier test in the same CI run. Tests that need a known starting
        // state (rather than reading and branching on whatever the previous
        // test method left behind) launch with this argument to clear it
        // before anything reads it. Must run before any DeckViewModel is
        // constructed, hence here in init() rather than in bootstrap().
        if args.contains("--reset-hide-sorted") {
            UserDefaults.standard.removeObject(forKey: DeckViewModel.hideSortedDefaultsKey)
            UserDefaults.standard.removeObject(forKey: DeckViewModel.hideScreenshotsDefaultsKey)
        }
        // Same persistence story for offline-only mode: left on by one test it
        // would hide every undownloaded item from all later tests' decks.
        // A card with a warm copy counts as on the phone, so a simulated iCloud
        // state is only real with none: an earlier UI test in the same install
        // (BackupBannerUITests) otherwise leaves copies that hide it.
        // Cleared here, before any --prewarm-library run in bootstrap().
        let simulatesICloud = ThumbnailLoader.simulateUndownloaded || ThumbnailLoader.simulateICloudLowRes
            || ThumbnailLoader.simulateICloudDownloading
        if args.contains("--clear-warm-copies") || simulatesICloud { WarmThumbCache.removeAll() }
        if args.contains("--reset-offline-only") {
            UserDefaults.standard.removeObject(forKey: DeckViewModel.offlineOnlyDefaultsKey)
        }
        // Loaded-only defaults ON, which would hide every not-yet-probed card in
        // the seeded UI tests; they start with it off unless they pass --loaded-only.
        if args.contains("--seed-library") || args.contains("--seed-large-month") || args.contains("--seed-remote-album") {
            UserDefaults.standard.set(args.contains("--loaded-only"), forKey: DeckViewModel.loadedOnlyDefaultsKey)
        }
        // Same persistence story for the offline download settings and its
        // completed-ids file; must run before OfflineDownloader is constructed.
        if args.contains("--reset-offline-download") {
            OfflineDownloader.reset()
        }
        // Debug-only, UI-test-only: unlike hideSorted's single UserDefaults
        // key, actual sort progress (kept/markedForDelete marks, per-month
        // "manually sorted" flags, and resolved compare-group choices) lives
        // in SwiftData and persists across relaunch() within a test run —
        // same as the simulator not wiping UserDefaults, the SwiftData store
        // isn't reset between test methods either. Tests whose assertions
        // require starting from a genuinely clean sort state (e.g. counting
        // unsorted photos) were breaking when an earlier test method in the
        // same CI run legitimately left marks behind. Must run BEFORE
        // SortStore is constructed — see the ordering comment above; running
        // it afterwards silently does nothing observable.
        if args.contains("--reset-sort-state") {
            for record in (try? modelContext.fetch(FetchDescriptor<AssetSortRecord>())) ?? [] {
                modelContext.delete(record)
            }
            for meta in (try? modelContext.fetch(FetchDescriptor<MonthSortMeta>())) ?? [] {
                modelContext.delete(meta)
            }
            for resolution in (try? modelContext.fetch(FetchDescriptor<CompareGroupResolution>())) ?? [] {
                modelContext.delete(resolution)
            }
            try? modelContext.save()
            // Simulator UserDefaults survive relaunch() same as hideSorted's key
            // above — an earlier test's swipe would otherwise pin later tests'
            // auto-open to a stale month instead of the calendar-latest one.
            UserDefaults.standard.removeObject(forKey: SortStore.lastSwipedMonthKeyDefaultsKey)
        }
        // Debug-only, UI-test-only: logged-outfit marks persist in SwiftData
        // across relaunch (that is what the persistence test proves), so the
        // test's first launch clears them to start from a known state.
        if args.contains("--reset-outfit-log") {
            for job in (try? modelContext.fetch(FetchDescriptor<OutfitImportJob>())) ?? [] {
                modelContext.delete(job)
            }
            try? modelContext.save()
        }
        #else
        isSeeding = false
        skipAutoOpenDeck = false
        #endif
        // Constructed here, after the reset block above — see the
        // LOAD-BEARING ORDERING comment at the top of init().
        #if DEBUG
        // UI tests must never hit the real server, and a reset must also
        // forget the journal (before SortStore init, or the old-file import
        // would re-add the marks).
        if args.contains("--reset-sort-state") {
            EventJournal.deleteFiles()
            LegacySources.deleteAppFiles()
        }
        let seeded = args.contains("--seed-library")
        if args.contains("--seed-backup-mix") { BackupMixSeed.writeUnreadableHistory() }
        let journal = seeded
            ? EventJournal(send: EventJournal.fakeSend(offline: args.contains("--offline-events")))
            : EventJournal()
        sortStore = SortStore(context: modelContext, journal: journal, legacy: seeded ? .none : .app)
        #else
        let journal = EventJournal()
        sortStore = SortStore(context: modelContext, journal: journal, legacy: .app)
        #endif
        self.journal = journal
        #if DEBUG
        BackupMixSeed.apply(args.contains("--seed-backup-mix"), journal: journal, context: modelContext)
        // UI-test mode (every UI test launches with --seed-library) must never
        // reach the real Outfits server: inject an uploader (and un-log) that just succeeds.
        // Same for trim replacements (POST /replace would reach the real mirror).
        if args.contains("--seed-library") {
            jobs = JobRuntime(
                context: modelContext, pathSource: NetworkPathWatcher(), outfitUpload: { _ in }, outfitRemove: { _ in },
                trimReplace: TrimReplaceStore(upload: { _, _ in }), eventJournal: journal
            )
        } else {
            jobs = JobRuntime(context: modelContext, pathSource: NetworkPathWatcher(), eventJournal: journal)
        }
        #else
        jobs = JobRuntime(context: modelContext, pathSource: NetworkPathWatcher(), eventJournal: journal)
        #endif
        offlineDownloader = OfflineDownloader()
        offlineDownloadBackground = OfflineDownloadBackground(downloader: offlineDownloader)
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--reset-offline-download") { OnDeviceStore.resetNegatives() }
        #endif
        #if DEBUG
        if ThumbnailLoader.simulateSlowProbe { OnDeviceStore.resetAll() }
        #endif
        let store = OnDeviceStore()
        onDeviceStore = store
        offlineScanner = OfflineMonthScanner(store: store)
        offlineKeeper = OfflineKeeper(store: store)
        // The scanner's verified set is the one answer to "is it on the phone";
        // the downloader feeds it and is corrected by it (see `forget`).
        jobs.drainCoordinator.onRestored = { [offlineDownloader] in offlineDownloader.resumeIfInterrupted() }
        offlineDownloader.onDownloaded = { [offlineScanner] in offlineScanner.markAvailable($0) }
        offlineScanner.onMissing = { [offlineDownloader] in offlineDownloader.forget($0) }
    }

    func bootstrap() async {
        HangRecorder.shared.mark("bootstrap.start")
        defer { HangRecorder.shared.mark("bootstrap.end") }
        // The job-side sequence (listen for network, settle armed jobs, first
        // drain, or just allow foreground drains without photo access) lives in
        // JobRuntime.bootstrap, which is tested; only the library work is here.
        await jobs.bootstrap(
            requestAuthorization: { [photoLibrary, sortStore] in
                await photoLibrary.requestAuthorization()
                // Merge what the server holds, once per launch, after the access
                // prompt: matching another phone's choices reads the library. Off
                // the launch path (a fetch timeout must not delay the UI).
                // UI tests skip it: their fake has nothing to give back.
                if !ProcessInfo.processInfo.arguments.contains("--seed-library") {
                    Task {
                        await sortStore.restoreFromServer()
                        await sortStore.describeChoices()
                    }
                }
                return photoLibrary.authorizationStatus
            },
            settleLibrary: { [self] in await settleLibrary() }
        )
    }

    /// Seeding (debug) and the first month load, once photo access is granted.
    private func settleLibrary() async {
        #if DEBUG
        // Debug-only seed path for the visual-walk CI job — never compiled
        // into the ad-hoc/Release build. See SeedLibrary.swift.
        //
        // isSeeding matters here because the CI simulator's PhotoKit library
        // is not actually empty at launch — Simulator ships a handful of
        // built-in stock photos (dated across scattered past years, e.g.
        // 2009/2011/2012/2018) — so the very first refreshMonths() call
        // already returns a few non-empty month buckets, well before any of
        // our seeding has run. MyLifeView's initial-scroll-to-bottom is
        // one-shot (hasScrolledToInitialBottom): if it fires on that
        // premature, stock-only bucket list, it never fires again, and the
        // view stays anchored wherever that short list happened to render
        // (which looked identical to "scrolled to top", since 4 stock months
        // fit on one screen with room to spare). Everything seeded
        // afterwards — including the base seed's small control month,
        // monthCard.2025-05 — then sits below the fold forever, outside the
        // LazyVGrid's realized range, invisible to accessibility no matter
        // how long a test waits for it. isSeeding lets MyLifeView tell "real
        // content, seeding done" apart from "PhotoKit answered with whatever
        // was already on the sim". Confirmed via run 31148040886's
        // sim-recording: the frame at the point of failure shows exactly
        // the stock 2009/2011/2012/2018 months, not the seeded ones.
        let willSeed = ProcessInfo.processInfo.arguments.contains("--seed-library")
        let willSeedLargeMonth = ProcessInfo.processInfo.arguments.contains("--seed-large-month")
        if willSeed {
            do {
                try await SeedLibrary.seedIfNeeded()
            } catch {
                print("SeedLibrary: seeding failed: \(error)")
            }
        }
        refreshMonths()
        if ProcessInfo.processInfo.arguments.contains("--check-resource-sizes") {
            let assets = PHAsset.fetchAssets(with: .image, options: nil)
            var sizes: [Int64] = []
            assets.enumerateObjects { asset, _, _ in sizes.append(BestPhotoResolver.fileSize(for: asset)) }
            debugResourceSizeCheck = !sizes.isEmpty && sizes.allSatisfy { $0 > 0 } ? "ok:\(sizes.count)" : "bad:\(sizes)"
        }
        // Opt-in: only the deck perf test wants a month large enough for
        // per-asset work to be measurable.
        if willSeedLargeMonth {
            do {
                try await SeedLibrary.seedLargeMonthIfNeeded()
            } catch {
                print("SeedLibrary: large-month seeding failed: \(error)")
            }
            refreshMonths()
        }
        // UI-test only: put every seeded photo's screen-width copy in
        // WarmThumbCache before the grid appears, so a deck card's warm copy
        // exists when it loads (the real warm-up races the first card).
        if ProcessInfo.processInfo.arguments.contains("--prewarm-library") {
            await ThumbnailLoader.warmCache(for: monthBuckets.flatMap(\.assets))
        }
        isSeeding = false
        #else
        refreshMonths()
        #endif
    }

    func refreshMonths() {
        HangRecorder.shared.mark("refreshMonths.start")
        let fetched = photoLibrary.fetchMonthBuckets()
        HangRecorder.shared.mark("refreshMonths.fetched \(fetched.reduce(0) { $0 + $1.assets.count })")
        monthBuckets = fetched
        HangRecorder.shared.mark("refreshMonths.published")
        updateOfflineDownloader()
        HangRecorder.shared.mark("refreshMonths.downloaderUpdated")
        // Months changed (launch, a deck closed after sorting): the unsorted
        // pool may have shrunk below the keeper's target.
        restartOfflineKeeper()
        HangRecorder.shared.mark("refreshMonths.end")
    }

    /// Hands the downloader the current months; also resumes a run the OS interrupted.
    private func updateOfflineDownloader() {
        // Also runs after every deck dismissal (MyLifeView), so the download
        // plan's unsorted lists follow what was just sorted.
        let paceCutoff = Date().addingTimeInterval(-Double(OfflineDownloadPlan.paceWindowDays) * 86_400)
        offlineDownloader.update(
            months: OfflineDownloadPlan.months(
                from: monthBuckets,
                isMonthSorted: { [sortStore] in sortStore.isMonthManuallySorted($0) },
                isUnsorted: { [sortStore] in sortStore.state(forID: $0) == .unsorted }),
            pace: OfflineDownloadPlan.pace(timestamps: sortStore.sortTimestamps(since: paceCutoff))
        )
    }

    /// (Re)starts the offline keeper over the current months; a no-op while the
    /// app is not active (the keeper checks).
    func restartOfflineKeeper() {
        offlineKeeper.start(
            months: monthBuckets,
            isMonthSorted: { [sortStore] in sortStore.isMonthManuallySorted($0) },
            isUnsorted: { [sortStore] in sortStore.state(for: $0) == .unsorted },
            onAvailable: { [offlineScanner] in offlineScanner.markAvailable($0) })
        // Same trigger for the remote album's images (own listing, own cache).
        remoteAlbumKeeper.start(service: RemoteAlbumService.oliverAlbum,
                                isUnsorted: { [sortStore] in sortStore.state(forID: $0) == .unsorted })
    }

    /// The BGProcessingTask body. The app may have been launched in the
    /// background with no UI, so bootstrap never ran: load the months directly
    /// (not `refreshMonths`, whose keeper restart is foreground-only) and run
    /// the keeper until it is done or iOS expires the task.
    func refillOfflinePhotosInBackground(_ task: BGProcessingTask) async {
        OfflineKeeperBackground.schedule()
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            print("OfflineKeeperBackground: photo access is \(status.rawValue), nothing to refill")
            task.setTaskCompleted(success: false)
            return
        }
        var completed = false
        let finish = { (success: Bool) in
            guard !completed else { return }
            completed = true
            task.setTaskCompleted(success: success)
        }
        task.expirationHandler = { [offlineKeeper, remoteAlbumKeeper] in
            Task { @MainActor in
                offlineKeeper.stop()
                remoteAlbumKeeper.stop()
                finish(false)
            }
        }
        monthBuckets = photoLibrary.fetchMonthBuckets()
        let ranToEnd = await offlineKeeper.runInBackground(
            months: monthBuckets,
            isMonthSorted: { [sortStore] in sortStore.isMonthManuallySorted($0) },
            isUnsorted: { [sortStore] in sortStore.state(for: $0) == .unsorted },
            onAvailable: { [offlineScanner] in offlineScanner.markAvailable($0) })
        // After the photo pass: the remote images are the smaller job and need
        // no PhotoKit, but the local floor is what offline mode relies on.
        let remoteRanToEnd = await remoteAlbumKeeper.runInBackground(
            service: RemoteAlbumService.oliverAlbum,
            isUnsorted: { [sortStore] in sortStore.state(forID: $0) == .unsorted })
        // Then a Download run that was cut off, however large: the keeper above
        // stops at its 300-photo floor. Skipped once iOS has expired the task.
        if !completed {
            updateOfflineDownloader()
            await offlineDownloader.waitUntilStopped()
        }
        finish(ranToEnd && remoteRanToEnd)
    }
}

#if DEBUG
/// `--seed-backup-mix` (screenshots): one row of each kind waiting, then 120
/// from one month, one problem in the list, and a failed job so two banners stack.
@MainActor
enum BackupMixSeed {
    static func writeUnreadableHistory() {
        do { try Data("junk\n".utf8).write(to: EventJournal.defaultURL) } catch { fatalError("seed: \(error)") }
    }

    static func apply(_ seed: Bool, journal: EventJournal, context: ModelContext) {
        do {
            for job in try context.fetch(FetchDescriptor<ReconcileConfirmJob>())
            where job.googleIds == ["seed-backup-mix"] {
                context.delete(job)
            }
            if seed {
                context.insert(ReconcileConfirmJob(id: UUID(), month: "2024-12", googleIds: ["seed-backup-mix"],
                                                   phoneIndexes: [], phoneAssetIDs: [], status: "failed"))
                var drafts: [JournalDraft] = [
                    .swipe(itemId: "seed-a", monthKey: "2024-12", state: "kept"),
                    .swipe(itemId: "seed-b", monthKey: "2024-11", state: "markedForDelete"),
                    .albumDecision(albumId: RemoteAlbumService.oliverAlbumId, mediaKey: "m1", decision: "skip"),
                    .albumTrim(albumId: RemoteAlbumService.oliverAlbumId, mediaKey: "m1", startSec: 0, endSec: 2),
                    .group("seed-group", resolved: true),
                ]
                // One month sorted in a sitting: a three-digit count, and rows only the photo's time tells apart.
                let first = Calendar.current.date(from: DateComponents(year: 2024, month: 12, day: 5, hour: 15, minute: 42))!
                drafts += (0..<120).map { i in
                    .swipe(itemId: "seed-m\(i)", monthKey: "2024-12", state: "kept", asset: .init(
                        creationDate: EventJournal.isoString(first.addingTimeInterval(Double(i) * 60)),
                        pixelWidth: 100, pixelHeight: 100, mediaType: 1))
                }
                for i in drafts.indices { drafts[i].at = EventJournal.isoString(Date().addingTimeInterval(-60)) }
                try journal.append(drafts)
            }
            try context.save()
        } catch {
            fatalError("seed: \(error)")
        }
    }
}
#endif
