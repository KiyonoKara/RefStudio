import SwiftUI

#if os(iOS)
import UIKit
typealias PlatformImage = UIImage
#else
import AppKit
typealias PlatformImage = NSImage
#endif

extension Image {
    /// The one place the iOS/macOS image types diverge. Everything else works in
    /// `PlatformImage` and stays shared.
    init(platformImage: PlatformImage) {
        #if os(iOS)
        self.init(uiImage: platformImage)
        #else
        self.init(nsImage: platformImage)
        #endif
    }
}

/// Displays an image file stored in the library.
///
/// The bytes are read off the main thread and only the `Data` crosses back — `UIImage` and
/// `NSImage` are not `Sendable`, so returning one from a detached task would be a data race in
/// everything but name. Decoding a bounded thumbnail is cheap enough to do on the main actor.
///
/// **No cache, deliberately.** Thumbnails are capped at 512px and only visible cells load, so
/// the cost is a few milliseconds. A byte-count cache is the right next step if scrolling ever
/// shows it's needed — adding one now would be optimising a problem nobody has measured.
struct StoredImage<Placeholder: View>: View {
    let url: URL?
    @ViewBuilder var placeholder: () -> Placeholder

    @State private var image: PlatformImage?

    var body: some View {
        Group {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                placeholder()
            }
        }
        // Keyed on the URL so a reused cell reloads when it is handed a different image.
        .task(id: url) {
            image = await load(url)
        }
    }

    private func load(_ url: URL?) async -> PlatformImage? {
        guard let url else { return nil }
        let data = await Task.detached(priority: .userInitiated) {
            try? Data(contentsOf: url, options: .mappedIfSafe)
        }.value
        guard let data else { return nil }
        return PlatformImage(data: data)
    }
}

/// The placeholder used wherever an image is missing, so a gap looks the same everywhere rather
/// than each view inventing its own.
struct MissingImagePlaceholder: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            Image(systemName: "photo")
                .font(.title)
                .foregroundStyle(.secondary)
        }
    }
}
