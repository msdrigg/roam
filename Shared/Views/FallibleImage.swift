import Foundation
import SwiftUI

struct FallibleImage: View {
    let fallback: String
    let filePath: URL?
    let maxSize: CGFloat

    init(from fileURL: URL?, fallback: String, maxSize: CGFloat)  {
        self.fallback = fallback
        self.filePath = fileURL
        self.maxSize = maxSize
    }

    @ViewBuilder
    var body: some View {
        if let filePath {
            CachedAsyncImage(path: filePath, maxSize: maxSize) { phase in
                switch phase {
                case .empty, .loading:
                    Image(systemName: "rays")
                        .labelStyle(.iconOnly)
                        .symbolEffect(.variableColor)
                        .enableResize()
                case .failure:
                    Image(systemName: fallback)
                        .resizable().aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 0))
                case .success(let image):
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            }
        } else {
            Image(systemName: fallback)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 0))
        }
    }
}

/// A device's own icon, or a bundled picture for Apple TVs, which serve none.
struct DeviceIconImage: View {
    @Environment(\.colorScheme) private var colorScheme
    let device: Device?
    let maxSize: CGFloat

    var body: some View {
        if let device, device.isAppleTV, device.iconURL == nil {
            // A rim keeps the black box from vanishing into dark list rows.
            Image("AppleTVDevice")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .shadow(color: colorScheme == .dark ? .white.opacity(0.35) : .clear, radius: 2)
                // The wide render fills the icon slot edge to edge, where Roku icons leave margins.
                .scaleEffect(0.7)
        } else {
            FallibleImage(from: device?.iconURL, fallback: device?.fallbackSystemImage ?? "tv", maxSize: maxSize)
        }
    }
}
