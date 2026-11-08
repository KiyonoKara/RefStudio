import SwiftUI
import SwiftData
import UniformTypeIdentifiers

#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The capture surface.
///
/// Pick, paste, or drop — and it is saved. There is **no form**: the title comes from the file,
/// notes stay empty, and nothing is required to finish. That is the entire point, and it is the
/// opposite of the version this replaced, which asked for nine fields across four sections and
/// could not accept an image at all.
///
/// Captured references are placed on the board immediately, because a reference that lands
/// somewhere invisible is the friction this is meant to remove.
struct CaptureView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.libraryStorage) private var storage

    /// Where captures land. Optional, so capturing into the library alone still works.
    var board: Board?

    @State private var isPickingFiles = false
    @State private var isTargeted = false
    @State private var isWorking = false
    @State private var importedCount = 0
    @State private var problems: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            dropArea
            if !problems.isEmpty { problemList }
        }
        .navigationTitle("Add References")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
        .fileImporter(
            isPresented: $isPickingFiles,
            allowedContentTypes: [.image],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls): importFiles(urls)
            case .failure(let error): problems = [error.localizedDescription]
            }
        }
    }

    // MARK: - Surface

    private var dropArea: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)

            Text("Drop images here")
                .font(.headline)

            Text("or")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Button("Choose Files…") { isPickingFiles = true }
                    .buttonStyle(.borderedProminent)
                Button("Paste") { pasteFromClipboard() }
                    .buttonStyle(.bordered)
            }
            .disabled(isWorking)

            if isWorking {
                ProgressView().controlSize(.small)
            } else if importedCount > 0 {
                Text("Added \(importedCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(isTargeted ? Color.accentColor.opacity(0.10) : Color.clear)
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(
                    isTargeted ? Color.accentColor : Color.secondary.opacity(0.35),
                    style: StrokeStyle(lineWidth: 2, dash: [8])
                )
                .padding(16)
        }
        .dropDestination(for: URL.self) { urls, _ in
            importFiles(urls)
            return true
        } isTargeted: { isTargeted = $0 }
    }

    private var problemList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(problems, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.quaternary)
    }

    // MARK: - Import

    private func importFiles(_ urls: [URL]) {
        guard let storage else { return }
        let store = AttachmentStore(storage: storage)
        isWorking = true

        var failures: [String] = []
        for url in urls {
            do {
                attach(try store.importImage(at: url))
            } catch {
                failures.append("\(url.lastPathComponent) — \(Self.message(for: error))")
            }
        }

        problems = failures
        isWorking = false
        try? modelContext.save()
    }

    /// Reads an image off the clipboard. The one place the platforms genuinely differ, so it is
    /// isolated here rather than spread through the import path.
    private func pasteFromClipboard() {
        #if os(iOS)
        guard let data = UIPasteboard.general.image?.pngData() else {
            problems = ["The clipboard does not contain an image."]
            return
        }
        #else
        guard let image = NSImage(pasteboard: NSPasteboard.general),
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.representation(using: .png, properties: [:]) else {
            problems = ["The clipboard does not contain an image."]
            return
        }
        #endif

        guard let storage else { return }
        do {
            attach(try AttachmentStore(storage: storage).importImage(data: data))
            problems = []
            try? modelContext.save()
        } catch {
            problems = [Self.message(for: error)]
        }
    }

    private func attach(_ imported: ImportedImage) {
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
        modelContext.insert(resource)

        if let board {
            // Laid out in a loose grid so successive captures do not stack on one another.
            let index = board.placements.count
            let columns = 4
            let spacing = 280.0
            let placement = Placement(
                x: Double(index % columns) * spacing + 160,
                y: Double(index / columns) * spacing + 160,
                width: 240,
                zIndex: index,
                resource: resource,
                board: board
            )
            modelContext.insert(placement)
        }

        importedCount += 1
    }

    // MARK: - Helpers

    /// A title taken from the file, so nothing has to be typed. Naming it later is an edit, not
    /// a prerequisite for saving.
    private static func title(from fileName: String?) -> String {
        guard let fileName, !fileName.isEmpty else { return "Untitled" }
        let base = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        return base.isEmpty ? "Untitled" : base
    }

    /// Plain language, because "unsupportedType" tells the user nothing about what to do next.
    private static func message(for error: Error) -> String {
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
