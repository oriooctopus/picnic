import SwiftUI

private struct YearGroup: Identifiable {
    let year: Int
    let months: [MonthBucket]
    var id: Int { year }
}

struct MyLifeView: View {
    @EnvironmentObject var appState: AppState
    @State private var scrollProxy: ScrollViewProxy?
    @State private var showScrollTop = false
    @State private var selectedMonth: MonthBucket?
    @State private var showDownload = false
    /// Cold-launch resume into the remote album deck (see AutoOpenTarget).
    @State private var resumeRemoteAlbumId: String?
    /// Offline mode (see `OfflineMode`): the deck's persisted offline-only flag,
    /// read through @AppStorage so a toggle flipped inside a deck's popover
    /// updates this grid too.
    @AppStorage(DeckViewModel.offlineOnlyDefaultsKey) private var offlineOnly = false
    /// Mirror of `offlineDownloader.completed`: AppState does not forward the
    /// downloader's changes, so without this the filtered grid would not pick
    /// up months a running download finishes.
    @State private var downloaded: [String: OfflineDownloader.Quality] = [:]
    /// Mirror of `offlineScanner.availableIDs` / `isScanning`, same reason:
    /// photos found on the phone without going through the Download screen.
    @State private var onDevice: Set<String> = []
    @State private var isScanning = false
    @State private var showsChecking = true
    /// Mirror of `offlineScanner.progress`: unknown photos probed so far / total.
    @State private var sweepProgress: (done: Int, total: Int)?
    /// Bytes behind the offline-mode storage line (nil until first computed).
    @StateObject private var storageMeter = OfflineStorageMeter()

    /// Clears the floating tab-bar pill (see RootTabView.bottomBar): its
    /// capsule sits ~14pt vertical padding + ~20pt icon + 12pt bottom
    /// padding + the home-indicator safe area, so scrollable content needs
    /// at least that much bottom margin to avoid rendering behind it.
    private static let tabBarClearance: CGFloat = 110

    private var emptyReason: String {
        switch appState.photoLibrary.authorizationStatus {
        case .authorized:
            return "No photos in your library yet."
        case .limited:
            return "Picnic can only see the photos you selected. Grant full photo access in Settings to sort your whole library."
        case .denied, .restricted:
            return "Photo access is off. Turn it on in Settings to sort your library."
        case .notDetermined:
            return "Waiting for photo access…"
        @unknown default:
            return "Photo access unavailable."
        }
    }

    /// Offline mode's view of the library: unsorted downloaded count per
    /// month key (`counts`, nil when offline mode is off, so every month shows
    /// with its usual count) and the ids behind those counts (for the storage
    /// line).
    private struct OfflineSnapshot {
        let counts: [String: Int]?
        let readyIDs: [String]
    }

    /// Builds the snapshot by walking every photo in the library (bridging
    /// each PHAsset's localIdentifier), so it is costly: body computes it
    /// ONCE per pass and hands it down. It used to be a computed property
    /// read inside the month ForEach, which re-walked the whole library once
    /// per month card on every body pass; with the grid re-rendering behind
    /// the deck on each swipe, that was the ~150 ms freeze the launch hang
    /// log showed between myLife.body and the next monthCard.body (Dec 2026).
    private func makeOfflineSnapshot() -> OfflineSnapshot {
        guard offlineOnly else { return OfflineSnapshot(counts: nil, readyIDs: []) }
        // One per body pass in the hang log; more means a per-card read crept back.
        HangRecorder.shared.mark("myLife.offlineSnapshot")
        let sortStore = appState.sortStore
        let months = appState.monthBuckets.map { (key: $0.key, ids: $0.assets.map(\.localIdentifier)) }
        let isMonthSorted: (String) -> Bool = { sortStore.isMonthManuallySorted($0) }
        let isUnsorted: (String) -> Bool = { sortStore.state(forID: $0) == .unsorted }
        let isDownloaded: (String) -> Bool = { downloaded[$0] != nil || onDevice.contains($0) }
        return OfflineSnapshot(
            counts: OfflineMode.readyCounts(months: months, isMonthSorted: isMonthSorted,
                                            isUnsorted: isUnsorted, isDownloaded: isDownloaded),
            readyIDs: OfflineMode.readyIDs(months: months, isMonthSorted: isMonthSorted,
                                           isUnsorted: isUnsorted, isDownloaded: isDownloaded)
        )
    }

    private func updateStorage() {
        guard offlineOnly else { return }
        HangRecorder.shared.mark("myLife.updateStorage")
        storageMeter.update(ids: makeOfflineSnapshot().readyIDs)
        HangRecorder.shared.mark("myLife.updateStorage.end")
    }

    /// `152 photos · 412 MB`. The count shows as soon as one is known (the
    /// stored on-device ids seed it at launch); only the size waits on its
    /// read, with a spinner in its place. "Checking" alone only while there is
    /// no count at all (empty store, first scan running). While the gallery
    /// sweep probes photos never checked before it reads
    /// `152 ready · checking gallery 40%` with a thin bar under it; the quiet
    /// re-verify of stored photos afterwards is not shown.
    private func offlineStorageLine(count: Int) -> some View {
        let sweeping = sweepProgress.flatMap { $0.total > 0 ? $0 : nil }
        let checking = showsChecking && count == 0 && sweeping == nil
        let countText = "\(count) photo\(count == 1 ? "" : "s")"
        let fraction = sweeping.map { Double($0.done) / Double($0.total) } ?? 0
        let text: String
        if let sweeping {
            text = "\(count) ready · checking gallery \(sweeping.done * 100 / sweeping.total)%"
        } else if checking {
            text = "Checking"
        } else if let bytes = storageMeter.bytes {
            text = "\(countText) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
        } else {
            text = countText
        }
        let sizePending = !checking && sweeping == nil && storageMeter.bytes == nil
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if checking || sweeping != nil { ProgressView().tint(.white) }
                Text(text)
                if sizePending { ProgressView().tint(.white) }
            }
            if sweeping != nil {
                Capsule().fill(.white.opacity(0.15))
                    .frame(height: 3)
                    .overlay(alignment: .leading) {
                        GeometryReader { geo in
                            Capsule().fill(.white.opacity(0.7)).frame(width: geo.size.width * fraction)
                        }
                    }
            }
        }
        .font(.subheadline)
        .foregroundStyle(.white.opacity(0.7))
        .padding(.horizontal)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityIdentifier("myLife.offlineStorage")
    }

    private func visibleBuckets(_ counts: [String: Int]?) -> [MonthBucket] {
        guard let counts else { return appState.monthBuckets }
        return appState.monthBuckets.filter { counts[$0.key] != nil }
    }

    private func groupedByYear(_ visible: [MonthBucket]) -> [YearGroup] {
        let grouped = Dictionary(grouping: visible, by: \.year)
        // Descending: most recent year/month first, oldest at the bottom.
        // Deliberately the OPPOSITE of the reference app (which runs
        // oldest-first) — an explicit, one-off product decision to diverge
        // from parity here.
        return grouped.keys.sorted(by: >).map { year in
            YearGroup(year: year, months: grouped[year]!.sorted { $0.month > $1.month })
        }
    }

    var body: some View {
        let _ = HangRecorder.shared.mark("myLife.body")
        // Computed once here, never per month card: see makeOfflineSnapshot.
        let offline = makeOfflineSnapshot()
        let visible = visibleBuckets(offline.counts)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    header
                        .id("top")
                        // The floating ↑ button's job is "let me get back to
                        // the header" — the header's own visibility is the
                        // one ground truth for whether that's needed, so
                        // drive showScrollTop directly off it scrolling in
                        // and out of the viewport rather than a separate
                        // pixel-offset threshold that can drift out of sync.
                        .onAppear { showScrollTop = false }
                        .onDisappear { showScrollTop = true }

                    if offlineOnly { offlineStorageLine(count: offline.readyIDs.count) }

                    // An empty grid has two very different causes and the
                    // user can act on only one of them, so say which it is
                    // rather than showing bare black.
                    if appState.monthBuckets.isEmpty {
                        Text(emptyReason)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.7))
                            .padding(.horizontal)
                            .accessibilityIdentifier("myLife.emptyReason")
                    } else if offlineOnly && visible.isEmpty {
                        HStack(spacing: 8) {
                            if isScanning { ProgressView().tint(.white) }
                            Text(isScanning ? "Checking" : "Nothing downloaded")
                        }
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.7))
                        .padding(.horizontal)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier(isScanning ? "myLife.offlineChecking" : "myLife.offlineEmpty")
                    }

                    ForEach(groupedByYear(visible)) { entry in
                        Text(String(entry.year))
                            .font(.title2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal)
                            .transition(.opacity)

                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                            ForEach(entry.months) { month in
                                MonthCardView(sortStore: appState.sortStore, downloader: appState.offlineDownloader, scans: appState.reconcileScans, month: month,
                                              offlineCount: offline.counts?[month.key])
                                    .environmentObject(appState)
                                    .onTapGesture { selectedMonth = month }
                                    .transition(.opacity)
                            }
                        }
                        .padding(.horizontal)
                    }

                    Color.clear.frame(height: 1).id("bottom")
                }
                // Months the sweep adds fade in instead of popping (the cards
                // carry `.transition(.opacity)`); keyed on the visible month
                // ids so count-only updates stay unanimated.
                .animation(.easeIn(duration: 0.3), value: visible.map(\.id))
            }
            // Keep the top row clear of the status bar and the bottom row
            // clear of the floating tab-bar pill (defect A) without
            // disturbing the ScrollViewReader's own offset math the way
            // extra padding inside the LazyVStack would.
            .contentMargins(.top, 4, for: .scrollContent)
            .contentMargins(.bottom, Self.tabBarClearance, for: .scrollContent)
            .onAppear {
                HangRecorder.shared.mark("myLife.onAppear")
                scrollProxy = proxy
                appState.refreshMonths()
                autoOpenLatestMonthIfNeeded()
            }
            // monthBuckets fills in whenever PhotoKit answers (authorization
            // resolves after this view's onAppear on a cold launch), and on
            // CI the first answer is the simulator's stock photos, before
            // seeding — so watch both signals rather than either alone.
            .onChange(of: appState.monthBuckets.map(\.id)) { _, _ in autoOpenLatestMonthIfNeeded() }
            .onChange(of: appState.isSeeding) { _, _ in autoOpenLatestMonthIfNeeded() }
            .onReceive(appState.offlineDownloader.$completed) { downloaded = $0 }
            .onReceive(appState.offlineScanner.$availableIDs) { onDevice = $0 }
            .onReceive(appState.offlineScanner.$isScanning) { isScanning = $0 }
            .onReceive(appState.offlineScanner.$showsChecking) { showsChecking = $0 }
            .onReceive(appState.offlineScanner.$progress) { sweepProgress = $0 }
            .onAppear { updateOfflineScan() }
            .onChange(of: offlineOnly) { _, _ in updateOfflineScan(); updateStorage() }
            .onChange(of: offline.readyIDs.count) { _, _ in updateStorage() }
            .onChange(of: isScanning) { _, _ in updateStorage() }
            .onChange(of: appState.monthBuckets.map(\.id)) { _, _ in updateOfflineScan() }
        }
        .overlay(alignment: .bottom) {
            if showScrollTop {
                Button {
                    withAnimation { scrollProxy?.scrollTo("top", anchor: .top) }
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.black)
                        .frame(width: 52, height: 52)
                        .background(Circle().fill(.white))
                }
                .padding(.bottom, Self.tabBarClearance)
            }
        }
        .fullScreenCover(item: $selectedMonth) { month in
            DeckView(viewModel: DeckViewModel(
                month: month,
                sortStore: appState.sortStore,
                photoLibrary: appState.photoLibrary,
                mirrorQueue: appState.mirrorQueue,
                // The same set the offline snapshot is built from: a month the grid
                // shows in offline mode opens with those photos already there.
                knownOnDevice: onDevice.union(downloaded.keys)
            ))
            .environmentObject(appState)
            .environmentObject(appState.outfitLog)
            .onDisappear { appState.refreshMonths() }
        }
        // Second, independent cover for the reconcile review screen — the
        // deck cover above is bound to $selectedMonth, this one to
        // AppState.reconcileMonth, so the two can't collide. Both are
        // fullScreenCover(item:) on the same view; iOS 17 presents whichever
        // binding becomes non-nil, and dismissing sets it back to nil.
        .fullScreenCover(item: $appState.reconcileMonth) { month in
            ReconcileReviewView(month: month)
                .environmentObject(appState)
        }
        // The cover lives on its own background view: two fullScreenCover
        // modifiers on the SAME view silently collapse into one in SwiftUI.
        .background(
            Color.clear.fullScreenCover(item: Binding(
                get: { resumeRemoteAlbumId.map(RemoteAlbumResume.init) },
                set: { resumeRemoteAlbumId = $0?.albumId }
            )) { resume in
                RemoteAlbumDeckCover(service: RemoteAlbumService.service(albumId: resume.albumId))
                    .environmentObject(appState)
            }
        )
        // Same own-background-view rule as above.
        .background(
            Color.clear.fullScreenCover(isPresented: $showDownload) {
                OfflineDownloadView(downloader: appState.offlineDownloader)
                    .environmentObject(appState)
            }
        )
        .background(Color.black.ignoresSafeArea())
    }

    private struct RemoteAlbumResume: Identifiable {
        let albumId: String
        var id: String { albumId }
    }

    /// Cold launch reopens whichever month the user last swiped in (so
    /// picking up a half-sorted month resumes it), falling back to the
    /// newest month (monthBuckets is already newest-first) the first time
    /// there's no swipe history yet. Waits for seeding to finish so CI
    /// doesn't open whichever stock simulator month PhotoKit reported first.
    private func autoOpenLatestMonthIfNeeded() {
        guard !appState.hasAutoOpenedLatestMonth,
              !appState.skipAutoOpenDeck,
              !appState.isSeeding,
              let target = AutoOpenTarget.resolve(
                // All months, even in offline mode: the on-device scan may not
                // have reached the last-swiped month yet at launch, and the deck
                // applies the offline filter itself once open.
                lastSwipedKey: appState.sortStore.lastSwipedMonthKey, buckets: appState.monthBuckets
              ) else { return }
        appState.hasAutoOpenedLatestMonth = true
        HangRecorder.shared.mark("autoOpen \(target)")
        // No slide-up: the deck should read as the screen the app opened on.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            switch target {
            case .remoteAlbum(let albumId): resumeRemoteAlbumId = albumId
            case .month(let month): selectedMonth = month
            }
        }
    }

    /// Runs the on-device scan while offline mode is on (it skips photos it
    /// already checked, so re-running after a deck closes only probes new
    /// unsorted items), and stops it when the mode is turned off.
    private func updateOfflineScan() {
        guard offlineOnly else { appState.offlineScanner.stop(); return }
        let sortStore = appState.sortStore
        appState.offlineScanner.scan(
            months: appState.monthBuckets,
            isMonthSorted: { sortStore.isMonthManuallySorted($0) },
            isUnsorted: { sortStore.state(for: $0) == .unsorted }
        )
    }

    private var header: some View {
        HStack {
            Text("My life")
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(.white)
            Spacer()
            HStack(spacing: 12) {
                OfflineModeButton(isOn: $offlineOnly, isScanning: isScanning)
                DownloadHeaderButton(downloader: appState.offlineDownloader) { showDownload = true }
            }
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }
}

/// Header toggle for offline mode: grey chip when off, green when on, with a
/// spinner while the on-device scan is still running.
private struct OfflineModeButton: View {
    @Binding var isOn: Bool
    /// Spinner in place of the icon while the on-device scan runs.
    var isScanning: Bool

    var body: some View {
        Button { isOn.toggle() } label: {
            Group {
                if isOn && isScanning {
                    ProgressView().tint(.black)
                } else {
                    Image(systemName: "icloud.slash")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(isOn ? .black : .white)
                }
            }
                .frame(width: 34, height: 34)
                .background(Circle().fill(isOn ? Color(red: 0.19, green: 0.82, blue: 0.345) : Color(white: 0.18)))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("myLife.offlineMode")
        .accessibilityLabel("Offline mode")
        .accessibilityValue(isOn ? "on" : "off")
    }
}
