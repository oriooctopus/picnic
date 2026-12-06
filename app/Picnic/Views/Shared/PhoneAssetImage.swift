import SwiftUI
import Photos

/// A phone-only tile's image, loaded from PhotoKit (those photos have no
/// Google thumbnail on the server).
struct PhoneAssetImage: View {
    let asset: PHAsset
    let fill: Bool
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                if fill { Image(uiImage: image).resizable().scaledToFill() } else { Image(uiImage: image).resizable().scaledToFit() }
            } else {
                Color(white: 0.15)
            }
        }
        .task {
            image = await ThumbnailLoader.thumbnail(for: asset, targetSize: CGSize(width: 400, height: 400))
        }
    }
}
