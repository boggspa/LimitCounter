import Combine
import SwiftUI


// MARK: - View extensions for drag-to-reorder


// MARK: - Grip


// MARK: - Stack and item plumbing






extension View {
    /// Marks a view as one item of a reorderable stack.
    func reorderItem(_ key: String, controller: ReorderController) -> some View {
        modifier(ReorderItemModifier(key: key, controller: controller))
    }

    /// Makes a stack reorderable. `order` is the items' keys as they show;
    /// `onMove` gets the dragged key and the gap it landed in among the
    /// other items; `phantom` draws what follows the pointer.
    func reorderStack<Phantom: View>(
        controller: ReorderController,
        order: [String],
        accent: @escaping (String) -> Color,
        onMove: @escaping (_ key: String, _ gap: Int) -> Void,
        @ViewBuilder phantom: @escaping (String) -> Phantom
    ) -> some View {
        modifier(
            ReorderStackModifier(
                controller: controller,
                order: order,
                accent: accent,
                onMove: onMove,
                phantom: phantom
            )
        )
    }
}





// MARK: - Auto-scroll



extension EnvironmentValues {
    var reorderAutoscroller: ReorderAutoscroller? {
        get { self[ReorderAutoscrollerKey.self] }
        set { self[ReorderAutoscrollerKey.self] = newValue }
    }
}

extension View {
    /// Lets reorder drags inside this scroll view scroll it. Needs iOS 18 or
    /// macOS 15 to steer the scroll position; earlier systems only reorder
    /// within what is on screen.
    func reorderAutoscroll(_ autoscroller: ReorderAutoscroller) -> some View {
        modifier(ReorderAutoscrollModifier(autoscroller: autoscroller))
    }
}


