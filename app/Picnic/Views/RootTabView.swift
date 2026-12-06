import SwiftUI

private struct LinkedPhoto: Identifiable {
    let id: String
}

enum RootTab {
    case myLife, utilities
}

/// Custom floating pill tab bar. Two tabs: the Profile tab was removed
/// (2026-11-29) because it was only a placeholder. Deck and Compare are
/// pushed from My Life, not tabs themselves.
struct RootTabView: View {
    @EnvironmentObject var appState: AppState
    @State private var selectedTab: RootTab = .myLife
    @State private var linkedPhoto: LinkedPhoto?

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()

            Group {
                switch selectedTab {
                case .myLife: MyLifeView()
                case .utilities: UtilitiesView()
                }
            }

            #if !DEMO
            MirrorSyncBanner()
                .padding(.bottom, 100)
            #endif

            bottomBar

            #if DEBUG
            if let check = appState.debugResourceSizeCheck {
                Text(check).font(.system(size: 1)).opacity(0.02).accessibilityIdentifier("debug.resourceSizeCheck")
            }
            #endif
        }
        .onOpenURL { url in
            if let id = PhotoLink.assetID(from: url) { linkedPhoto = LinkedPhoto(id: id) }
        }
        .fullScreenCover(item: $linkedPhoto) { photo in
            LinkedPhotoView(assetID: photo.id) { linkedPhoto = nil }
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 40) {
            tabButton(.myLife, systemImage: "square.grid.2x2.fill", identifier: "tab.myLife")
            tabButton(.utilities, systemImage: "square.stack.3d.up.fill", identifier: "tab.utilities")
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 14)
        .background(Capsule().fill(Color(white: 0.12)))
        .padding(.bottom, 12)
    }

    private func tabButton(_ tab: RootTab, systemImage: String, identifier: String) -> some View {
        Button {
            selectedTab = tab
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 20))
                .foregroundStyle(selectedTab == tab ? .white : .gray)
        }
        .accessibilityIdentifier(identifier)
    }
}
