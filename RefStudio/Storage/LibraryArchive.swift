import Foundation

/// The on disk format for a library backup.
///
/// A folder holding `manifest.json` plus the files it names. The manifest is readable in a text
/// editor on purpose. If this app ever stops existing, the backup should still make sense to a
/// person and to any other program.
///
/// References are by `portableID`, never by title. The first version of this code used titles,
/// which silently breaks the moment two references share a name.
nonisolated struct LibraryManifest: Codable, Equatable {

    /// Bumped when the shape changes. A reader refuses versions it does not recognise rather than
    /// guessing at fields it has never seen.
    static let currentVersion = 1

    var formatVersion: Int
    var exportedAt: Date
    var resources: [ResourceRecord]
    var collections: [CollectionRecord]
    var boards: [BoardRecord]

    static func make(
        exportedAt: Date,
        resources: [ResourceRecord],
        collections: [CollectionRecord],
        boards: [BoardRecord]
    ) -> LibraryManifest {
        LibraryManifest(
            formatVersion: currentVersion,
            exportedAt: exportedAt,
            resources: resources,
            collections: collections,
            boards: boards
        )
    }
}

nonisolated struct ResourceRecord: Codable, Equatable {
    var portableID: UUID
    var title: String
    var sourceURL: String?
    var originalSourceText: String?
    var notes: String?
    var tags: [String]
    var createdAt: Date
    var updatedAt: Date
    var attachments: [AttachmentRecord]
}

nonisolated struct AttachmentRecord: Codable, Equatable {
    var portableID: UUID
    var storedFileName: String
    var thumbnailFileName: String?
    var originalFileName: String?
    var typeIdentifier: String
    var byteCount: Int
    var pixelWidth: Int
    var pixelHeight: Int
    var contentHash: String
    var frameCount: Int
    var createdAt: Date
}

nonisolated struct CollectionRecord: Codable, Equatable {
    var portableID: UUID
    var name: String
    var descriptionText: String?
    var tags: [String]
    /// Members, by `portableID`.
    var resourceIDs: [UUID]
}

nonisolated struct BoardRecord: Codable, Equatable {
    var portableID: UUID
    var name: String
    var createdAt: Date
    var updatedAt: Date
    var placements: [PlacementRecord]
}

nonisolated struct PlacementRecord: Codable, Equatable {
    var portableID: UUID
    /// The reference this sits on a board, by `portableID`.
    var resourceID: UUID
    var x: Double
    var y: Double
    var width: Double
    var zIndex: Int
    var isLocked: Bool
}

// MARK: - Limits

/// Ceilings for reading a backup we did not necessarily write.
nonisolated struct ArchiveLimits {
    var maxFiles = 20_000
    var maxTotalBytes: Int64 = 8 * 1024 * 1024 * 1024

    static let `default` = ArchiveLimits()
}

// MARK: - Problems

nonisolated enum ArchiveProblem: Error, Equatable {
    case unreadableManifest
    case unsupportedVersion(Int)
    case tooManyFiles(Int)
    case archiveTooLarge(Int64)

    var message: String {
        switch self {
        case .unreadableManifest:
            return "That folder does not contain a readable RefStudio backup."
        case .unsupportedVersion(let version):
            return "That backup was made by a newer version of RefStudio (format \(version))."
        case .tooManyFiles(let count):
            return "That backup holds \(count) files, which is more than this app will open."
        case .archiveTooLarge(let bytes):
            return "That backup is \(bytes / 1_048_576) MB, which is larger than this app will open."
        }
    }
}

// MARK: - Safety

/// Rules for anything read out of a backup folder.
///
/// A backup is a folder someone else could have edited, or that could have been damaged. Nothing
/// in the manifest is trusted as a path.
nonisolated enum ArchiveSafety {

    /// A filename we are willing to join onto a directory.
    ///
    /// We write these as `<uuid>.<extension>`, so anything else is either corruption or an attempt
    /// to escape the folder. Both are refused.
    static func isSafeFileName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 64 else { return false }
        guard !name.contains("/"), !name.contains("\\"), !name.contains("..") else { return false }
        guard !name.hasPrefix(".") else { return false }

        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let stem = parts.first, let suffix = parts.last else { return false }
        guard UUID(uuidString: String(stem)) != nil else { return false }
        guard !suffix.isEmpty, suffix.count <= 8,
              suffix.allSatisfy({ $0.isLetter || $0.isNumber }) else { return false }

        return true
    }

    /// Joins a name onto a directory and proves the result stayed inside it.
    ///
    /// The filename check should already have caught everything. This is the second lock on the
    /// same door, because the cost of being wrong here is writing outside the library.
    static func resolve(_ name: String, in directory: URL) -> URL? {
        guard isSafeFileName(name) else { return nil }
        let base = directory.standardizedFileURL
        let candidate = base.appendingPathComponent(name).standardizedFileURL
        guard candidate.path.hasPrefix(base.path + "/") else { return nil }
        return candidate
    }

    /// A placement's geometry, checked for values a board could not have produced.
    static func isPlausibleGeometry(x: Double, y: Double, width: Double) -> Bool {
        guard x.isFinite, y.isFinite, width.isFinite else { return false }
        guard width >= 1, width <= 100_000 else { return false }
        guard abs(x) <= 10_000_000, abs(y) <= 10_000_000 else { return false }
        return true
    }
}

// MARK: - Coding

nonisolated enum ArchiveCoding {
    /// Sorted and indented so the manifest is pleasant to read and diffs cleanly.
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
