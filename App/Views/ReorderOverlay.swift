import Combine
import SwiftUI
// MARK: - ReorderOverlay

/// Draws the phantom and the divider above the stack. It never takes hits:
/// the grip keeps the gesture for the whole drag.
struct ReorderOverlay<Phantom: View>: View {
    let controller: ReorderController
    @ObservedObject var tracker: ReorderTracker
    let accent: (String) -> Color
    let phantom: (String) -> Phantom

    var body: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            if let drag = tracker.drag {
                let tint = accent(drag.key)
                phantom(drag.key)
                    .frame(width: drag.itemFrame.width, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .scaleEffect(1.02)
                    .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
                    // Faint while letting go would change nothing.
                    .opacity(drag.gap == nil ? 0.55 : 0.94)
                    // Follows the pointer up and down its own column.
                    .offset(
                        x: drag.itemFrame.minX - origin.x,
                        y: drag.pointer.y - drag.grabOffsetY - origin.y
                    )
                // Drawn over the phantom, which usually sits right on the gap.
                if let line = controller.dividerLine() {
                    ReorderDivider(tint: tint)
                        .frame(width: max(line.maxX - line.minX, 0) + 6, height: 8)
                        .position(x: (line.minX + line.maxX) / 2 - origin.x, y: line.y - origin.y)
                        .transition(.opacity)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}


// MARK: - ReorderDivider

/// The insertion mark: a bright line with a dot at each end.
struct ReorderDivider: View {
    let tint: Color

    var body: some View {
        HStack(spacing: 0) {
            Circle().strokeBorder(tint, lineWidth: 2).frame(width: 8, height: 8)
            Capsule(style: .continuous).fill(tint).frame(height: 3)
            Circle().strokeBorder(tint, lineWidth: 2).frame(width: 8, height: 8)
        }
        .shadow(color: tint.opacity(0.7), radius: 5)
    }
}

