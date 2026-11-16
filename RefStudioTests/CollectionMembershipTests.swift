import Testing
import Foundation
import SwiftData
@testable import RefStudio

@MainActor
@Suite("Collection membership")
struct CollectionMembershipTests {

    private func makeContainer() throws -> ModelContainer {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).store")
        let schema = Schema([Resource.self, ResourceGroup.self, RefStudio.Attachment.self, Board.self, Placement.self])
        return try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
    }

    /// A one sided many to many lets the two sides disagree about who belongs to what. This is
    /// the test that would catch that, and it is why the inverse is declared explicitly.
    @Test("membership is visible from both sides")
    func membershipIsBidirectional() throws {
        let context = ModelContext(try makeContainer())

        let resource = Resource(title: "Hand study")
        let collection = ResourceGroup(name: "Hands")
        context.insert(resource)
        context.insert(collection)
        try context.save()

        resource.collections.append(collection)
        try context.save()

        #expect(collection.resources.contains { $0 === resource })
    }

    @Test("adding from the collection side works too")
    func membershipWorksFromEitherSide() throws {
        let context = ModelContext(try makeContainer())

        let resource = Resource(title: "Hand study")
        let collection = ResourceGroup(name: "Hands")
        context.insert(resource)
        context.insert(collection)
        try context.save()

        collection.resources.append(resource)
        try context.save()

        #expect(resource.collections.contains { $0 === collection })
    }

    @Test("a reference can be in several collections at once")
    func supportsManyToMany() throws {
        let context = ModelContext(try makeContainer())

        let resource = Resource(title: "Hand study")
        let hands = ResourceGroup(name: "Hands")
        let studies = ResourceGroup(name: "Studies")
        context.insert(resource)
        context.insert(hands)
        context.insert(studies)
        try context.save()

        resource.collections.append(contentsOf: [hands, studies])
        try context.save()

        #expect(resource.collections.count == 2)
        #expect(hands.resources.count == 1)
        #expect(studies.resources.count == 1)
    }

    @Test("removing from a collection keeps the reference in the library")
    func removalKeepsTheReference() throws {
        let context = ModelContext(try makeContainer())

        let resource = Resource(title: "Hand study")
        let collection = ResourceGroup(name: "Hands")
        context.insert(resource)
        context.insert(collection)
        resource.collections.append(collection)
        try context.save()

        resource.collections.removeAll { $0 === collection }
        try context.save()

        #expect(collection.resources.isEmpty)
        #expect(try context.fetch(FetchDescriptor<Resource>()).count == 1)
    }

    /// A collection is a grouping, not a container. Deleting one should never take the references
    /// with it.
    @Test("deleting a collection leaves its references alone")
    func deletingACollectionKeepsReferences() throws {
        let context = ModelContext(try makeContainer())

        let resource = Resource(title: "Hand study")
        let collection = ResourceGroup(name: "Hands")
        context.insert(resource)
        context.insert(collection)
        resource.collections.append(collection)
        try context.save()

        context.delete(collection)
        try context.save()

        let remaining = try context.fetch(FetchDescriptor<Resource>())
        #expect(remaining.count == 1)
        #expect(remaining.first?.title == "Hand study")
    }

    /// And the other direction, which the resource already had: deleting a reference should take
    /// it out of every collection rather than leaving a dangling entry.
    @Test("deleting a reference removes it from its collections")
    func deletingAReferenceClearsMembership() throws {
        let context = ModelContext(try makeContainer())

        let resource = Resource(title: "Hand study")
        let collection = ResourceGroup(name: "Hands")
        context.insert(resource)
        context.insert(collection)
        resource.collections.append(collection)
        try context.save()

        context.delete(resource)
        try context.save()

        let collections = try context.fetch(FetchDescriptor<ResourceGroup>())
        #expect(collections.count == 1)
        #expect(collections.first?.resources.isEmpty == true)
    }
}
