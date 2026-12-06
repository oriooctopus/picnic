import Photos
import SwiftUI

struct UtilitiesView: View {
    @EnvironmentObject var appState: AppState
    @State private var counts: [SmartCollectionKind: Int] = [:]
    /// One presentation slot for every full-screen destination from this tab.
    /// Two `.fullScreenCover` modifiers on one view silently collapse into one
    /// in SwiftUI (see DeckView.presentation), so the smart-collection decks
    /// and the remote album share this enum instead of getting a cover each.
    @State private var destination: Destination?
    @State private var uploadedCount: Int?
    @State private var uploadedCover: UIImage?

    enum Destination: Identifiable {
        case smartCollection(SmartCollectionKind)
        case remoteAlbum
        case superappUploads

        var id: String {
            switch self {
            case .smartCollection(let kind): return "smart-\(kind.rawValue)"
            case .remoteAlbum: return "remoteAlbum"
            case .superappUploads: return "superappUploads"
            }
        }
    }

    private let recentsKinds: [SmartCollectionKind] = [.today, .yesterday, .last7Days]
    private let utilityKinds: [SmartCollectionKind] = [.shuffle, .favorites, .screenshots, .videos, .photos, .livePhotos]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                header

                // Top of the screen, not after the grids: at the bottom it sat behind
                // the floating tab-bar pill on a 6.7" phone and read as missing.
                #if !DEMO
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    remoteAlbumTile
                    uploadedTile
                }
                .padding(.horizontal)
                #endif

                Text("Recents").font(.title3.bold()).foregroundStyle(.white).padding(.horizontal)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    ForEach(recentsKinds) { kind in
                        SmartCollectionTile(kind: kind, count: counts[kind] ?? 0)
                            .onTapGesture { destination = .smartCollection(kind) }
                    }
                }
                .padding(.horizontal)

                Text("Utilities").font(.title3.bold()).foregroundStyle(.white).padding(.horizontal)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    ForEach(utilityKinds) { kind in
                        SmartCollectionTile(kind: kind, count: counts[kind] ?? 0)
                            .onTapGesture { destination = .smartCollection(kind) }
                    }
                }
                .padding(.horizontal)
            }
        }
        // Matches MyLifeView's clearance for the floating tab-bar pill
        // (defect A) — the last row's captions were rendering behind it.
        .contentMargins(.top, 4, for: .scrollContent)
        .contentMargins(.bottom, 110, for: .scrollContent)
        .background(Color.black.ignoresSafeArea())
        .task { await loadCounts() }
        .task(id: destination?.id) {
            #if DEMO
            return
            #endif
            guard destination == nil, let matches = try? await SuperappLibraryMatcher.loadMatched().matches else { return }
            uploadedCount = matches.count
            if let first = matches.first, let asset = PHAsset.fetchAssets(withLocalIdentifiers: [first.assetID], options: nil).firstObject {
                uploadedCover = await ThumbnailLoader.thumbnail(for: asset, targetSize: CGSize(width: 240, height: 280))
            } else {
                uploadedCover = nil
            }
        }
        .fullScreenCover(item: $destination) { destination in
            switch destination {
            case .smartCollection(let kind):
                SmartCollectionDeckView(kind: kind, photoLibrary: appState.photoLibrary, mirrorQueue: appState.mirrorQueue).environmentObject(appState)
            case .remoteAlbum:
                // Remote mode: the same DeckView, fed a server-backed album
                // instead of PhotoKit assets. photoLibrary/mirrorQueue are
                // deliberately not passed, so nothing in this deck can touch
                // PhotoKit or enqueue a mirror delete.
                RemoteAlbumDeckCover(service: RemoteAlbumService.oliverAlbum)
                    .environmentObject(appState)
            case .superappUploads:
                SuperappUploadsView(photoLibrary: appState.photoLibrary, mirrorQueue: appState.mirrorQueue).environmentObject(appState)
            }
        }
    }

    private var uploadedTile: some View {
        CollectionTileCard(iconName: "arrow.up.circle.fill", iconColor: .green, title: "Uploaded",
                           caption: uploadedCount.map { $0.formatted(.number) } ?? " ", coverImage: uploadedCover)
            .accessibilityIdentifier("utilities.uploaded")
            .accessibilityAddTraits(.isButton)
            .onTapGesture { destination = .superappUploads }
    }

    /// Entry to the remote Google Photos album deck, tinted with the deck
    /// banner's accent and cloud symbol (RemoteDeckStyle).
    private var remoteAlbumTile: some View {
        CollectionTileCard(iconName: RemoteDeckStyle.bannerSymbol, iconColor: RemoteDeckStyle.accent,
                           title: RemoteDeckStyle.titleText, caption: "Remote", coverImage: nil)
            .accessibilityIdentifier("utilities.remoteAlbum")
            .accessibilityAddTraits(.isButton)
            .onTapGesture { destination = .remoteAlbum }
    }

    private var header: some View {
        HStack {
            Text("Utilities")
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(.white)
                .accessibilityIdentifier("utilities.title")
            Spacer()
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    private func loadCounts() async {
        for kind in SmartCollectionKind.allCases {
            counts[kind] = appState.photoLibrary.count(for: kind)
        }
    }
}
