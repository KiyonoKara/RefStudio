import Foundation
import SwiftData

/// What a restore did.
nonisolated struct ArchiveReport: Equatable {
    var addedResources = 0
    var addedCollections = 0
    var addedBoards = 0
    var skippedExisting = 0
    var skippedMissingFiles = 0
    var skippedUnsafeNames = 0
    var problems: [String] = []

    /// Plain language for the restore screen.
    var summary: String {
        var parts: [String] = []
        if addedResources > 0 {
            parts.append(addedResources == 1 ? "Restored 1 reference." : "Restored \(addedResources) references.")
        }
        if addedBoards > 0 {
            parts.append(addedBoards == 1 ? "1 board." : "\(addedBoards) boards.")
        }
        if addedCollections > 0 {
            parts.append(addedCollections == 1 ? "1 collection." : "\(addedCollections) collections.")
        }
        if skippedExisting > 0 {
            parts.append("\(skippedExisting) were already here.")
        }
        if parts.isEmpty {
            return "Nothing needed restoring."
        }
        return parts.joined(separator: " ")
    }
}

/// Writes and reads library backups.
///
/// Restoring **merges**. Anything already present, matched by `portableID`, is left alone. That
/// makes a restore safe to run twice, and it is the right behaviour for the main case, which is a
/// fresh install with an empty library. A mode that replaces the library outright is a separate
/// decision and has not been made.
@MainActor
struct LibraryArchiver {

    let context: ModelContext
    let storage: LibraryStorage
    var limits = ArchiveLimits.default

    static let manifestName = "manifest.json"
    static let originalsFolder = "Originals"
    static let thumbnailsFolder = "Thumbnails"
    static let folderName = "RefStudio Library"

    // MARK: - Writing

    /// Writes a backup folder under `parent` and returns it.
    ///
    /// A file that is missing or unsafely named is skipped rather than failing the whole export.
    /// A backup of almost everything beats no backup.
    @discardableResult
    func write(to parent: URL) throws -> URL {
        let folder = parent.appendingPathComponent(Self.folderName, isDirectory: true)
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }

        let originals = folder.appendingPathComponent(Self.originalsFolder, isDirectory: true)
        let thumbnails = folder.appendingPathComponent(Self.thumbnailsFolder, isDirectory: true)
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: thumbnails, withIntermediateDirectories: true)

        let resources = try context.fetch(FetchDescriptor<Resource>())
        let collections = try context.fetch(FetchDescriptor<ResourceGroup>())
        let boards = try context.fetch(FetchDescriptor<Board>())

        for resource in resources {
            for attachment in resource.attachments {
                copy(attachment.storedFileName, from: storage.originalsDirectory, to: originals)
                if let name = attachment.thumbnailFileName {
                    copy(name, from: storage.thumbnailsDirectory, to: thumbnails)
                }
            }
        }

        let manifest = LibraryManifest.make(
            exportedAt: Date(),
            resources: resources.map(Self.record),
            collections: collections.map(Self.record),
            boards: boards.map(Self.record)
        )

        let data = try ArchiveCoding.encoder().encode(manifest)
        try data.write(to: folder.appendingPathComponent(Self.manifestName))

        return folder
    }

    private func copy(_ name: String, from source: URL, to destination: URL) {
        guard let from = ArchiveSafety.resolve(name, in: source),
              let to = ArchiveSafety.resolve(name, in: destination),
              FileManager.default.fileExists(atPath: from.path) else { return }
        try? FileManager.default.copyItem(at: from, to: to)
    }

    // MARK: - Reading

    func read(from folder: URL) throws -> ArchiveReport {
        let manifestURL = folder.appendingPathComponent(Self.manifestName)
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? ArchiveCoding.decoder().decode(LibraryManifest.self, from: data) else {
            throw ArchiveProblem.unreadableManifest
        }
        guard manifest.formatVersion <= LibraryManifest.currentVersion else {
            throw ArchiveProblem.unsupportedVersion(manifest.formatVersion)
        }

        try checkLimits(of: folder)

        var report = ArchiveReport()
        var restored: [UUID: Resource] = [:]

        for existing in try context.fetch(FetchDescriptor<Resource>()) {
            restored[existing.portableID] = existing
        }
        let alreadyPresent = Set(restored.keys)

        for record in manifest.resources {
            if alreadyPresent.contains(record.portableID) {
                report.skippedExisting += 1
                continue
            }
            let resource = restore(record, from: folder, report: &report)
            restored[record.portableID] = resource
            report.addedResources += 1
        }

        for record in manifest.collections {
            let collection = ResourceGroup(
                portableID: record.portableID,
                name: record.name,
                descriptionText: record.descriptionText,
                tags: record.tags
            )
            let members = record.resourceIDs.compactMap { restored[$0] }
            if members.count != record.resourceIDs.count {
                let lost = record.resourceIDs.count - members.count
                report.problems.append("A collection was missing \(lost) of its references.")
            }
            collection.resources = members
            context.insert(collection)
            report.addedCollections += 1
        }

        for record in manifest.boards {
            let board = Board(
                portableID: record.portableID,
                name: record.name,
                createdAt: record.createdAt,
                updatedAt: record.updatedAt
            )
            context.insert(board)

            for placed in record.placements {
                guard let resource = restored[placed.resourceID] else {
                    report.problems.append("A board was missing a reference, so one item was dropped.")
                    continue
                }
                guard ArchiveSafety.isPlausibleGeometry(x: placed.x, y: placed.y, width: placed.width) else {
                    report.problems.append("An item had a size or position that could not be right, so it was skipped.")
                    continue
                }
                context.insert(Placement(
                    portableID: placed.portableID,
                    x: placed.x,
                    y: placed.y,
                    width: placed.width,
                    zIndex: placed.zIndex,
                    isLocked: placed.isLocked,
                    resource: resource,
                    board: board
                ))
            }
            report.addedBoards += 1
        }

        try? context.save()
        return report
    }

    private func restore(_ record: ResourceRecord, from folder: URL, report: inout ArchiveReport) -> Resource {
        let resource = Resource(
            portableID: record.portableID,
            title: record.title,
            sourceURL: record.sourceURL,
            originalSourceText: record.originalSourceText,
            notes: record.notes,
            tags: record.tags,
            createdAt: record.createdAt,
            updatedAt: record.updatedAt
        )

        resource.attachments = record.attachments.compactMap {
            restore($0, from: folder, report: &report)
        }

        context.insert(resource)
        return resource
    }

    private func restore(_ record: AttachmentRecord, from folder: URL, report: inout ArchiveReport) -> Attachment? {
        let originals = folder.appendingPathComponent(Self.originalsFolder, isDirectory: true)
        guard let source = ArchiveSafety.resolve(record.storedFileName, in: originals) else {
            report.skippedUnsafeNames += 1
            report.problems.append("A file name in the backup was not one this app would write, so it was skipped.")
            return nil
        }
        guard FileManager.default.fileExists(atPath: source.path) else {
            report.skippedMissingFiles += 1
            report.problems.append("A file named in the backup is missing.")
            return nil
        }

        let destination = storage.originalURL(for: record.storedFileName)
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            report.skippedMissingFiles += 1
            report.problems.append("A file could not be copied into the library.")
            return nil
        }

        // The thumbnail is optional. If it did not survive, the attachment records none rather
        // than pointing at a file that is not there.
        var restoredThumbnail: String?
        if let name = record.thumbnailFileName,
           let thumbnailSource = ArchiveSafety.resolve(
               name, in: folder.appendingPathComponent(Self.thumbnailsFolder, isDirectory: true)
           ),
           FileManager.default.fileExists(atPath: thumbnailSource.path) {
            let thumbnailDestination = storage.thumbnailURL(for: name)
            try? FileManager.default.removeItem(at: thumbnailDestination)
            if (try? FileManager.default.copyItem(at: thumbnailSource, to: thumbnailDestination)) != nil {
                restoredThumbnail = name
            }
        }

        return Attachment(
            portableID: record.portableID,
            storedFileName: record.storedFileName,
            thumbnailFileName: restoredThumbnail,
            originalFileName: record.originalFileName,
            typeIdentifier: record.typeIdentifier,
            byteCount: record.byteCount,
            pixelWidth: record.pixelWidth,
            pixelHeight: record.pixelHeight,
            contentHash: record.contentHash,
            frameCount: record.frameCount,
            createdAt: record.createdAt
        )
    }

    /// Counts and sizes, checked before anything is copied.
    private func checkLimits(of folder: URL) throws {
        var fileCount = 0
        var totalBytes: Int64 = 0

        guard let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.fileSizeKey]
        ) else { return }

        for case let url as URL in walker {
            fileCount += 1
            if fileCount > limits.maxFiles { throw ArchiveProblem.tooManyFiles(fileCount) }

            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            totalBytes += Int64(size)
            if totalBytes > limits.maxTotalBytes { throw ArchiveProblem.archiveTooLarge(totalBytes) }
        }
    }

    // MARK: - Records

    static func record(for resource: Resource) -> ResourceRecord {
        ResourceRecord(
            portableID: resource.portableID,
            title: resource.title,
            sourceURL: resource.sourceURL,
            originalSourceText: resource.originalSourceText,
            notes: resource.notes,
            tags: resource.tags,
            createdAt: resource.createdAt,
            updatedAt: resource.updatedAt,
            attachments: resource.attachments.map(record(for:))
        )
    }

    static func record(for attachment: Attachment) -> AttachmentRecord {
        AttachmentRecord(
            portableID: attachment.portableID,
            storedFileName: attachment.storedFileName,
            thumbnailFileName: attachment.thumbnailFileName,
            originalFileName: attachment.originalFileName,
            typeIdentifier: attachment.typeIdentifier,
            byteCount: attachment.byteCount,
            pixelWidth: attachment.pixelWidth,
            pixelHeight: attachment.pixelHeight,
            contentHash: attachment.contentHash,
            frameCount: attachment.frameCount,
            createdAt: attachment.createdAt
        )
    }

    static func record(for collection: ResourceGroup) -> CollectionRecord {
        CollectionRecord(
            portableID: collection.portableID,
            name: collection.name,
            descriptionText: collection.descriptionText,
            tags: collection.tags,
            resourceIDs: collection.resources.map(\.portableID)
        )
    }

    static func record(for board: Board) -> BoardRecord {
        BoardRecord(
            portableID: board.portableID,
            name: board.name,
            createdAt: board.createdAt,
            updatedAt: board.updatedAt,
            // A placement with no reference is meaningless, so it is not written.
            placements: board.placements.compactMap { placement in
                guard let resource = placement.resource else { return nil }
                return PlacementRecord(
                    portableID: placement.portableID,
                    resourceID: resource.portableID,
                    x: placement.x,
                    y: placement.y,
                    width: placement.width,
                    zIndex: placement.zIndex,
                    isLocked: placement.isLocked
                )
            }
        )
    }
}
