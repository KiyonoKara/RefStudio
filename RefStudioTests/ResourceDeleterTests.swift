import Testing
import Foundation
import SwiftData
@testable import RefStudio

@MainActor
@Suite("Resource deletion")
struct ResourceDeleterTests {

    private func makeContainer() throws -> ModelContainer {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).store")
        let schema = Schema([Resource.self, ResourceGroup.self, Attachment.self, Board.self, Placement.self])
        return try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
    }

    private func makeStorage() throws -> LibraryStorage {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let storage = LibraryStorage(root: root)
        try storage.createDirectories()
        return storage
    }

    /// Puts real files on disk, so deletion has something to actually remove.
    private func writeFiles(for attachment: RefStudio.Attachment, in storage: LibraryStorage) throws {
        try Data("original".utf8).write(to: storage.originalURL(for: attachment.storedFileName))
        if let thumbnail = attachment.thumbnailFileName {
            try Data("thumb".utf8).write(to: storage.thumbnailURL(for: thumbnail))
        }
    }

    private func makeAttachment() -> RefStudio.Attachment {
        let id = UUID()
        return Attachment(
            portableID: id,
            storedFileName: "\(id.uuidString).png",
            thumbnailFileName: "\(id.uuidString).jpg"
        )
    }

    @Test("deletes the files behind a reference")
    func deletesFiles() async throws {
        let storage = try makeStorage()
        let context = ModelContext(try makeContainer())

        let attachment = makeAttachment()
        let resource = Resource(title: "Sketch")
        resource.attachments = [attachment]
        context.insert(resource)
        try context.save()
        try writeFiles(for: attachment, in: storage)

        // Captured before the delete, since the object is gone afterwards.
        let originalURL = storage.originalURL(for: attachment.storedFileName)
        let thumbnailURL = storage.thumbnailURL(for: attachment.thumbnailFileName ?? "")
        #expect(FileManager.default.fileExists(atPath: originalURL.path))

        let removed = await ResourceDeleter(context: context, storage: storage).delete([resource])

        #expect(removed == 2)
        #expect(!FileManager.default.fileExists(atPath: originalURL.path))
        #expect(!FileManager.default.fileExists(atPath: thumbnailURL.path))
    }

    @Test("removes the attachment rows too")
    func removesAttachments() async throws {
        let storage = try makeStorage()
        let context = ModelContext(try makeContainer())

        let resource = Resource(title: "Sketch")
        resource.attachments = [makeAttachment()]
        context.insert(resource)
        try context.save()

        await ResourceDeleter(context: context, storage: storage).delete([resource])

        #expect(try context.fetch(FetchDescriptor<RefStudio.Attachment>()).isEmpty)
        #expect(try context.fetch(FetchDescriptor<Resource>()).isEmpty)
    }

    /// Without this the placement survives with no resource and draws an empty box on a board
    /// forever, with no way to tell what it used to be.
    @Test("removes the reference from every board it sits on, and leaves the boards alone")
    func removesPlacementsEverywhere() async throws {
        let storage = try makeStorage()
        let context = ModelContext(try makeContainer())

        let resource = Resource(title: "Sketch")
        let firstBoard = Board(name: "Alpha")
        let secondBoard = Board(name: "Beta")
        context.insert(resource)
        context.insert(firstBoard)
        context.insert(secondBoard)
        context.insert(Placement(x: 0, y: 0, resource: resource, board: firstBoard))
        context.insert(Placement(x: 1, y: 1, resource: resource, board: secondBoard))
        try context.save()

        #expect(try context.fetch(FetchDescriptor<Placement>()).count == 2)

        await ResourceDeleter(context: context, storage: storage).delete([resource])

        #expect(try context.fetch(FetchDescriptor<Placement>()).isEmpty)
        #expect(try context.fetch(FetchDescriptor<Board>()).count == 2)
    }

    @Test("reports which boards a reference sits on, once each")
    func reportsBoards() throws {
        let context = ModelContext(try makeContainer())

        let resource = Resource(title: "Sketch")
        let board = Board(name: "Alpha")
        context.insert(resource)
        context.insert(board)
        // Two placements on the same board, which should still count as one board.
        context.insert(Placement(x: 0, y: 0, resource: resource, board: board))
        context.insert(Placement(x: 10, y: 10, resource: resource, board: board))
        try context.save()

        #expect(ResourceDeleter.boardsContaining(resource).map(\.name) == ["Alpha"])
    }

    @Test("a reference on no boards reports none")
    func reportsNoBoards() throws {
        let context = ModelContext(try makeContainer())
        let resource = Resource(title: "Loose")
        context.insert(resource)
        try context.save()

        #expect(ResourceDeleter.boardsContaining(resource).isEmpty)
    }

    @Test("deleting a reference that has no files still works")
    func handlesMissingFiles() async throws {
        let storage = try makeStorage()
        let context = ModelContext(try makeContainer())

        let resource = Resource(title: "Bookmark")
        context.insert(resource)
        try context.save()

        let removed = await ResourceDeleter(context: context, storage: storage).delete([resource])

        #expect(removed == 0)
        #expect(try context.fetch(FetchDescriptor<Resource>()).isEmpty)
    }

    // MARK: - Wording

    @Test("the warning says what will happen", arguments: [
        (0, "This deletes the reference and its file."),
        (1, "This reference is on one board."),
        (3, "This reference is on 3 boards."),
    ])
    func warningMentionsBoards(_ count: Int, _ expected: String) {
        #expect(DeleteWarning.message(boardCount: count).hasPrefix(expected))
    }

    @Test("every warning says it cannot be undone")
    func warningIsHonestAboutReversal() {
        for count in 0...5 {
            #expect(DeleteWarning.message(boardCount: count).contains("cannot be undone"))
        }
    }
}
