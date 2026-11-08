import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import RefStudio

/// Tests for the validating import path.
///
/// These use a real temporary library and real images encoded by ImageIO, so they exercise the
/// decoder rather than a stand-in. The rejection paths use injected limits instead of enormous
/// fixtures — an 80-megapixel image would make the suite slow and prove nothing extra.
@Suite("Attachment import")
struct AttachmentStoreTests {

    // MARK: - Fixtures

    /// A fresh, empty library in a unique temporary directory.
    private func makeStorage() throws -> LibraryStorage {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let storage = LibraryStorage(root: root)
        try storage.createDirectories()
        return storage
    }

    /// A genuinely decodable PNG, encoded by ImageIO rather than hand-assembled bytes.
    private func imageData(width: Int, height: Int) throws -> Data {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        let image = try #require(context?.makeImage())

        let buffer = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))

        return buffer as Data
    }

    // MARK: - Success

    @Test("records the dimensions the decoder reports")
    func importsPNG() throws {
        let store = AttachmentStore(storage: try makeStorage())
        let result = try store.importImage(
            data: try imageData(width: 64, height: 32),
            originalFileName: "sketch.png"
        )

        #expect(result.pixelWidth == 64)
        #expect(result.pixelHeight == 32)
        #expect(result.frameCount == 1)
        #expect(result.typeIdentifier == UTType.png.identifier)
        #expect(result.originalFileName == "sketch.png")
        #expect(result.contentHash.count == 64)
        #expect(result.byteCount > 0)
    }

    @Test("writes the original to Originals and a bounded thumbnail to Thumbnails")
    func writesFiles() throws {
        let storage = try makeStorage()

        // The source must be larger than the thumbnail bound, or the test proves nothing: a
        // 400px image with a 512px bound would pass whether or not any downscaling happened.
        let sourceWidth = ImportLimits.default.thumbnailMaxPixelSize * 2
        let sourceHeight = ImportLimits.default.thumbnailMaxPixelSize

        let result = try AttachmentStore(storage: storage)
            .importImage(data: try imageData(width: sourceWidth, height: sourceHeight))

        let originalURL = storage.originalURL(for: result.storedFileName)
        #expect(FileManager.default.fileExists(atPath: originalURL.path))

        let thumbnailName = try #require(result.thumbnailFileName)
        let thumbnailURL = storage.thumbnailURL(for: thumbnailName)
        #expect(FileManager.default.fileExists(atPath: thumbnailURL.path))

        // The original is stored untouched; only the thumbnail is resized.
        #expect(result.pixelWidth == sourceWidth)
        #expect(result.pixelHeight == sourceHeight)

        let source = try #require(CGImageSourceCreateWithURL(thumbnailURL as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let width = try #require(properties[kCGImagePropertyPixelWidth] as? Int)
        let height = try #require(properties[kCGImagePropertyPixelHeight] as? Int)

        #expect(max(width, height) <= ImportLimits.default.thumbnailMaxPixelSize)
        #expect(max(width, height) < sourceWidth)

        // Aspect ratio is preserved by the thumbnail generator.
        let sourceRatio = Double(sourceWidth) / Double(sourceHeight)
        let thumbnailRatio = Double(width) / Double(height)
        #expect(abs(sourceRatio - thumbnailRatio) < 0.05)
    }

    @Test("the stored filename comes from our identifier, never the source name")
    func ignoresSourceFileName() throws {
        let storage = try makeStorage()
        let hostile = "../../../../etc/passwd.png"

        let result = try AttachmentStore(storage: storage)
            .importImage(data: try imageData(width: 8, height: 8), originalFileName: hostile)

        // The name is kept as display metadata…
        #expect(result.originalFileName == hostile)
        // …and has no influence at all on where the file actually lands.
        #expect(result.storedFileName.hasPrefix(result.portableID.uuidString))
        #expect(!result.storedFileName.contains("/"))

        let written = storage.originalURL(for: result.storedFileName)
        #expect(written.deletingLastPathComponent().standardizedFileURL
            == storage.originalsDirectory.standardizedFileURL)
    }

    @Test("imports a file the user chose")
    func importsFromFileURL() throws {
        let storage = try makeStorage()
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).png")
        try (try imageData(width: 20, height: 10)).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let result = try AttachmentStore(storage: storage).importImage(at: source)

        #expect(result.pixelWidth == 20)
        #expect(result.pixelHeight == 10)
        #expect(result.originalFileName == source.lastPathComponent)
    }

    // MARK: - Rejection

    @Test("rejects bytes that are not an image")
    func rejectsNonImage() throws {
        let store = AttachmentStore(storage: try makeStorage())
        let html = Data("<!DOCTYPE html><html><body>Not an image.</body></html>".utf8)

        #expect(throws: ImageImportError.unreadable) {
            try store.importImage(data: html)
        }
    }

    @Test("rejects an empty file")
    func rejectsEmptyData() throws {
        let store = AttachmentStore(storage: try makeStorage())

        #expect(throws: ImageImportError.unreadable) {
            try store.importImage(data: Data())
        }
    }

    @Test("rejects an image over the pixel budget")
    func rejectsTooManyPixels() throws {
        var limits = ImportLimits.default
        limits.maxPixels = 1
        let store = AttachmentStore(storage: try makeStorage(), limits: limits)

        #expect(throws: ImageImportError.tooManyPixels(width: 64, height: 32)) {
            try store.importImage(data: try imageData(width: 64, height: 32))
        }
    }

    @Test("rejects data over the byte budget")
    func rejectsTooLarge() throws {
        var limits = ImportLimits.default
        limits.maxBytes = 8
        let store = AttachmentStore(storage: try makeStorage(), limits: limits)

        #expect(throws: ImageImportError.tooLarge(1024)) {
            try store.importImage(data: Data(repeating: 0, count: 1024))
        }
    }

    @Test("rejects more frames than the policy allows")
    func rejectsTooManyFrames() throws {
        var limits = ImportLimits.default
        limits.maxFrames = 0
        let store = AttachmentStore(storage: try makeStorage(), limits: limits)

        #expect(throws: ImageImportError.tooManyFrames(1)) {
            try store.importImage(data: try imageData(width: 8, height: 8))
        }
    }

    @Test("a rejected import leaves Temp and Originals empty")
    func cleansUpAfterFailure() throws {
        let storage = try makeStorage()
        let store = AttachmentStore(storage: storage)

        #expect(throws: (any Error).self) {
            try store.importImage(data: Data("not an image".utf8))
        }

        // Staging is what makes this true: nothing enters Library/ until validation passes.
        let temp = try FileManager.default.contentsOfDirectory(atPath: storage.temporaryDirectory.path)
        #expect(temp.isEmpty)

        let originals = try FileManager.default.contentsOfDirectory(atPath: storage.originalsDirectory.path)
        #expect(originals.isEmpty)
    }
}
