import Foundation
import SwiftData
import UniformTypeIdentifiers

#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Turns imported files into library resources and places them on a board.
///
/// Shared by every capture path — file picker, clipboard, and drag-and-drop — so there is exactly
/// one place that decides how a resource is built and where it lands. Three copies of this logic
/// drifting apart is the failure this exists to prevent.
///
/// It reports problems rather than throwing, because one bad file in a batch of twenty should
/// cost you that file and not the other nineteen.
@MainActor
struct CaptureCoordinator {
    let context: ModelContext
    let storage: LibraryStorage

    /// Where captures land. `nil` captures into the library only.
    var board: Board?

    /// Imports files, returning a plain-language problem for each that failed.
    @discardableResult
    func addFiles(_ urls: [URL]) -> [String] {
        let store = AttachmentStore(storage: storage)
        var problems: [String] = []

        for url in urls {
            do {
                place(try store.importImage(at: url))
            } catch {
                problems.append("\(url.lastPathComponent) — \(Self.describe(error))")
            }
        }

        save()
        return problems
    }

    /// Imports raw image bytes, as produced by the clipboard or a share sheet.
    @discardableResult
    func addImageData(_ data: Data, originalFileName: String? = nil) -> String? {
        do {
            place(try AttachmentStore(storage: storage)
                .importImage(data: data, originalFileName: originalFileName))
            save()
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    /// What the clipboard is holding.
    enum ClipboardContents: Equatable {
        case image(Data)
        case files([URL])
        case text(String)
        case empty
    }

    /// Reads the clipboard and reports what is there.
    ///
    /// It checks every shape the clipboard commonly holds, because a copy from Finder, from
    /// Photos, and from a browser each produce different types. Checking only one or two is why
    /// pasting worked sometimes and not others.
    ///
    /// Note for iOS: reading another app's pasteboard shows a system "Allow Paste?" prompt. If the
    /// user declines, the clipboard reads as empty. That is the system, not this function. The
    /// way around it is `PasteButton`, which grants access because the user tapped it.
    static func readClipboard() -> ClipboardContents {
        #if os(iOS)
        let pasteboard = UIPasteboard.general
        if let data = pasteboard.image?.pngData() { return .image(data) }
        if let data = pasteboard.data(forPasteboardType: UTType.image.identifier),
           !data.isEmpty { return .image(data) }
        if let urls = pasteboard.urls, !urls.isEmpty { return .files(urls) }
        if let text = pasteboard.string, !text.isEmpty { return .text(text) }
        #else
        let pasteboard = NSPasteboard.general

        // File URLs first. Copying a file in Finder often also puts a preview image on the
        // pasteboard, and reading that instead would lose the filename.
        let fileOnly: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: fileOnly) as? [URL],
           !urls.isEmpty {
            return .files(urls)
        }
        if let image = NSImage(pasteboard: pasteboard),
           let tiff = image.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiff),
           let data = bitmap.representation(using: .png, properties: [:]) {
            return .image(data)
        }
        if let text = pasteboard.string(forType: .string), !text.isEmpty { return .text(text) }
        #endif
        return .empty
    }

    // MARK: - Internals

    /// Records an image that has already been imported — used by the remote fetch path, which
    /// obtains its bytes from the network rather than from a file the user chose.
    func add(_ imported: ImportedImage) {
        place(imported)
        save()
    }

    private func place(_ imported: ImportedImage) {
        let resource = Resource(title: Self.title(from: imported.originalFileName))
        resource.attachments = [
            Attachment(
                portableID: imported.portableID,
                storedFileName: imported.storedFileName,
                thumbnailFileName: imported.thumbnailFileName,
                originalFileName: imported.originalFileName,
                typeIdentifier: imported.typeIdentifier,
                byteCount: imported.byteCount,
                pixelWidth: imported.pixelWidth,
                pixelHeight: imported.pixelHeight,
                contentHash: imported.contentHash,
                frameCount: imported.frameCount
            )
        ]
        context.insert(resource)

        guard let board else { return }

        let slot = Self.slot(forIndex: board.placements.count)
        let placement = Placement(
            x: slot.x,
            y: slot.y,
            width: 240,
            zIndex: board.placements.count,
            resource: resource,
            board: board
        )
        context.insert(placement)
    }

    private func save() {
        try? context.save()
    }

    /// Where the next capture lands, in board coordinates.
    ///
    /// A loose grid so a batch does not arrive as one stack of overlapping items. Shared with the
    /// board view, which draws a placeholder at this spot while a remote fetch is in flight — two
    /// copies of this arithmetic would drift and the placeholder would land somewhere else.
    static func slot(forIndex index: Int) -> (x: Double, y: Double) {
        let columns = 4
        let spacing = 280.0
        return (160 + Double(index % columns) * spacing, 160 + Double(index / columns) * spacing)
    }

    /// A title taken from the file, so nothing has to be typed. Naming it later is an edit, not
    /// a prerequisite for saving.
    private static func title(from fileName: String?) -> String {
        guard let fileName, !fileName.isEmpty else { return "Untitled" }
        let base = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        return base.isEmpty ? "Untitled" : base
    }

    /// Plain language, because "unsupportedType" tells the user nothing about what to do next.
    private static func describe(_ error: Error) -> String {
        guard let error = error as? ImageImportError else { return error.localizedDescription }
        switch error {
        case .unreadable:
            return "not a readable image"
        case .unsupportedType(let type):
            return "unsupported format (\(type ?? "unknown"))"
        case .tooLarge(let bytes):
            return "too large (\(bytes / 1_048_576) MB)"
        case .tooManyPixels(let width, let height):
            return "too many pixels (\(width)×\(height))"
        case .tooManyFrames(let count):
            return "too many frames (\(count))"
        case .encodingFailed:
            return "could not be processed"
        }
    }
}
