import SwiftUI
import Photos

struct MonthCardView: View {
    @EnvironmentObject var appState: AppState
    /// Observed directly: AppState doesn't forward SortStore's changes, so
    /// without this the context-menu sort toggles never redrew the card.
    @ObservedObject var sortStore: SortStore
    /// Observed so the downloaded badge follows what is verified on the phone:
    /// a Download run feeds it, and a probe that finds a photo evicted drops it.
    @ObservedObject var scanner: OfflineMonthScanner
    /// Observed so the card shows the ambient Clean up state.
    @ObservedObject var scans: ReconcileScanStore
    let month: MonthBucket
    /// Offline mode: unsorted items of this month that are downloaded, shown
    /// in place of the remaining count. nil when offline mode is off.
    var offlineCount: Int? = nil

    @State private var notSaved = false
    @State private var coverImage: UIImage?

    private var remainingCount: Int {
        max(0, month.assets.count - sortStore.addressedCount(for: month.assets))
    }

    private var isSorted: Bool {
        sortStore.isMonthManuallySorted(month.key) || (month.assets.isEmpty == false && remainingCount == 0)
    }

    /// Every unsorted photo of the month is on the device (screen size or better).
    /// Reads the scanner, not `OfflineDownloader.isDone`: that is a log of past
    /// downloads, and iOS evicting them afterwards left the badge on months with
    /// zero photos ready offline.
    private var isDownloaded: Bool {
        let ids = month.assets.filter { $0.mediaType == .image && sortStore.state(for: $0) == .unsorted }.map(\.localIdentifier)
        return !ids.isEmpty && ids.allSatisfy { scanner.availableIDs.contains($0) }
    }

    /// The seeded UI-test launches have no server: they open the review screen directly.
    private var seededReview: Bool {
        #if DEBUG
        ReconcileSeed.isEnabled || ReconcileSeed.isScanningEnabled
        #else
        false
        #endif
    }

    private var scanText: String? {
        switch scans.states[month.key] {
        case nil: return nil
        case .uploading?, .scanning?: return "Cleaning up \(month.monthAbbreviation)…"
        case .ready(let n)?: return "\(n) to review"
        case .failed?: return "Cleanup failed"
        }
    }

    // Portrait ~2:3 per PARITY.md.
    private let cardAspectRatio: CGFloat = 2.0 / 3.0
    private let cornerRadius: CGFloat = 16

    /// A month mark that could not be written changes nothing and says so.
    private func save(_ write: () throws -> Void) {
        do {
            try write()
        } catch {
            print("MonthCardView: not saved: \(error)")
            notSaved = true
        }
    }

    var body: some View {
        let _ = HangRecorder.shared.mark("monthCard.body")
        // Standard cell pattern: Color.clear drives layout sizing via
        // .aspectRatio(.fit), so the card's frame comes from the LazyVGrid's
        // flexible column width the same way every other cell in the grid
        // does. GeometryReader previously computed its own width/height and
        // stamped it onto every inner layer; that size could settle a frame
        // apart from what UIKit/AX actually reported for the cell, which is
        // what sent taps/long-presses to the neighboring month. With no
        // GeometryReader, there's only one source of truth for the frame —
        // the layout system's — so the accessibility element's reported
        // frame always matches the rendered cell.
        Color.clear
            .aspectRatio(cardAspectRatio, contentMode: .fit)
            .overlay {
                if let coverImage {
                    Image(uiImage: coverImage)
                        .resizable()
                        .scaledToFill()
                } else {
                    Color(white: 0.15)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(alignment: .bottomLeading) {
                ZStack(alignment: .bottomLeading) {
                    LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .bottom, endPoint: .top)
                        .frame(height: 64)
                        .frame(maxWidth: .infinity, alignment: .bottom)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(month.monthAbbreviation)
                            .font(.headline)
                            .foregroundStyle(.white)
                        if let scanText {
                            Text(scanText).font(.caption.bold()).foregroundStyle(.yellow)
                                .accessibilityIdentifier("month.cleanupState.\(month.key)")
                        } else if let offlineCount {
                            Text("\(offlineCount)").font(.subheadline).foregroundStyle(.white.opacity(0.85))
                        } else if isSorted {
                            Text("Sorted").font(.subheadline.bold()).foregroundStyle(.green)
                        } else {
                            Text("\(remainingCount)").font(.subheadline).foregroundStyle(.white.opacity(0.85))
                        }
                    }
                    .padding(10)
                }
            }
            .overlay(alignment: .topTrailing) {
                if isDownloaded {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(5)
                        .background(Circle().fill(.black.opacity(0.5)))
                        .padding(6)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius))
            // Single AX element for the whole card, sized to the true
            // rendered frame — not one element per inner layer (cover Image
            // + both Texts), which is what let XCUITest resolve taps/presses
            // to a stale, mis-sized frame instead of the actual card location.
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("monthCard.\(month.key)")
            // The badge is not a child element (that would break the single-AX-element
            // card above); UI tests read it from the value instead.
            .accessibilityValue(isDownloaded ? "downloaded" : "")
            .accessibilityLabel(offlineCount.map { "\(month.monthAbbreviation), \($0) offline" }
                ?? "\(month.monthAbbreviation), \(isSorted ? "Sorted" : "\(remainingCount) remaining")")
            .alert("Not saved", isPresented: $notSaved) { Button("OK") {} }
            .contextMenu {
                Button {
                    save { try sortStore.setMonthManuallySorted(true, monthKey: month.key) }
                } label: {
                    Label("Mark as sorted", systemImage: "hand.thumbsup.fill")
                }
                .accessibilityIdentifier("month.markSorted")
                Button {
                    save { try sortStore.markMonthUnsorted(monthKey: month.key, assets: month.assets) }
                } label: {
                    Label("Mark as unsorted", systemImage: "circle")
                }
                .accessibilityIdentifier("month.markUnsorted")
                // Routes through AppState (not a local @State) because the
                // card lives deep inside the LazyVGrid, where a per-card
                // cover would have to be presented from a distant ancestor;
                // AppState.reconcileMonth is the single presentation trigger
                // MyLifeView's second fullScreenCover observes.
                Button {
                    if scans.isReady(month.key) || seededReview {
                        appState.reconcileMonth = month
                    } else {
                        // Ambient: persists the manifest and returns at once.
                        scans.start(month: month.key, assets: appState.photoLibrary.reconcileManifest(for: month))
                    }
                } label: {
                    Label(scans.isReady(month.key) ? "Review Google clean up" : "Clean up Google", systemImage: "trash.circle")
                }
                .accessibilityIdentifier("month.cleanUpGoogle")
            }
            .task {
                coverImage = await ThumbnailLoader.thumbnail(for: month.coverAsset, targetSize: CGSize(width: 240, height: 300))
            }
    }
}
