import Combine
import SwiftUI
// MARK: - ReorderFramesPreference

struct ReorderFramesPreference: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}


// MARK: - ReorderItemModifier

struct ReorderItemModifier: ViewModifier {
    let key: String
    @ObservedObject var controller: ReorderController

    func body(content: Content) -> some View {
        content
            // The item stays in place, faded, as the slot it is leaving.
            .opacity(controller.draggedKey == key ? 0.3 : 1)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: ReorderFramesPreference.self,
                        value: [key: geometry.frame(in: .global)]
                    )
                }
            }
    }
}


// MARK: - ReorderStackModifier

struct ReorderStackModifier<Phantom: View>: ViewModifier {
    @ObservedObject var controller: ReorderController
    let order: [String]
    let accent: (String) -> Color
    let onMove: (_ key: String, _ gap: Int) -> Void
    let phantom: (String) -> Phantom
    @Environment(\.reorderAutoscroller) private var autoscroller

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(ReorderFramesPreference.self) { frames in
                MainActor.assumeIsolated { controller.updateFrames(frames) }
            }
            // A nested stack's rows are its own business, not its parent's.
            .transformPreference(ReorderFramesPreference.self) { $0 = [:] }
            .overlay {
                ReorderOverlay(
                    controller: controller,
                    tracker: controller.tracker,
                    accent: accent,
                    phantom: phantom
                )
            }
            .onAppear { configure() }
            .onChange(of: order) { _, _ in configure() }
    }

    private func configure() {
        controller.order = order
        controller.onMove = onMove
        controller.autoscroller = autoscroller
    }
}

