import SwiftUI
import ImageIO
import UniformTypeIdentifiers

#if os(iOS)
import UIKit
typealias PlatformImage = UIImage
#else
import AppKit
typealias PlatformImage = NSImage
#endif

extension Image {
    /// The one place the iOS and macOS image types differ. Everything else works in
    /// `PlatformImage` and stays shared.
    init(platformImage: PlatformImage) {
        #if os(iOS)
        self.init(uiImage: platformImage)
        #else
        self.init(nsImage: platformImage)
        #endif
    }
}

extension PlatformImage {
    /// Builds from a decoded `CGImage`. `NSImage` needs a size, `UIImage` does not.
    convenience init?(decoded: CGImage) {
        #if os(iOS)
        self.init(cgImage: decoded)
        #else
        self.init(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
        #endif
    }
}

/// `CGImage` is immutable and safe to hand between threads, but it is not marked `Sendable`.
/// This says so once, with a reason, rather than silencing the check at each call site.
private struct SendableImage: @unchecked Sendable {
    let image: CGImage
}

/// Which file to read, and how large to decode it.
nonisolated struct ImageRequest: Equatable {
    let url: URL?
    let maxPixelSize: Int

    static let none = ImageRequest(url: nil, maxPixelSize: 0)
}

/// Decides between the thumbnail and the original.
///
/// Thumbnails are capped at 512 pixels. That is plenty for a grid cell and not enough for anything
/// you are studying. Loading the full original for every small item would hold a lot of decoded
/// pixels for no visible gain, so the choice is made from how large the image is actually drawn.
nonisolated enum ImageRequestPlanner {

    /// How much softness we accept before paying for the original. Slight upscaling at moderate
    /// zoom is a good trade for keeping memory flat.
    static let upscaleTolerance: CGFloat = 1.5

    /// Rounds a pixel size up to the next step.
    ///
    /// Without this, resizing an item changes the requested size on every frame, and the image
    /// reloads and re-decodes sixty times a second for no visible gain. The step turns that into
    /// a handful of reloads across a whole drag.
    static func quantize(_ pixels: Int, step: Int = 256) -> Int {
        guard pixels > 0 else { return step }
        return ((pixels + step - 1) / step) * step
    }

    static func plan(
        thumbnailURL: URL?,
        originalURL: URL?,
        thumbnailMaxPixelSize: Int,
        displayWidth: CGFloat,
        displayScale: CGFloat
    ) -> ImageRequest {
        let needed = quantize(Int((displayWidth * displayScale).rounded(.up)))

        // Below the thumbnail's own size we are not losing anything, so use the smaller file.
        if needed <= Int(Double(thumbnailMaxPixelSize) * upscaleTolerance), let thumbnailURL {
            return ImageRequest(url: thumbnailURL, maxPixelSize: thumbnailMaxPixelSize)
        }

        guard let originalURL else {
            return ImageRequest(url: thumbnailURL, maxPixelSize: thumbnailMaxPixelSize)
        }

        // Read the original but decode only as large as it will be drawn. Sharp where it matters,
        // bounded where it does not.
        return ImageRequest(url: originalURL, maxPixelSize: max(needed, thumbnailMaxPixelSize))
    }
}

/// Shows an image from the library.
///
/// The bytes are read off the main thread and decoded there too. Only the decoded image comes
/// back, which is why it is wrapped rather than passed raw.
struct StoredImage<Placeholder: View>: View {
    let attachment: Attachment?
    /// Roughly how wide this will be drawn, in points. Drives the thumbnail or original choice.
    var displayWidth: CGFloat = 0
    @ViewBuilder var placeholder: () -> Placeholder

    @Environment(\.libraryStorage) private var storage
    @Environment(\.displayScale) private var displayScale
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
        // Keyed on the request, so zooming past the threshold reloads at the larger size and
        // zooming back out releases it.
        .task(id: request) {
            image = await load(request)
        }
    }

    private var request: ImageRequest {
        guard let attachment, let storage else { return .none }

        return ImageRequestPlanner.plan(
            thumbnailURL: attachment.thumbnailFileName.map { storage.thumbnailURL(for: $0) },
            originalURL: attachment.storedFileName.isEmpty
                ? nil
                : storage.originalURL(for: attachment.storedFileName),
            thumbnailMaxPixelSize: ImportLimits.default.thumbnailMaxPixelSize,
            displayWidth: displayWidth,
            displayScale: displayScale
        )
    }

    private func load(_ request: ImageRequest) async -> PlatformImage? {
        guard let url = request.url else { return nil }
        let cap = request.maxPixelSize

        let decoded = await Task.detached(priority: .userInitiated) { () -> SendableImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }

            // Decoding to the size we will draw at, rather than full size. This is the same
            // bounded decode the importer uses, applied at display time.
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: cap,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            return SendableImage(image: cgImage)
        }.value

        guard let decoded else { return nil }
        return PlatformImage(decoded: decoded.image)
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
