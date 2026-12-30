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
        VStack(spacing: 6) {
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
                .foregroundStyle(.black)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.orange))
                .allowsHitTesting(false)
            case .serverQueued(let count, let waitMs, let isStuck):
                HStack(spacing: 8) {
                    Image(systemName: isStuck ? "clock.badge.exclamationmark" : "arrow.triangle.2.circlepath")
                    Text(Self.serverQueuedText(count: count, waitMs: waitMs))
                }
                .font(.caption.bold())
                .foregroundStyle(isStuck ? .black : .white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Capsule().fill(isStuck ? Color.orange : Color(white: 0.25).opacity(0.95)))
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
/// without anything changing. `compact` (the deck's top row) is a circle with the
/// number on its corner: a pill there grows with the count and runs into the title.
struct NotBackedUpPill: View {
    @ObservedObject var journal: EventJournal
    var compact = false
    @State private var showingList = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { context in
            // Lazy: parsing every date on each tick takes 400 ms at 10,000 waiting.
            let waiting = journal.waiting().lazy.map { EventJournal.date(fromISO: $0.at) ?? .distantPast }
            if let label = BackupBannerLogic.label(
                waiting: waiting, unsupplied: journal.unsupplied, problems: journal.problems.count, now: context.date
            ) {
                let number = BackupBannerLogic.count(waiting: waiting, unsupplied: journal.unsupplied, now: context.date)
                    ?? journal.problems.count
                Button { showingList = true } label: {
                    Group {
                        if compact {
                            Image(systemName: "exclamationmark.icloud")
                                .frame(width: 32, height: 32)
                                .background(Circle().fill(Color.orange))
                                // Trailing edge fixed, so more digits grow over the circle, never toward the title.
                                .overlay(alignment: .topTrailing) {
                                    Text("\(number)")
                                        .font(.caption2.bold())
                                        .fixedSize()
                                        .padding(.horizontal, 4)
                                        .background(Capsule().fill(.white))
                                        .offset(x: 4, y: -6)
                                }
                        } else {
                            Label(label, systemImage: "exclamationmark.icloud")
                                .labelStyle(.titleAndIcon)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(Color.orange)
                                    .shadow(color: .black.opacity(0.4), radius: 6, y: 2))
                        }
                    }
                    .font(.caption.bold())
                    .foregroundStyle(.black)
                    // Extra tap height goes above, so the gap to the banner below stays put.
                    .frame(minWidth: 44, minHeight: 44, alignment: compact ? .center : .bottom)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(label)
                .accessibilityIdentifier(compact ? "deck.notBackedUp" : "notBackedUpBanner")
            }
        }
        .fixedSize()
        .sheet(isPresented: $showingList) { NotBackedUpList(journal: journal) }
    }
}

/// What is still on the phone only, and what the server said it could not take.
struct NotBackedUpList: View {
    @ObservedObject var journal: EventJournal
    @Environment(\.dismiss) private var dismiss
    @State private var sending = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Not backed up")
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    sending = true
                    Task {
                        await journal.drain(ignoreBackoff: true)
                        sending = false
                    }
                } label: {
                    Group {
                        if sending {
                            ProgressView().tint(.white)
                        } else {
                            icon("arrow.clockwise")
                        }
                    }
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(Color(white: 0.18)))
                }
                .disabled(sending)
                .accessibilityLabel("Send now")
                Button { dismiss() } label: {
                    icon("xmark")
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(Color(white: 0.18)))
                }
                .accessibilityLabel("Close")
            }
            .padding(.horizontal)
            .padding(.vertical, 12)
            list
        }
        .background(Color.black.ignoresSafeArea())
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.white)
    }

    private var list: some View {
        let waiting = journal.waiting()
        return List {
            if !journal.problems.isEmpty {
                Section("Problems") {
                    ForEach(journal.problems) { Text($0.reason) }
                }
            }
            if journal.choicesWithoutPhoto > 0 {
                HStack {
                    Text("No photo")
                    Spacer()
                    Text("\(journal.choicesWithoutPhoto)")
                        .foregroundStyle(.secondary)
                }
            }
            if !waiting.isEmpty || journal.unsupplied > 0 {
                Section("Waiting") {
                    if journal.unsupplied > 0 {
                        Text("\(journal.unsupplied) missing from server")
                    }
                    ForEach(waiting, id: \.eventId) { event in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Self.title(event))
                            if let date = EventJournal.date(fromISO: event.at) {
                                Text(date, format: .dateTime.month().day().hour().minute())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        // The cards share the header's side margins.
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .accessibilityIdentifier("notBackedUpList")
    }

    /// The choice and what it was about: "Keep · Dec 5, 2024, 3:42 PM", or
    /// "Keep · Dec 2024" for a photo without a date. The photo's own time is
    /// what tells 40 keeps from one month apart.
    static func title(_ event: JournalEvent) -> String {
        let album = event.albumId.map { $0 == RemoteAlbumService.oliverAlbumId ? RemoteDeckStyle.titleText : $0 } ?? ""
        switch event.kind {
        case .swipe:
            let choice: String
            switch event.state {
            case "kept": choice = "Keep"
            case "skipped": choice = "Skip"
            case "markedForDelete": choice = "Delete"
            case "deleted": choice = "Deleted"
            case "sorted": choice = "Month sorted"
            case "unsorted": choice = event.itemId?.hasPrefix(EventJournal.monthItemPrefix) == true ? "Month unsorted" : "Undo"
            default: choice = event.state ?? "?"
            }
            let taken = event.asset?.creationDate.flatMap(EventJournal.date(fromISO:))
            return "\(choice) · \(taken.map(photoTime) ?? monthName(event.monthKey ?? ""))"
        case .group:
            return event.resolved == true ? "Group compared" : "Group reopened"
        case .albumDecision:
            let choice = event.decision == "keep" ? "Keep" : event.decision == "skip" ? "Skip" : "Undo"
            return "\(choice) · \(album)"
        case .albumTrim:
            return "Trim · \(album)"
        }
    }

    private static func photoTime(_ date: Date) -> String {
        let out = DateFormatter()
        out.locale = Locale(identifier: "en_US_POSIX")
        out.dateFormat = "MMM d, yyyy, h:mm a"
        return out.string(from: date)
    }

    /// "2024-12" as "Dec 2024"; anything else as it is.
    private static func monthName(_ key: String) -> String {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM"
        guard let date = parser.date(from: key) else { return key }
        let out = DateFormatter()
        out.locale = parser.locale
        out.dateFormat = "MMM yyyy"
        return out.string(from: date)
    }
}
