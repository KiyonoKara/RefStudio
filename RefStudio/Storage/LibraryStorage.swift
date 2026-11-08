import Foundation

/// The on-disk layout for everything RefStudio owns.
///
/// Why not let SwiftData choose? Its default puts the store at
/// `~/Library/Application Support/default.store` — a generic path shared with any other
/// app that takes the default, and one that separates the database from the files it
/// describes. A single named directory keeps the library inspectable by hand, movable as
/// a unit, and unambiguous in a backup.
///
/// The layout is deliberately flat and boring:
///
///     RefStudio/
///       RefStudio.store        SwiftData database
///       Library/
///         Originals/           one file per attachment, named by portableID
///         Thumbnails/          bounded-size previews, named by portableID
///       Temp/                  staging for imports, never authoritative
///
/// `Temp/` exists so an interrupted import can be discarded without ever having written
/// into `Library/`. Nothing outside `Library/` is treated as user data.
/// `nonisolated` because this is pure path arithmetic and directory creation. The project sets
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, which would otherwise make every member here
/// main-actor-isolated and force all file work onto the UI thread.
nonisolated struct LibraryStorage {

    /// The directory name RefStudio owns inside Application Support.
    static let folderName = "RefStudio"

    /// Root of everything the app writes.
    let root: URL

    var storeURL: URL {
        root.appendingPathComponent("RefStudio.store", isDirectory: false)
    }

    var libraryDirectory: URL {
        root.appendingPathComponent("Library", isDirectory: true)
    }

    var originalsDirectory: URL {
        libraryDirectory.appendingPathComponent("Originals", isDirectory: true)
    }

    var thumbnailsDirectory: URL {
        libraryDirectory.appendingPathComponent("Thumbnails", isDirectory: true)
    }

    var temporaryDirectory: URL {
        root.appendingPathComponent("Temp", isDirectory: true)
    }

    /// Absolute location of a stored original, given the name recorded on an `Attachment`.
    func originalURL(for fileName: String) -> URL {
        originalsDirectory.appendingPathComponent(fileName, isDirectory: false)
    }

    /// Absolute location of a stored thumbnail.
    func thumbnailURL(for fileName: String) -> URL {
        thumbnailsDirectory.appendingPathComponent(fileName, isDirectory: false)
    }

    /// File name for an original, derived only from our own identifier.
    ///
    /// Never built from a remote or user-supplied name. Those are display metadata, not
    /// paths, and treating them as paths is how directory traversal gets in.
    func originalFileName(for portableID: UUID, pathExtension: String) -> String {
        pathExtension.isEmpty
            ? portableID.uuidString
            : "\(portableID.uuidString).\(pathExtension.lowercased())"
    }

    /// Resolves the Application Support location and creates the directory tree.
    ///
    /// Idempotent — safe to call on every launch.
    static func makeDefault(fileManager: FileManager = .default) throws -> LibraryStorage {
        let base = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let storage = LibraryStorage(root: base.appendingPathComponent(folderName, isDirectory: true))
        try storage.createDirectories(fileManager: fileManager)
        return storage
    }

    /// Creates every directory in the layout. Safe to call repeatedly.
    func createDirectories(fileManager: FileManager = .default) throws {
        for directory in [root, libraryDirectory, originalsDirectory, thumbnailsDirectory, temporaryDirectory] {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }
}
