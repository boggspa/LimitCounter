import Combine
import SwiftUI


// MARK: - ReorderGrip

/// The handle an item is dragged by. Hovering shows the grab cursor on the
/// Mac; VoiceOver users get "Move up" and "Move down" actions instead.
struct ReorderGrip: View {
    enum Style {
        /// Three short lines beside a meter row or block header.
        case lines
        /// A small bar across the top edge of a card.
        case bar
    }

    let key: String
    let label: String
    let style: Style
    @ObservedObject var controller: ReorderController

    @GestureState private var isPressing = false
    @State private var isHovering = false

    #if os(iOS)
    static let lineSlot = CGSize(width: 22, height: 18)
    static let lineTouchArea = CGSize(width: 44, height: 32)
    #else
    static let lineSlot = CGSize(width: 15, height: 18)
    static let lineTouchArea = lineSlot
    #endif

    private var isDragging: Bool { controller.draggedKey == key }

    var body: some View {
        handle
            #if os(macOS)
            .onHover { isHovering = $0 }
            .pointerStyle(isDragging ? .grabActive : .grabIdle)
            #endif
            .highPriorityGesture(
                DragGesture(minimumDistance: 3, coordinateSpace: .global)
                    .updating($isPressing) { _, state, _ in state = true }
                    .onChanged { value in
                        if controller.draggedKey == nil {
                            controller.begin(key, at: value.startLocation)
                        }
                        controller.drag(to: value.location)
                    }
                    .onEnded { _ in controller.end() }
            )
            // A gesture the system cancels never reaches `onEnded`; its
            // state resetting is the only sign, so put everything back.
            .onChange(of: isPressing) { _, pressing in
                if !pressing, controller.draggedKey == key {
                    controller.cancel()
                }
            }
            .accessibilityElement()
            .accessibilityLabel("Reorder \(label)")
            .accessibilityHint("Drag to move it, or use the Move up and Move down actions.")
            .accessibilityAction(named: "Move up") { controller.nudge(key, by: -1) }
            .accessibilityAction(named: "Move down") { controller.nudge(key, by: 1) }
    }

    @ViewBuilder
    private var handle: some View {
        switch style {
        case .lines:
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: Self.lineSlot.width, height: Self.lineSlot.height)
                .contentShape(
                    Rectangle()
                        .size(Self.lineTouchArea)
                        .offset(
                            x: (Self.lineSlot.width - Self.lineTouchArea.width) / 2,
                            y: (Self.lineSlot.height - Self.lineTouchArea.height) / 2
                        )
                )
        case .bar:
            Capsule(style: .continuous)
                .fill(tint)
                .frame(width: isHovering || isDragging ? 40 : 30, height: 4)
                .frame(width: 72, height: 14)
                .contentShape(Rectangle())
                .animation(.easeOut(duration: 0.12), value: isHovering)
        }
    }

    private var tint: Color {
        if isDragging { return .primary }
        return Color.secondary.opacity(isHovering ? 0.95 : 0.55)
    }
}

