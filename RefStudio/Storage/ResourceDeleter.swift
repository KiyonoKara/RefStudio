import Foundation
import SwiftData

/// Deletes references and the files behind them.
///
/// SwiftData removes the rows. It knows nothing about the files, so if this step is skipped the
/// library quietly accumulates orphans. Those files appear nowhere in the app, are never cleaned
/// up, and are invisible until someone looks at the disk.
@MainActor
struct ResourceDeleter {

    let context: ModelContext
    let storage: LibraryStorage

    /// Boards this reference sits on, so the user can be told what deleting it will affect.
    static func boardsContaining(_ resource: Resource) -> [Board] {
        resource.placements
            .compactMap(\.board)
            .reduce(into: [Board]()) { boards, board in
                if !boards.contains(where: { $0 === board }) { boards.append(board) }
            }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// Deletes the references and their files. Returns how many files were removed.
    ///
    /// Rows go first, files second. If a file removal fails the result is an orphan file, which
    /// is invisible and harmless. The other order would leave a row pointing at a file that is
    /// gone, which shows up in the interface as a broken reference.
    @discardableResult
    func delete(_ resources: [Resource]) async -> Int {
        let files = resources.flatMap { Self.fileURLs(for: $0, in: storage) }

        for resource in resources {
            context.delete(resource)
        }
        try? context.save()

        return await Self.removeFiles(files)
    }

    static func fileURLs(for resource: Resource, in storage: LibraryStorage) -> [URL] {
        resource.attachments.flatMap { attachment -> [URL] in
            var urls: [URL] = []
            if !attachment.storedFileName.isEmpty {
                urls.append(storage.originalURL(for: attachment.storedFileName))
            }
            if let thumbnail = attachment.thumbnailFileName {
                urls.append(storage.thumbnailURL(for: thumbnail))
            }
            return urls
        }
    }

    /// Off the main actor. Removing a few files is quick, but a large library on a slow volume
    /// should not stall the interface.
    nonisolated static func removeFiles(_ urls: [URL]) async -> Int {
        await Task.detached(priority: .utility) {
            var removed = 0
            for url in urls where FileManager.default.fileExists(atPath: url.path) {
                if (try? FileManager.default.removeItem(at: url)) != nil { removed += 1 }
            }
            return removed
        }.value
    }
}

/// The words shown before a reference is deleted.
///
/// Separated so the phrasing can be tested. A delete with no warning is the fastest way to make
/// someone lose work they meant to keep.
nonisolated enum DeleteWarning {
    static func message(boardCount: Int) -> String {
        switch boardCount {
        case 0:
            return "This deletes the reference and its file. It cannot be undone."
        case 1:
            return "This reference is on one board. Deleting it removes it from that board and deletes the file. It cannot be undone."
        default:
            return "This reference is on \(boardCount) boards. Deleting it removes it from all of them and deletes the file. It cannot be undone."
        }
    }
}
