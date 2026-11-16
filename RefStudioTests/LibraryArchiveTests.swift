import Testing
import Foundation
import SwiftData
@testable import RefStudio

@MainActor
@Suite("Library backup")
struct LibraryArchiveTests {

    // MARK: - Fixtures

    private func makeContainer() throws -> ModelContainer {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).store")
        let schema = Schema([Resource.self, ResourceGroup.self, RefStudio.Attachment.self, Board.self, Placement.self])
        return try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
    }

    private func makeStorage() throws -> LibraryStorage {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let storage = LibraryStorage(root: root)
        try storage.createDirectories()
        return storage
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func writeManifest(_ manifest: LibraryManifest, to folder: URL) throws {
        let data = try ArchiveCoding.encoder().encode(manifest)
        try data.write(to: folder.appendingPathComponent(LibraryArchiver.manifestName))
    }

    /// A small library with one reference, one collection, and one board holding a locked item.
    private func buildSourceLibrary() throws -> (ModelContext, LibraryStorage, UUID) {
        let storage = try makeStorage()
        let context = ModelContext(try makeContainer())

        let attachmentID = UUID()
        let attachment = RefStudio.Attachment(
            portableID: attachmentID,
            storedFileName: "\(attachmentID.uuidString).png",
            thumbnailFileName: "\(attachmentID.uuidString).jpg",
            originalFileName: "hand.png",
            typeIdentifier: "public.png",
            byteCount: 12,
            pixelWidth: 800,
            pixelHeight: 600,
            contentHash: "abc",
            frameCount: 1
        )
        let resource = Resource(title: "Hand study", notes: "shading", tags: ["hands"])
        resource.attachments = [attachment]
        context.insert(resource)

        let collection = ResourceGroup(name: "Hands")
        context.insert(collection)
        collection.resources = [resource]

        let board = Board(name: "Warmups")
        context.insert(board)
        context.insert(Placement(
            x: 120, y: 240, width: 300, zIndex: 2,
            isLocked: true, resource: resource, board: board
        ))

        try context.save()

        try Data("png".utf8).write(to: storage.originalURL(for: attachment.storedFileName))
        try Data("jpg".utf8).write(to: storage.thumbnailURL(for: attachment.thumbnailFileName ?? ""))

        return (context, storage, attachmentID)
    }

    // MARK: - Round trip

    @Test("a backup restores into an empty library")
    func restoresIntoAFreshInstall() async throws {
        let (sourceContext, sourceStorage, _) = try buildSourceLibrary()
        let exportParent = try makeFolder()

        let folder = try await LibraryArchiver(context: sourceContext, storage: sourceStorage)
            .write(to: exportParent).folder

        let freshStorage = try makeStorage()
        let freshContext = ModelContext(try makeContainer())
        let report = try await LibraryArchiver(context: freshContext, storage: freshStorage).read(from: folder)

        #expect(report.addedResources == 1)
        #expect(report.addedCollections == 1)
        #expect(report.addedBoards == 1)
        #expect(report.problems.isEmpty)

        let resource = try #require(try freshContext.fetch(FetchDescriptor<Resource>()).first)
        #expect(resource.title == "Hand study")
        #expect(resource.notes == "shading")
        #expect(resource.tags == ["hands"])

        // The file came with it, not just the record.
        let attachment = try #require(resource.attachments.first)
        #expect(attachment.pixelWidth == 800)
        #expect(FileManager.default.fileExists(
            atPath: freshStorage.originalURL(for: attachment.storedFileName).path
        ))

        // Board geometry is the part that would be easiest to lose silently.
        let placement = try #require(try freshContext.fetch(FetchDescriptor<Placement>()).first)
        #expect(placement.x == 120)
        #expect(placement.y == 240)
        #expect(placement.width == 300)
        #expect(placement.isLocked)
        #expect(placement.resource?.title == "Hand study")

        let collection = try #require(try freshContext.fetch(FetchDescriptor<ResourceGroup>()).first)
        #expect(collection.name == "Hands")
        #expect(collection.resources.count == 1)
    }

    @Test("restoring twice changes nothing the second time")
    func restoreIsIdempotent() async throws {
        let (sourceContext, sourceStorage, _) = try buildSourceLibrary()
        let folder = try await LibraryArchiver(context: sourceContext, storage: sourceStorage)
            .write(to: try makeFolder()).folder

        let freshStorage = try makeStorage()
        let freshContext = ModelContext(try makeContainer())
        let archiver = LibraryArchiver(context: freshContext, storage: freshStorage)

        let first = try await archiver.read(from: folder)
        let second = try await archiver.read(from: folder)

        #expect(first.addedResources == 1)
        #expect(second.addedResources == 0)
        #expect(second.skippedExisting == 1)
        #expect(try freshContext.fetch(FetchDescriptor<Resource>()).count == 1)
    }

    // MARK: - Refusals

    @Test("refuses a backup written by a newer version")
    func refusesNewerVersion() async throws {
        let folder = try makeFolder()
        var manifest = LibraryManifest.make(exportedAt: Date(), resources: [], collections: [], boards: [])
        manifest.formatVersion = LibraryManifest.currentVersion + 1
        try writeManifest(manifest, to: folder)

        let archiver = LibraryArchiver(context: ModelContext(try makeContainer()), storage: try makeStorage())

        await #expect(throws: ArchiveProblem.unsupportedVersion(LibraryManifest.currentVersion + 1)) {
            try await archiver.read(from: folder)
        }
    }

    @Test("refuses a folder with no manifest")
    func refusesMissingManifest() async throws {
        let archiver = LibraryArchiver(context: ModelContext(try makeContainer()), storage: try makeStorage())

        await #expect(throws: ArchiveProblem.unreadableManifest) {
            try await archiver.read(from: try makeFolder())
        }
    }

    @Test("refuses a manifest that is not JSON")
    func refusesCorruptManifest() async throws {
        let folder = try makeFolder()
        try Data("not json at all".utf8)
            .write(to: folder.appendingPathComponent(LibraryArchiver.manifestName))

        let archiver = LibraryArchiver(context: ModelContext(try makeContainer()), storage: try makeStorage())

        await #expect(throws: ArchiveProblem.unreadableManifest) {
            try await archiver.read(from: folder)
        }
    }

    // MARK: - Filename safety

    /// A backup is a folder someone else could have edited. Nothing in the manifest is trusted as
    /// a path.
    @Test("refuses file names that could escape the folder", arguments: [
        "../../../etc/passwd",
        "..",
        "/etc/passwd",
        "nested/file.png",
        "back\\slash.png",
        ".hidden",
        "not-a-uuid.png",
        "",
        "\(UUID().uuidString).png.exe",
        "\(UUID().uuidString).toolongextension",
    ])
    func refusesUnsafeNames(_ name: String) {
        #expect(!ArchiveSafety.isSafeFileName(name))
    }

    @Test("accepts the names this app writes")
    func acceptsOurNames() {
        let id = UUID().uuidString
        #expect(ArchiveSafety.isSafeFileName("\(id).png"))
        #expect(ArchiveSafety.isSafeFileName("\(id).jpg"))
        #expect(ArchiveSafety.isSafeFileName("\(id).heic"))
    }

    @Test("resolving a name keeps the result inside the folder")
    func resolveStaysInside() async throws {
        let base = URL(fileURLWithPath: "/tmp/library/Originals")

        #expect(ArchiveSafety.resolve("../../etc/passwd", in: base) == nil)

        let safe = try #require(ArchiveSafety.resolve("\(UUID().uuidString).png", in: base))
        #expect(safe.path.hasPrefix(base.path + "/"))
    }

    @Test("a manifest naming an unsafe file is reported, not followed")
    func unsafeFileNameInManifestIsSkipped() async throws {
        let folder = try makeFolder()
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent(LibraryArchiver.originalsFolder),
            withIntermediateDirectories: true
        )

        let manifest = LibraryManifest.make(
            exportedAt: Date(),
            resources: [
                ResourceRecord(
                    portableID: UUID(),
                    title: "Sketchy",
                    sourceURL: nil,
                    originalSourceText: nil,
                    notes: nil,
                    tags: [],
                    createdAt: Date(),
                    updatedAt: Date(),
                    attachments: [
                        AttachmentRecord(
                            portableID: UUID(),
                            storedFileName: "../../../../etc/passwd",
                            thumbnailFileName: nil,
                            originalFileName: nil,
                            typeIdentifier: "public.png",
                            byteCount: 1,
                            pixelWidth: 1,
                            pixelHeight: 1,
                            contentHash: "",
                            frameCount: 1,
                            createdAt: Date()
                        )
                    ]
                )
            ],
            collections: [],
            boards: []
        )
        try writeManifest(manifest, to: folder)

        let context = ModelContext(try makeContainer())
        let report = try await LibraryArchiver(context: context, storage: try makeStorage()).read(from: folder)

        #expect(report.skippedUnsafeNames == 1)
        // The reference survives without its file, rather than the file being written outside the
        // library.
        #expect(report.addedResources == 1)
        #expect(!FileManager.default.fileExists(atPath: "/etc/passwd.refstudio-test"))
    }

    // MARK: - Partial damage

    @Test("a missing file is reported and the reference is kept")
    func missingFileIsReported() async throws {
        let (sourceContext, sourceStorage, attachmentID) = try buildSourceLibrary()
        let folder = try await LibraryArchiver(context: sourceContext, storage: sourceStorage)
            .write(to: try makeFolder()).folder

        // Simulate a backup that lost a file.
        try FileManager.default.removeItem(
            at: folder
                .appendingPathComponent(LibraryArchiver.originalsFolder)
                .appendingPathComponent("\(attachmentID.uuidString).png")
        )

        let freshContext = ModelContext(try makeContainer())
        let report = try await LibraryArchiver(context: freshContext, storage: try makeStorage()).read(from: folder)

        #expect(report.addedResources == 1)
        #expect(report.skippedMissingFiles == 1)
        #expect(!report.problems.isEmpty)

        let resource = try #require(try freshContext.fetch(FetchDescriptor<Resource>()).first)
        #expect(resource.title == "Hand study")
        #expect(resource.attachments.isEmpty)
    }

    @Test("geometry that could not be right is skipped", arguments: [
        (0.0, 0.0, 0.0),
        (0.0, 0.0, -5.0),
        (Double.infinity, 0.0, 100.0),
        (Double.nan, 0.0, 100.0),
        (0.0, 0.0, 1e9),
        (1e12, 0.0, 100.0),
    ])
    func refusesBadGeometry(_ x: Double, _ y: Double, _ width: Double) {
        #expect(!ArchiveSafety.isPlausibleGeometry(x: x, y: y, width: width))
    }

    @Test("ordinary geometry passes")
    func acceptsGoodGeometry() {
        #expect(ArchiveSafety.isPlausibleGeometry(x: 0, y: 0, width: 240))
        #expect(ArchiveSafety.isPlausibleGeometry(x: -5000, y: 12000, width: 1))
    }

    // MARK: - Format

    @Test("the manifest is readable text, not a blob")
    func manifestIsReadable() async throws {
        let manifest = LibraryManifest.make(exportedAt: Date(), resources: [], collections: [], boards: [])
        let data = try ArchiveCoding.encoder().encode(manifest)
        let text = try #require(String(data: data, encoding: .utf8))

        #expect(text.contains("\n"), "should be indented")
        #expect(text.contains("\"formatVersion\""))
        #expect(text.contains("\"boards\""))
    }

    @Test("a manifest survives a write and read unchanged")
    func manifestRoundTrips() async throws {
        let manifest = LibraryManifest.make(
            exportedAt: Date(timeIntervalSince1970: 1_700_000_000),
            resources: [],
            collections: [CollectionRecord(
                portableID: UUID(),
                name: "Hands",
                descriptionText: "practice",
                tags: ["study"],
                resourceIDs: []
            )],
            boards: []
        )

        let data = try ArchiveCoding.encoder().encode(manifest)
        let decoded = try ArchiveCoding.decoder().decode(LibraryManifest.self, from: data)

        #expect(decoded == manifest)
    }

    @Test("every problem explains itself")
    func problemsAreExplainable() {
        let problems: [ArchiveProblem] = [
            .unreadableManifest,
            .unsupportedVersion(9),
            .tooManyFiles(50_000),
            .archiveTooLarge(9_000_000_000),
        ]
        for problem in problems {
            #expect(problem.message.count > 20)
        }
    }
}
