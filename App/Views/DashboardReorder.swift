import Combine
import SwiftUI

// MARK: - Drag-to-reorder for the dashboard's stacks

/// Runs drag-to-reorder for one vertical stack of dashboard items: provider
/// cards, provider blocks, or the meter rows inside one block or period.
///
/// Items are dragged by a grip, never by their whole surface, so a click or
/// a scroll can't start a move by accident. While a drag is under way a
/// phantom of the item follows the pointer, the item itself fades where it
/// stands, and a divider marks the gap it will land in. Letting go drops it
/// exactly there; with no divider showing, letting go changes nothing.
@MainActor
final class ReorderController: ObservableObject {
    /// The item being dragged. Published on its own so the items only
    /// redraw when a drag starts or ends, not on every pointer move.
    @Published private(set) var draggedKey: String?

    /// The pointer and landing gap, which change continuously.
    let tracker = ReorderTracker()

    /// The stack's items in the order they show.
    var order: [String] = []
    /// Called with the dragged item and the gap it landed in, counted among
    /// the other items (0 is before the first).
    var onMove: (_ key: String, _ gap: Int) -> Void = { _, _ in }
    /// Scrolls the enclosing scroll view while the pointer nears its edge.
    weak var autoscroller: ReorderAutoscroller?

    /// Each item's frame, in global coordinates.
    private var frames: [String: CGRect] = [:]

    func updateFrames(_ newFrames: [String: CGRect]) {
        frames = newFrames
        // The pointer can sit still while the content scrolls under it.
        if let key = draggedKey, let drag = tracker.drag {
            tracker.update(pointer: drag.pointer, gap: gap(for: key, at: drag.pointer))
        }
    }

    func begin(_ key: String, at pointer: CGPoint) {
        guard draggedKey == nil, let frame = frames[key] else { return }
        draggedKey = key
        tracker.start(
            ReorderDrag(
                key: key,
                pointer: pointer,
                grabOffsetY: pointer.y - frame.minY,
                itemFrame: frame,
                gap: nil
            )
        )
    }

    func drag(to pointer: CGPoint) {
        guard let key = draggedKey else { return }
        tracker.update(pointer: pointer, gap: gap(for: key, at: pointer))
        autoscroller?.steer(pointerY: pointer.y)
    }

    func end() {
        autoscroller?.stop()
        guard let key = draggedKey else { return }
        let gap = tracker.drag?.gap
        draggedKey = nil
        tracker.clear()
        if let gap {
            withAnimation(.snappy(duration: 0.24)) {
                onMove(key, gap)
            }
        }
    }

    func cancel() {
        autoscroller?.stop()
        draggedKey = nil
        tracker.clear()
    }

    /// Moves an item one place up or down, for VoiceOver and keyboard users.
    func nudge(_ key: String, by offset: Int) {
        guard let index = order.firstIndex(of: key) else { return }
        let gap = index + offset
        guard gap >= 0, gap < order.count, gap != index else { return }
        withAnimation(.snappy(duration: 0.24)) {
            onMove(key, gap)
        }
    }

    /// Where the divider goes for the current gap: a horizontal line in
    /// global coordinates, or `nil` when no gap is marked.
    func dividerLine() -> (y: CGFloat, minX: CGFloat, maxX: CGFloat)? {
        guard let key = draggedKey, let gap = tracker.drag?.gap else { return nil }
        let others = order.filter { $0 != key }
        let placed = others.compactMap { frames[$0] }
        guard let first = placed.first else { return nil }
        let minX = placed.map(\.minX).min() ?? first.minX
        let maxX = placed.map(\.maxX).max() ?? first.maxX

        let y: CGFloat
        if gap <= 0 {
            guard let below = frames[others[0]] else { return nil }
            y = below.minY - Self.edgeInset(above: nil, below: below, frames: placed)
        } else if gap >= others.count {
            guard let above = others.last.flatMap({ frames[$0] }) else { return nil }
            y = above.maxY + Self.edgeInset(above: above, below: nil, frames: placed)
        } else {
            guard let above = frames[others[gap - 1]], let below = frames[others[gap]] else { return nil }
            y = (above.maxY + below.minY) / 2
        }
        return (y, minX, maxX)
    }

    /// The gap a drop at `pointer` lands in, or `nil` when it would leave
    /// the order as it is or the pointer has wandered off the stack.
    private func gap(for key: String, at pointer: CGPoint) -> Int? {
        let others = order.filter { $0 != key }
        let placed = others.enumerated().compactMap { index, other in
            frames[other].map { (index: index, frame: $0) }
        }
        guard let first = placed.first, let last = placed.last else { return nil }

        let bounds = placed.dropFirst().reduce(first.frame) { $0.union($1.frame) }
        guard bounds.insetBy(dx: -Self.tolerance, dy: -Self.tolerance).contains(pointer) else {
            return nil
        }

        // The first item whose middle is still below the pointer. Items a
        // lazy stack has not laid out sit beyond the realised ones.
        let gap = placed.first { $0.frame.midY > pointer.y }?.index ?? (last.index + 1)
        let original = order.firstIndex(of: key) ?? gap
        return gap == original ? nil : gap
    }

    /// How far outside the stack the pointer may stray before a drop there
    /// means "put it back".
    private static let tolerance: CGFloat = 36

    /// Half the stack's spacing, so the divider at either end sits as far
    /// out as the ones between items.
    private static func edgeInset(above: CGRect?, below: CGRect?, frames: [CGRect]) -> CGFloat {
        let sorted = frames.sorted { $0.minY < $1.minY }
        let gaps = zip(sorted, sorted.dropFirst()).map { $1.minY - $0.maxY }.filter { $0 > 0 }
        return (gaps.min() ?? 8) / 2
    }
}

