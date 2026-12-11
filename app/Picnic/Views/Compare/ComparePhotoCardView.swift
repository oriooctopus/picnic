import SwiftUI
import Photos

struct ComparePhotoCardView: View {
    let asset: PHAsset
    let isBest: Bool
    let fileSize: Int64?
    let isAccepted: Bool
    let isRejected: Bool
    let isFavorite: Bool
    let onReject: () -> Void
    let onAccept: () -> Void
    let onFavorite: () -> Void
    /// Reports what displayed, so the confirm can refuse to delete unseen photos.
    let onImageQuality: (DeckCardImagePolicy.Quality) -> Void

    @State private var load = CompareCardImageLoad()

    private var dateString: String {
        guard let date = asset.creationDate else { return "" }
        let f = DateFormatter()
        f.dateFormat = "MMM d, yyyy · h:mm:ss a"
        return f.string(from: date)
    }

    private var sizeString: String {
        guard let fileSize else { return "" }
        return ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 24).fill(Color(white: 0.08))
                if let image = load.image {
                    // .fit, not .fill, to match the deck card
                    // (PicnicSwipeCard.imageView.contentMode = .scaleAspectFit):
                    // .fill cropped every photo whose aspect ratio differed
                    // from this box, so the same photo looked zoomed-in here
                    // vs. the deck. Landscape/square sources letterbox onto
                    // the dark rounded fill instead.
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                }
                // Same signal as the deck's "Downloading" state: a low-res
                // stand-in is up and the full image is still on its way, so
                // the blur reads as loading rather than as the photo itself.
                if load.state.showsDownloading || load.state.quality == .loading {
                    ProgressView().tint(.white).accessibilityIdentifier("compare.loading")
                }
            }
            // .frame BEFORE .clipShape, on the ZStack itself: an unframed
            // aspect-ratio'd Image reports its own oversized ideal
            // layout size (its intrinsic pixel dimensions) whenever the
            // source's aspect ratio doesn't match the box, not just its
            // drawn/clipped size — same defect class as the deck filmstrip
            // and letterbox bugs. With no frame at all here, that inflated
            // size propagated straight up through this VStack, pushing the
            // caption row, the reject/accept/favorite row, and the whole
            // bottomBar in CompareView off the bottom of the screen for
            // any source photo tall/wide enough to trigger it — "some of
            // the compares" have buttons that are missing, not hidden.
            // maxWidth/maxHeight: .infinity caps this view at whatever
            // space TabView actually proposed instead of the image's own
            // ideal size winning that negotiation.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 24))
            .overlay(
                RoundedRectangle(cornerRadius: 24)
                    .stroke(isAccepted ? Color.green : (isRejected ? Color.red : .clear), lineWidth: 3)
            )

            HStack(spacing: 6) {
                if isBest {
                    Image(systemName: "star.fill").foregroundStyle(.purple)
                    Text("BEST").foregroundStyle(.purple).bold()
                    Text("·").foregroundStyle(.white.opacity(0.5))
                }
                Text(dateString).foregroundStyle(.white.opacity(0.8))
                if !sizeString.isEmpty {
                    Text("· \(sizeString)").foregroundStyle(.white.opacity(0.8))
                }
            }
            .font(.footnote)
            .textCase(.uppercase)

            HStack(spacing: 40) {
                Button(action: onReject) {
                    Image(systemName: isRejected ? "trash.fill" : "trash").foregroundStyle(isRejected ? .red : .white)
                }
                .accessibilityIdentifier("compare.reject")
                Rectangle().fill(Color.white.opacity(0.2)).frame(width: 1, height: 20)
                Button(action: onAccept) {
                    Image(systemName: isAccepted ? "hand.thumbsup.fill" : "hand.thumbsup").foregroundStyle(isAccepted ? .green : .white)
                }
                .accessibilityIdentifier("compare.accept")
                Button(action: onFavorite) {
                    Image(systemName: isFavorite ? "heart.fill" : "heart").foregroundStyle(isFavorite ? .red : .white)
                }
                .accessibilityIdentifier("compare.favorite")
            }
            .font(.system(size: 20))
        }
        .task {
            let id = asset.localIdentifier
            load.begin(warmCopy: WarmThumbCache.image(for: id))
            onImageQuality(load.state.quality)
            for await update in ThumbnailLoader.imageUpdates(
                for: asset, targetSize: ThumbnailLoader.screenPixelSize,
                networkAllowed: !load.state.hasScreenCopy
            ) {
                load.apply(update)
                onImageQuality(load.state.quality)
            }
        }
    }
}

/// What one Compare page shows while its photo loads, as a pure fold so it is
/// testable without PhotoKit. Mirrors the deck card's load (DeckView's photo
/// branch): start from the screen-width WarmThumbCache copy when there is one,
/// then let PhotoKit's callbacks upgrade it, never downgrade it.
///
/// Before this, Compare went straight to PhotoKit's opportunistic request and
/// showed whatever its first degraded callback was, a ~60px-wide stand-in for
/// an iCloud-only photo, stretched to full screen. On cellular the full
/// download for a whole burst was slow or never finished, so every page stayed
/// pixelated while the same photos looked sharp in the deck (phone, 2026-12-11).
struct CompareCardImageLoad {
    private(set) var image: UIImage?
    private(set) var state = DeckCardImageState()

    /// A warm copy is the loaded card (see DeckCardImageState.hasScreenCopy):
    /// the caller then asks PhotoKit for local data only, which can still
    /// swap in a local original but never starts an iCloud download.
    mutating func begin(warmCopy: UIImage?) {
        if let warmCopy {
            image = warmCopy
            state.beginWithScreenCopy()
        } else {
            image = nil
            state.begin(prefetched: false)
        }
    }

    /// Load-bearing guard: a degraded callback must not replace a sharper
    /// picture already on screen (DeckCardImagePolicy.replacesShown), or the
    /// warm copy would be overwritten by PhotoKit's tiny stand-in.
    mutating func apply(_ update: DeckImageUpdate) {
        if let new = update.image, DeckCardImagePolicy.replacesShown(
            newPixels: Self.pixels(new), shownPixels: image.map(Self.pixels) ?? 0, isDegraded: update.isDegraded
        ) {
            image = new
        }
        state.apply(update)
    }

    private static func pixels(_ image: UIImage) -> CGFloat {
        image.size.width * image.scale * image.size.height * image.scale
    }
}
