import SwiftUI

/// Mirror-sync health banner. Two distinct problems can each cause a "your
/// deletions aren't actually backed up yet" state, and this banner covers
/// both -- but never both at once, see MirrorBannerLogic.state():
///
/// - Device-side: a failed mirror POST is never silently dropped, it stays
///   visible via `pendingCount` until it drains (the badge deletion-safety
///   requires).
/// - Server-side: the POST succeeded, but the server's own auto-drain
///   hasn't mirrored the file yet. Shown whenever anything is queued (a
///   neutral progress pill), turning orange once the oldest job has waited
///   over an hour. MirrorClient used to
///   have exactly one method (`post`) and the app never read server state,
///   so this half was completely invisible on the phone -- 65 jobs sat
///   queued server-side for 43 hours with the app showing nothing. See
///   MirrorClient.fetchStatus() / MirrorQueueStore.serverStatus.
struct MirrorSyncBanner: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        // The stores are separate ObservableObjects, so the content view
        // observes them directly: reading `appState.mirrorQueue.pendingCount`
        // here would not re-render when the count changes (AppState does not
        // republish its children).
        MirrorSyncBannerContent(
            mirror: appState.mirrorQueue,
            reconcile: appState.reconcileConfirm,
            outfit: appState.outfitLog,
            journal: appState.journal,
            sortStore: appState.sortStore
        )
    }
}

/// What the banner shows and what its Retry/Discard buttons do, across all
/// three durable queues (mirror, Clean up Google, outfits). Separate from the
/// view so tests can check both the state and that each action reaches every store.
@MainActor
struct SyncBannerModel {
    let mirror: MirrorQueueStore
    let reconcile: ReconcileConfirmStore
    let outfit: OutfitLogStore

    var failedTotal: Int { mirror.failedCount + reconcile.failedCount + outfit.failedCount }

    var state: MirrorBannerState {
        MirrorBannerLogic.state(
            pendingCount: mirror.pendingCount,
            outfitPendingCount: outfit.pendingUploads,
            failedCount: failedTotal,
            lastError: mirror.lastError,
            serverQueuedCount: mirror.serverStatus?.counts.queued,
            oldestQueuedWaitMs: mirror.serverStatus?.autoDrain.oldestQueuedWaitMs
        )
    }

    /// Mirror and outfit retries start their own forced drain; reconcile's is awaited.
    func retryAll() async {
        mirror.retryFailed()
        outfit.retryFailed()
        await reconcile.retryFailed()
    }

    func discardAll() {
        mirror.discardFailed()
        outfit.discardFailed()
        reconcile.discardFailed()
    }
}

struct MirrorSyncBannerContent: View {
    @ObservedObject var mirror: MirrorQueueStore
    @ObservedObject var reconcile: ReconcileConfirmStore
    @ObservedObject var outfit: OutfitLogStore
    @ObservedObject var journal: EventJournal
    @ObservedObject var sortStore: SortStore
    @State private var showingFailedActions = false

    private var model: SyncBannerModel { SyncBannerModel(mirror: mirror, reconcile: reconcile, outfit: outfit) }
    private var state: MirrorBannerState { model.state }

    var body: some View {
        VStack {
            Spacer()
            NotBackedUpPill(journal: journal)
            switch state {
            case .none:
                EmptyView()
            case .failedJobs(let count):
                Button { showingFailedActions = true } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text("\(count) \(count == 1 ? "sync" : "syncs") failed · tap to retry or discard")
                    }
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.red.opacity(0.9)))
                }
                .accessibilityIdentifier("failedSyncBanner")
                .confirmationDialog(
                    "The server rejected \(count) \(count == 1 ? "sync" : "syncs")",
                    isPresented: $showingFailedActions, titleVisibility: .visible
                ) {
                    Button("Retry") { Task { await model.retryAll() } }
                    Button("Discard", role: .destructive) { model.discardAll() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Discard gives up: deleted photos will not be mirrored to Google.")
                }
            case .devicePending(let count, let outfitCount, let lastError):
                VStack(spacing: 2) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                        Text(Self.pendingText(count: count, outfitCount: outfitCount))
                    }
                    .font(.caption.bold())
                    if let lastError {
                        Text(lastError.prefix(80))
                            .font(.caption2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.orange.opacity(0.9)))
                .allowsHitTesting(false)
            case .serverQueued(let count, let waitMs, let isStuck):
                HStack(spacing: 8) {
                    Image(systemName: isStuck ? "clock.badge.exclamationmark" : "arrow.triangle.2.circlepath")
                    Text(Self.serverQueuedText(count: count, waitMs: waitMs))
                }
                .font(.caption.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Capsule().fill(isStuck ? Color.orange.opacity(0.9) : Color(white: 0.25).opacity(0.95)))
                .allowsHitTesting(false)
                .accessibilityIdentifier("serverQueuedBanner")
            }
        }
        // Failures that are not tied to a tap (import, restore, a cache write).
        .alert("Not saved", isPresented: Binding(
            get: { sortStore.saveError != nil },
            set: { if !$0 { sortStore.saveError = nil } }
        )) {
            Button("OK") { sortStore.saveError = nil }
        } message: {
            Text(sortStore.saveError ?? "")
        }
    }

    static func pendingText(count: Int, outfitCount: Int) -> String {
        var parts: [String] = []
        if count > 0 { parts.append("\(count) not yet mirrored") }
        if outfitCount > 0 { parts.append("\(outfitCount) \(outfitCount == 1 ? "outfit" : "outfits") not yet uploaded") }
        return parts.joined(separator: " · ")
    }

    static func serverQueuedText(count: Int, waitMs: Int) -> String {
        "\(count) deleting from Google · oldest \(formatWait(waitMs))"
    }

    // Minutes under an hour, whole hours after: the pill is a progress
    // readout now, so "0h" for every normal sub-hour wait would say nothing.
    static func formatWait(_ ms: Int) -> String {
        ms < 3_600_000 ? "\(ms / 60_000)m" : "\(ms / 3_600_000)h"
    }
}

/// "N not backed up", shown while the server has not named something sorted
/// more than ten seconds ago. Redrawn on a clock because an event becomes late
/// without anything changing.
private struct NotBackedUpPill: View {
    @ObservedObject var journal: EventJournal
    @State private var showingList = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { context in
            if let label = BackupBannerLogic.label(
                waiting: journal.waiting().compactMap { EventJournal.date(fromISO: $0.at) },
                unsupplied: journal.unsupplied, problems: journal.problems.count, now: context.date
            ) {
                Button { showingList = true } label: {
                    Label(label, systemImage: "icloud.slash")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.orange.opacity(0.9)))
                }
                .accessibilityIdentifier("notBackedUpBanner")
            }
        }
        .sheet(isPresented: $showingList) { NotBackedUpList(journal: journal) }
    }
}

/// What is still on the phone only, and what the server said it could not take.
struct NotBackedUpList: View {
    @ObservedObject var journal: EventJournal

    var body: some View {
        List {
            if !journal.problems.isEmpty {
                Section("Problems") {
                    ForEach(journal.problems) { Text($0.reason) }
                }
            }
            Section("Waiting") {
                ForEach(journal.waiting(), id: \.eventId) { event in
                    HStack {
                        Text(Self.label(event.kind))
                        Spacer()
                        if let date = EventJournal.date(fromISO: event.at) {
                            Text(date, format: .dateTime.month().day().hour().minute())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("notBackedUpList")
    }

    static func label(_ kind: JournalEvent.Kind) -> String {
        switch kind {
        case .swipe: "Swipe"
        case .group: "Group"
        case .albumDecision: "Album"
        case .albumTrim: "Trim"
        }
    }
}
