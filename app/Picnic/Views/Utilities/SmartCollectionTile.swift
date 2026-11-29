import SwiftUI

/// The Utilities grid cell: cover card with a corner icon, bold title, and a
/// grey caption. Shared by the smart collections, the remote album and the
/// Uploaded screen so every entry on the page reads the same.
struct CollectionTileCard: View {
    let iconName: String
    var iconColor: Color = .white
    let title: String
    let caption: String
    let coverImage: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Standard cell pattern (see MonthCardView): Color.clear drives
            // sizing via .aspectRatio(.fit) off the grid's own flexible
            // column width, no GeometryReader involved.
            Color.clear
                .aspectRatio(0.85, contentMode: .fit)
                .overlay {
                    if let coverImage {
                        Image(uiImage: coverImage)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Color(white: 0.15)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(alignment: .topLeading) {
                    Image(systemName: iconName)
                        .font(.system(size: 14))
                        .foregroundStyle(iconColor)
                        .padding(7)
                        .background(Circle().fill(.black.opacity(0.35)))
                        .padding(8)
                }
            Text(title).font(.subheadline.bold()).foregroundStyle(.white).lineLimit(1)
            Text(caption).font(.caption).foregroundStyle(.white.opacity(0.6))
        }
        // Single AX element for the whole tile — without this, the identifier
        // applied at the call site bleeds onto the icon overlay and both Text
        // layers as separate elements with their own (mismatched) frames.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(caption)")
        .contentShape(Rectangle())
    }
}

struct SmartCollectionTile: View {
    @EnvironmentObject var appState: AppState
    let kind: SmartCollectionKind
    let count: Int

    @State private var coverImage: UIImage?

    var body: some View {
        CollectionTileCard(iconName: kind.iconName, title: kind.title, caption: count.formatted(.number), coverImage: coverImage)
            .accessibilityIdentifier("smartCollection.tile.\(kind.rawValue)")
            .task(id: count) {
                // Genuinely-empty collections keep the plain dark card per
                // PARITY.md — only fetch a cover when there's something to show.
                guard count > 0, let asset = appState.photoLibrary.coverAsset(for: kind) else {
                    coverImage = nil
                    return
                }
                coverImage = await ThumbnailLoader.thumbnail(for: asset, targetSize: CGSize(width: 240, height: 280))
            }
    }
}
