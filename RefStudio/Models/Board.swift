import Foundation
import SwiftData

/// A surface you arrange references on. **This is the product.**
///
/// A `Board` owns `Placement`s, and each `Placement` points at a `Resource`. They are separate
/// on purpose:
///
/// - One resource can sit on several boards without duplicating its file.
/// - Position, size, and stacking order belong to the *placement*, not the resource.
/// - Removing something from a board must never remove it from the library.
///
/// The old product shape was a browsable list with a search field, which made the app something
/// you *read* rather than something you *work on*. The board is what you work on; the library is
/// where the material comes from.
@Model
final class Board {
    var portableID: UUID = UUID()
    var name: String = ""
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    /// Deleting a board deletes its placements. The cascade deliberately stops at the placement:
    /// `Placement.resource` nullifies instead, so the resource and its file survive.
    @Relationship(deleteRule: .cascade, inverse: \Placement.board)
    var placements: [Placement] = []

    init(portableID: UUID = UUID(),
         name: String = "",
         createdAt: Date = Date(),
         updatedAt: Date = Date()) {
        self.portableID = portableID
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// One reference placed on a board.
///
/// Position is in board coordinates and measured to the item's **centre**, which is what
/// `SwiftUI.position(x:y:)` expects — storing a corner would mean converting at every use.
@Model
final class Placement {
    var portableID: UUID = UUID()

    /// Centre of the item, in board coordinates.
    var x: Double = 0
    var y: Double = 0

    /// Displayed width in board units.
    ///
    /// Height is *not* stored. It is derived from the image's aspect ratio at render time, so a
    /// placement can never drift out of proportion or disagree with the image it shows.
    var width: Double = 240

    /// Stacking order. Higher is nearer the viewer.
    var zIndex: Int = 0

    /// Locked items do not move when dragged, so a finished arrangement survives an accidental
    /// swipe. They can still be unlocked and edited.
    var isLocked: Bool = false

    var resource: Resource?
    var board: Board?

    init(portableID: UUID = UUID(),
         x: Double = 0,
         y: Double = 0,
         width: Double = 240,
         zIndex: Int = 0,
         isLocked: Bool = false,
         resource: Resource? = nil,
         board: Board? = nil) {
        self.portableID = portableID
        self.x = x
        self.y = y
        self.width = width
        self.zIndex = zIndex
        self.isLocked = isLocked
        self.resource = resource
        self.board = board
    }
}
