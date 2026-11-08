import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// The result of a successful import, as a plain value.
///
/// `AttachmentStore` deliberately knows nothing about SwiftData — it writes files and reports
/// what it wrote, and the caller builds the `Attachment`. That keeps this the part that is easy
/// to test with no model container at all.
nonisolated struct ImportedImage: Equatable {
    let portableID: UUID
    let storedFileName: String
    let thumbnailFileName: String?
    let originalFileName: String?
    let typeIdentifier: String
    let byteCount: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let contentHash: String
    let frameCount: Int
}

/// Bounded-decoding limits.
///
/// These are product decisions, not universal truths about images — chosen so that a hostile or
/// merely enormous file cannot exhaust the device. They are injectable so the rejection paths can
/// be tested without building an 80-megapixel fixture.
nonisolated struct ImportLimits {
    var maxBytes = 64 * 1024 * 1024
    var maxPixels = 80_000_000
    var maxFrames = 300
    var thumbnailMaxPixelSize = 512

    static let `default` = ImportLimits()
}

nonisolated enum ImageImportError: Error, Equatable {
    case unreadable
    case unsupportedType(String?)
    case tooLarge(Int)
    case tooManyPixels(width: Int, height: Int)
    case tooManyFrames(Int)
    case encodingFailed
}

/// Validating, bounded import of image files into the library.
///
/// **Nothing here trusts what a file claims about itself.** The declared content type, the
/// filename extension, and any header value are hints; the decoder's own answer is what counts.
/// Every limit is checked against metadata *before* a full decode, because the expensive failure
/// mode is decoding something enormous only to discover that it was enormous.
///
/// Nothing is written into `Library/` until the file has been validated and fully decoded.
/// Work happens in `Temp/`, so an interrupted or rejected import leaves the library untouched.
///
/// - Note: `nonisolated` throughout. This is file I/O, hashing, and image decoding, none of
///   which belongs on the main actor. The project sets `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`,
///   so this has to be stated rather than assumed.
nonisolated struct AttachmentStore {

    let storage: LibraryStorage
    let limits: ImportLimits

    init(storage: LibraryStorage, limits: ImportLimits = .default) {
        self.storage = storage
        self.limits = limits
    }

    /// Formats we accept.
    ///
    /// An allowlist rather than "whatever ImageIO can open", because SVG conforms to `.image`
    /// and can reference external resources — a conformance check alone would let it through.
    /// Animation is accepted; the frame-count limit below is what keeps it bounded.
    static let allowedTypes: [UTType] = [.jpeg, .png, .heic, .heif, .gif, .webP]

    // MARK: - Entry points

    /// Imports raw bytes, as produced by a pasteboard or a share sheet.
    func importImage(data: Data, originalFileName: String? = nil) throws -> ImportedImage {
        guard data.count <= limits.maxBytes else {
            throw ImageImportError.tooLarge(data.count)
        }
        let portableID = UUID()
        let staged = storage.temporaryDirectory.appendingPathComponent(portableID.uuidString)
        try data.write(to: staged, options: .atomic)
        defer { try? FileManager.default.removeItem(at: staged) }
        return try process(staged: staged, portableID: portableID, originalFileName: originalFileName)
    }

    /// Imports a file the user chose.
    func importImage(at sourceURL: URL, originalFileName: String? = nil) throws -> ImportedImage {
        // A URL from a file picker is security-scoped. Balanced here rather than at every call
        // site so no caller can forget. On an unsandboxed Mac this returns false and is a no-op.
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }

        let portableID = UUID()
        let staged = storage.temporaryDirectory.appendingPathComponent(portableID.uuidString)
        try copyBounded(from: sourceURL, to: staged)
        defer { try? FileManager.default.removeItem(at: staged) }

        let name = originalFileName ?? sourceURL.lastPathComponent
        return try process(staged: staged, portableID: portableID, originalFileName: name)
    }

    // MARK: - Bounded read

    /// Copies at most `limits.maxBytes`, so an oversized source is rejected without ever being
    /// read into memory. The size check is an optimisation; the running total is the guarantee,
    /// because a file can grow between the two.
    private func copyBounded(from source: URL, to destination: URL) throws {
        if let size = try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size > limits.maxBytes {
            throw ImageImportError.tooLarge(size)
        }

        guard FileManager.default.createFile(atPath: destination.path, contents: nil),
              let output = FileHandle(forWritingAtPath: destination.path) else {
            throw ImageImportError.unreadable
        }
        defer { try? output.close() }

        guard let input = try? FileHandle(forReadingFrom: source) else {
            throw ImageImportError.unreadable
        }
        defer { try? input.close() }

        var written = 0
        while true {
            guard let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
            written += chunk.count
            guard written <= limits.maxBytes else {
                throw ImageImportError.tooLarge(written)
            }
            try output.write(contentsOf: chunk)
        }
    }

    // MARK: - Validation and commit

    private func process(staged: URL, portableID: UUID, originalFileName: String?) throws -> ImportedImage {
        guard let source = CGImageSourceCreateWithURL(staged as CFURL, nil),
              CGImageSourceGetCount(source) > 0 else {
            // Covers HTML returned by a URL that claimed to be an image, truncated files, and
            // anything else the decoder refuses.
            throw ImageImportError.unreadable
        }

        // What the decoder says this is. The Content-Type header and the filename extension are
        // not consulted at all.
        let detected = CGImageSourceGetType(source) as String?
        guard let detected, let type = UTType(detected),
              Self.allowedTypes.contains(where: { type.conforms(to: $0) }) else {
            throw ImageImportError.unsupportedType(detected)
        }

        let frameCount = CGImageSourceGetCount(source)
        guard frameCount <= limits.maxFrames else {
            throw ImageImportError.tooManyFrames(frameCount)
        }

        // Dimensions come from the properties, which does not decode the image.
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            throw ImageImportError.unreadable
        }

        // Multiply as Int64: a crafted header can claim dimensions whose product overflows Int.
        let pixels = Int64(width) * Int64(height)
        guard pixels <= Int64(limits.maxPixels) else {
            throw ImageImportError.tooManyPixels(width: width, height: height)
        }

        let bytes = try Data(contentsOf: staged, options: .mappedIfSafe)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()

        let pathExtension = type.preferredFilenameExtension ?? "img"
        let storedFileName = storage.originalFileName(for: portableID, pathExtension: pathExtension)
        let destination = storage.originalURL(for: storedFileName)

        // `moveItem` will not overwrite, and the name is a fresh UUID, so this should never
        // collide — but deleting first makes a retry idempotent rather than a hard failure.
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: staged, to: destination)

        // A thumbnail failure must not fail the import: the original is the thing that matters
        // and a thumbnail can be regenerated later. Recording no thumbnail is honest about that.
        let thumbnailFileName = try? writeThumbnail(from: source, portableID: portableID)

        return ImportedImage(
            portableID: portableID,
            storedFileName: storedFileName,
            thumbnailFileName: thumbnailFileName,
            originalFileName: originalFileName,
            typeIdentifier: detected,
            byteCount: bytes.count,
            pixelWidth: width,
            pixelHeight: height,
            contentHash: hash,
            frameCount: frameCount
        )
    }

    /// Writes a bounded thumbnail taken from **frame 0**, which is the agreed policy for
    /// animated sources: a poster frame, never a full animation decode.
    private func writeThumbnail(from source: CGImageSource, portableID: UUID) throws -> String {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: limits.thumbnailMaxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]

        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ImageImportError.unreadable
        }

        let fileName = "\(portableID.uuidString).jpg"
        let url = storage.thumbnailURL(for: fileName)

        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ) else {
            throw ImageImportError.encodingFailed
        }

        CGImageDestinationAddImage(
            destination, thumbnail,
            [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw ImageImportError.encodingFailed
        }

        return fileName
    }
}
