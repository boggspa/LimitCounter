import Combine
import SwiftUI


// MARK: - ReorderTracker

/// The fast-changing half of a drag, watched only by the overlay that draws
/// the phantom and the divider.
@MainActor
final class ReorderTracker: ObservableObject {
    @Published private(set) var drag: ReorderDrag?

    func start(_ drag: ReorderDrag) {
        self.drag = drag
    }

    func update(pointer: CGPoint, gap: Int?) {
        guard var drag else { return }
        drag.pointer = pointer
        guard drag != self.drag || drag.gap != gap else { return }
        let gapChanged = drag.gap != gap
        drag.gap = gap
        if gapChanged {
            withAnimation(.easeOut(duration: 0.12)) { self.drag = drag }
        } else {
            self.drag = drag
        }
    }

    func clear() {
        drag = nil
    }
}

