import Combine
import SwiftUI


// MARK: - ReorderDrag

/// A drag in progress.
struct ReorderDrag: Equatable {
    let key: String
    /// The pointer, in global coordinates.
    var pointer: CGPoint
    /// How far below the item's top edge it was picked up, so the phantom
    /// keeps that grip.
    let grabOffsetY: CGFloat
    /// The item's frame when it was picked up, in global coordinates.
    let itemFrame: CGRect
    /// The gap it would land in among the other items, if any.
    var gap: Int?
}

