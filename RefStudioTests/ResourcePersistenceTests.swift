import Testing
import Foundation
import SwiftData
@testable import RefStudio

/// Settles a specific question about the store, rather than assuming.
///
/// Core Data logs this while loading the schema:
///
///     Could not materialize Objective-C class named "Array" from declared attribute value type
///     "Array<String>" of attribute named tags
///
/// The message is emitted when Core Data cannot resolve an Objective-C class for the attribute's
/// declared value type. `[String]` has no Objective-C class — it is a Swift value type stored as
/// a transformable. The question is whether that is merely noise, or whether the attribute
/// silently fails to persist.
///
/// The decisive test is not "does it survive in memory" but "does it survive being written,
/// having the container torn down, and being read back" — because materialisation is exactly what
/// happens on load.
@Suite("Resource persistence")
struct ResourcePersistenceTests {

    private let schema = Schema([Resource.self, ResourceGroup.self, Attachment.self, Board.self, Placement.self])

    /// A real on-disk store in a unique temporary location. An in-memory store would skip the
    /// write and read-back that this is testing.
    private func storeURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).store")
    }

    @Test("tags survive a save, a container teardown, and a reload")
    func tagsSurviveReload() throws {
        let url = storeURL()

        do {
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
            let context = ModelContext(container)
            context.insert(Resource(title: "Head study", tags: ["anatomy", "head", "頭部"]))
            try context.save()
        }

        // A fresh container over the same file. This is where the warning is emitted and where
        // a materialisation failure would show up as missing data.
        let reopened = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
        let context = ModelContext(reopened)
        let fetched = try context.fetch(FetchDescriptor<Resource>())

        let first = try #require(fetched.first)
        #expect(first.tags == ["anatomy", "head", "頭部"])
    }

    @Test("tags survive a second save on a reloaded store")
    func tagsSurviveSecondWrite() throws {
        let url = storeURL()

        do {
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
            let context = ModelContext(container)
            context.insert(Resource(title: "First", tags: ["a"]))
            try context.save()
        }

        // Read, mutate, write again — the round trip that real use actually performs.
        let reopened = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
        let context = ModelContext(reopened)
        let first = try #require(try context.fetch(FetchDescriptor<Resource>()).first)
        first.tags.append("b")
        try context.save()

        let third = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
        let thirdContext = ModelContext(third)
        let reloaded = try #require(try thirdContext.fetch(FetchDescriptor<Resource>()).first)
        #expect(reloaded.tags == ["a", "b"])
    }

    @Test("a resource keeps its file metadata across a reload")
    func attachmentMetadataSurvivesReload() throws {
        let url = storeURL()
        let attachmentID = UUID()

        do {
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
            let context = ModelContext(container)
            let resource = Resource(title: "Sketch")
            resource.attachments = [
                Attachment(
                    portableID: attachmentID,
                    storedFileName: "\(attachmentID.uuidString).png",
                    thumbnailFileName: "\(attachmentID.uuidString).jpg",
                    typeIdentifier: "public.png",
                    byteCount: 1234,
                    pixelWidth: 800,
                    pixelHeight: 600,
                    contentHash: "abc",
                    frameCount: 1
                )
            ]
            context.insert(resource)
            try context.save()
        }

        let reopened = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
        let context = ModelContext(reopened)
        let first = try #require(try context.fetch(FetchDescriptor<Resource>()).first)
        let attachment = try #require(first.attachments.first)

        #expect(attachment.portableID == attachmentID)
        #expect(attachment.pixelWidth == 800)
        #expect(attachment.contentHash == "abc")
    }

    @Test("deleting a board removes its placements but keeps the resource")
    func deletingBoardKeepsResources() throws {
        let url = storeURL()
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
        let context = ModelContext(container)

        let resource = Resource(title: "Keepsake")
        let board = Board(name: "Board")
        context.insert(resource)
        context.insert(board)

        let placement = Placement(x: 10, y: 20, resource: resource, board: board)
        context.insert(placement)
        try context.save()

        context.delete(board)
        try context.save()

        // The placement is cascaded away; the resource must not be.
        let placements = try context.fetch(FetchDescriptor<Placement>())
        let resources = try context.fetch(FetchDescriptor<Resource>())

        #expect(placements.isEmpty)
        #expect(resources.count == 1)
        #expect(resources.first?.title == "Keepsake")
    }
}
