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

/// What an export produced.
nonisolated struct ArchiveWriteResult: Equatable {
    let folder: URL
    /// Files the library's records named but that were not on disk.
    var missingFiles = 0

    var summary: String {
        guard missingFiles > 0 else { return "Backup written." }
        let files = missingFiles == 1 ? "1 file was" : "\(missingFiles) files were"
        return "Backup written, but \(files) missing from the library and not included."
    }
}

/// One file to move. Carries its own name so the caller can tell which copies succeeded.
nonisolated struct FileCopy: Sendable {
    let source: URL
    let destination: URL
    let key: String
}

nonisolated struct ArchiveCopyPlan: Sendable {
    var copies: [FileCopy] = []
    var unsafeNames = 0
}

/// Writes and reads library backups.
///
/// Restoring **merges**. Anything already present, matched by `portableID`, is left alone. That
/// makes a restore safe to run twice, and it is right for the main case, a fresh install.
///
/// **Every file copy happens off the main actor.** A library is gigabytes, and the file picker's
/// completion handler runs on the main thread. Copying there blocked the main thread until the
/// whole restore finished, which made the picker look frozen and unresponsive. The plan is built
/// on the main actor because it is cheap, and the copying is not.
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

    @discardableResult
    func write(to parent: URL) async throws -> ArchiveWriteResult {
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

        // Records are built first and only name files that are on disk. The copy step then walks
        // those records, so the manifest and the folder cannot disagree about what is included.
        var missing = 0
        let resourceRecords = resources.map {
            Self.record(for: $0, storage: storage, missing: &missing)
        }

        let plan = Self.exportPlan(
            for: resourceRecords, storage: storage, originals: originals, thumbnails: thumbnails
        )
        _ = await Self.performCopies(plan)

        let manifest = LibraryManifest.make(
            exportedAt: Date(),
            resources: resourceRecords,
            collections: collections.map(Self.record),
            boards: boards.map(Self.record)
        )

        let data = try ArchiveCoding.encoder().encode(manifest)
        try data.write(to: folder.appendingPathComponent(Self.manifestName))

        return ArchiveWriteResult(folder: folder, missingFiles: missing)
    }

    // MARK: - Reading

    func read(from folder: URL) async throws -> ArchiveReport {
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

        let incoming = manifest.resources.filter { !alreadyPresent.contains($0.portableID) }
        let plan = Self.importPlan(for: incoming.flatMap(\.attachments), in: folder, storage: storage)
        let copied = await Self.performCopies(plan)

        if plan.unsafeNames > 0 {
            report.skippedUnsafeNames += plan.unsafeNames
            report.problems.append("Some file names in the backup were not ones this app would write, so they were skipped.")
        }

        for record in manifest.resources {
            if alreadyPresent.contains(record.portableID) {
                report.skippedExisting += 1
                continue
            }
            let resource = restore(record, copied: copied, report: &report)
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

    // MARK: - Copying

    /// The expensive part. Off the main actor, so a restore never freezes the interface.
    nonisolated static func performCopies(_ plan: ArchiveCopyPlan) async -> Set<String> {
        await Task.detached(priority: .utility) {
            var done: Set<String> = []
            for copy in plan.copies where FileManager.default.fileExists(atPath: copy.source.path) {
                try? FileManager.default.removeItem(at: copy.destination)
                if (try? FileManager.default.copyItem(at: copy.source, to: copy.destination)) != nil {
                    done.insert(copy.key)
                }
            }
            return done
        }.value
    }

    static func importPlan(for attachments: [AttachmentRecord], in folder: URL, storage: LibraryStorage) -> ArchiveCopyPlan {
        let originals = folder.appendingPathComponent(originalsFolder, isDirectory: true)
        let thumbnails = folder.appendingPathComponent(thumbnailsFolder, isDirectory: true)
        var plan = ArchiveCopyPlan()

        for record in attachments {
            guard let source = ArchiveSafety.resolve(record.storedFileName, in: originals) else {
                plan.unsafeNames += 1
                continue
            }
            plan.copies.append(FileCopy(
                source: source,
                destination: storage.originalURL(for: record.storedFileName),
                key: record.storedFileName
            ))

            if let name = record.thumbnailFileName {
                guard let thumbnailSource = ArchiveSafety.resolve(name, in: thumbnails) else {
                    plan.unsafeNames += 1
                    continue
                }
                plan.copies.append(FileCopy(
                    source: thumbnailSource,
                    destination: storage.thumbnailURL(for: name),
                    key: name
                ))
            }
        }
        return plan
    }

    static func exportPlan(
        for records: [ResourceRecord],
        storage: LibraryStorage,
        originals: URL,
        thumbnails: URL
    ) -> ArchiveCopyPlan {
        var plan = ArchiveCopyPlan()
        for record in records {
            for attachment in record.attachments {
                if let from = ArchiveSafety.resolve(attachment.storedFileName, in: storage.originalsDirectory),
                   let to = ArchiveSafety.resolve(attachment.storedFileName, in: originals) {
                    plan.copies.append(FileCopy(source: from, destination: to, key: attachment.storedFileName))
                }
                if let name = attachment.thumbnailFileName,
                   let from = ArchiveSafety.resolve(name, in: storage.thumbnailsDirectory),
                   let to = ArchiveSafety.resolve(name, in: thumbnails) {
                    plan.copies.append(FileCopy(source: from, destination: to, key: name))
                }
            }
        }
        return plan
    }

    // MARK: - Building models

    private func restore(_ record: ResourceRecord, copied: Set<String>, report: inout ArchiveReport) -> Resource {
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
            restore($0, copied: copied, report: &report)
        }

        context.insert(resource)
        return resource
    }

    private func restore(_ record: AttachmentRecord, copied: Set<String>, report: inout ArchiveReport) -> Attachment? {
        guard copied.contains(record.storedFileName) else {
            report.skippedMissingFiles += 1
            report.problems.append("A file named in the backup is missing, so one reference has no image.")
            return nil
        }

        // A thumbnail that did not survive is recorded as absent rather than pointing at nothing.
        let thumbnail = record.thumbnailFileName.flatMap { copied.contains($0) ? $0 : nil }

        return Attachment(
            portableID: record.portableID,
            storedFileName: record.storedFileName,
            thumbnailFileName: thumbnail,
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

    /// Builds a record, skipping anything the backup cannot contain.
    static func record(for resource: Resource, storage: LibraryStorage, missing: inout Int) -> ResourceRecord {
        var attachments: [AttachmentRecord] = []
        for attachment in resource.attachments {
            guard exists(attachment.storedFileName, in: storage.originalsDirectory) else {
                missing += 1
                continue
            }
            attachments.append(record(for: attachment, storage: storage))
        }

        return ResourceRecord(
            portableID: resource.portableID,
            title: resource.title,
            sourceURL: resource.sourceURL,
            originalSourceText: resource.originalSourceText,
            notes: resource.notes,
            tags: resource.tags,
            createdAt: resource.createdAt,
            updatedAt: resource.updatedAt,
            attachments: attachments
        )
    }

    static func exists(_ name: String, in directory: URL) -> Bool {
        guard let url = ArchiveSafety.resolve(name, in: directory) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    static func record(for attachment: Attachment, storage: LibraryStorage) -> AttachmentRecord {
        // A thumbnail that is not on disk is not named.
        var thumbnail = attachment.thumbnailFileName
        if let name = thumbnail, !exists(name, in: storage.thumbnailsDirectory) {
            thumbnail = nil
        }

        return AttachmentRecord(
            portableID: attachment.portableID,
            storedFileName: attachment.storedFileName,
            thumbnailFileName: thumbnail,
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
