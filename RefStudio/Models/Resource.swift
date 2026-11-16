import Foundation
import SwiftData

@Model
final class Resource {
    /// Durable, portable identity for this resource.
    ///
    /// `persistentModelID` is local to one store and one device; it is not a stable name for a
    /// resource across an export, a restore into a fresh install, or a future sync layer.
    /// This value is ours, generated once, and never reassigned.
    ///
    /// Deliberately *not* marked `@Attribute(.unique)`: CloudKit-backed SwiftData does not
    /// support unique constraints, and enforcing uniqueness here would foreclose that option.
    /// Import/restore is responsible for looking up an existing row by `portableID` instead.
    var portableID: UUID = UUID()

    var title: String
    var sourceURL: String?

    /// Verbatim source text, exactly as it appeared at the source.
    ///
    /// Populated from the source during import — the user is never asked to type it, because
    /// doing so was most of what made capture feel like a chore. Never machine-translated, and
    /// never overwritten by fetched metadata. This is data, not a form field.
    var originalSourceText: String?

    /// Free-text note. Optional, and never required in order to save a reference.
    ///
    /// Named `notes` rather than `description`: `description` collides with
    /// `CustomStringConvertible` and the `@Model` macro rejects it — the same collision that
    /// forced `ResourceGroup.descriptionText`. The UI label reads "Notes".
    var notes: String?

    var tags: [String]
    var collections: [ResourceGroup]

    /// Attachments belong to the resource, so deleting the resource deletes them.
    ///
    /// The files behind them are not SwiftData's business. `ResourceDeleter` removes those.
    @Relationship(deleteRule: .cascade)
    var attachments: [Attachment]

    /// Everywhere this reference is placed. Deleting the resource removes those placements too.
    ///
    /// Without this the placement would survive with no resource and draw an empty placeholder
    /// on a board forever.
    @Relationship(deleteRule: .cascade, inverse: \Placement.resource)
    var placements: [Placement] = []

    var createdAt: Date
    var updatedAt: Date

    init(
        portableID: UUID = UUID(),
        title: String = "",
        sourceURL: String? = nil,
        originalSourceText: String? = nil,
        notes: String? = nil,
        tags: [String] = [],
        collections: [ResourceGroup] = [],
        attachments: [Attachment] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.portableID = portableID
        self.title = title
        self.sourceURL = sourceURL
        self.originalSourceText = originalSourceText
        self.notes = notes
        self.tags = tags
        self.collections = collections
        self.attachments = attachments
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// A user-defined grouping of resources, with many-to-many membership.
///
/// Deliberately *not* named `Collection`: that shadows `Swift.Collection` across the whole
/// module and produces confusing failures in generic contexts. The user-facing term in the
/// UI stays "Collection" / "Collections".
@Model
final class ResourceGroup {
    /// See `Resource.portableID` — same reasoning, same absence of `.unique`.
    var portableID: UUID = UUID()

    var name: String
    var descriptionText: String?
    var tags: [String]

    /// Membership is many to many, and this is the inverse of `Resource.collections`.
    ///
    /// Declared explicitly rather than left to inference, because a one sided many to many would
    /// let the two sides disagree about who belongs to what. The delete rule is nullify by
    /// default, which is right. Deleting a collection removes the grouping, never the references
    /// inside it.
    @Relationship(inverse: \Resource.collections)
    var resources: [Resource]

    init(
        portableID: UUID = UUID(),
        name: String = "",
        descriptionText: String? = nil,
        tags: [String] = [],
        resources: [Resource] = []
    ) {
        self.portableID = portableID
        self.name = name
        self.descriptionText = descriptionText
        self.tags = tags
        self.resources = resources
    }
}

/// One image file belonging to a resource.
///
/// The bytes live on disk under `Library/Originals`, and the thumbnail under
/// `Library/Thumbnails`. This record holds metadata and app-generated filenames only.
///
/// The previous version kept the file in a `Data` property. That would have pulled every image
/// into memory on every fetch, bloated the store, and made export a question rather than a
/// copy — which is why it was replaced before anything depended on it.
///
/// Every property has a default so that a store written by the old schema can migrate
/// lightweight rather than being discarded.
@Model
final class Attachment {
    /// See `Resource.portableID` — same reasoning, same absence of `.unique`.
    var portableID: UUID = UUID()

    /// Filename under `Library/Originals`, built only from `portableID`.
    var storedFileName: String = ""

    /// Filename under `Library/Thumbnails`, or nil if none could be produced.
    var thumbnailFileName: String?

    /// The name the file had where it came from.
    ///
    /// **Display metadata only — never used as a path.** A remote name is attacker-controlled
    /// and treating it as a filename is how directory traversal gets in.
    var originalFileName: String?

    /// The type the *decoder* detected, not the declared `Content-Type` and not the extension.
    var typeIdentifier: String = ""

    var byteCount: Int = 0
    var pixelWidth: Int = 0
    var pixelHeight: Int = 0

    /// Lowercase hex SHA-256 of the stored original. Identifies exact file duplicates.
    ///
    /// Deliberately *not* treated as visual similarity — those are different problems, and
    /// conflating them is how an app starts deleting things it shouldn't.
    var contentHash: String = ""

    /// 1 for still images
    var frameCount: Int = 1

    var createdAt: Date = Date()

    init(
        portableID: UUID = UUID(),
        storedFileName: String = "",
        thumbnailFileName: String? = nil,
        originalFileName: String? = nil,
        typeIdentifier: String = "",
        byteCount: Int = 0,
        pixelWidth: Int = 0,
        pixelHeight: Int = 0,
        contentHash: String = "",
        frameCount: Int = 1,
        createdAt: Date = Date()
    ) {
        self.portableID = portableID
        self.storedFileName = storedFileName
        self.thumbnailFileName = thumbnailFileName
        self.originalFileName = originalFileName
        self.typeIdentifier = typeIdentifier
        self.byteCount = byteCount
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.contentHash = contentHash
        self.frameCount = frameCount
        self.createdAt = createdAt
    }
}
