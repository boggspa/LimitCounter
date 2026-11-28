import Combine
import SwiftUI


// MARK: - ReorderAutoscrollModifier

struct ReorderAutoscrollModifier: ViewModifier {
    let autoscroller: ReorderAutoscroller

    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.modifier(ReorderAutoscrollBridge(autoscroller: autoscroller))
        } else {
            content.environment(\.reorderAutoscroller, nil)
        }
    }
}


// MARK: - ReorderAutoscrollBridge

@available(iOS 18.0, macOS 15.0, *)
struct ReorderAutoscrollBridge: ViewModifier {
    @ObservedObject var autoscroller: ReorderAutoscroller
    @State private var position = ScrollPosition(edge: .top)

    private struct Metrics: Equatable {
        let offset: CGFloat
        let range: ClosedRange<CGFloat>
    }

    func body(content: Content) -> some View {
        content
            .environment(\.reorderAutoscroller, autoscroller)
            .scrollPosition($position)
            .onScrollGeometryChange(for: Metrics.self) { geometry in
                let lowest = -geometry.contentInsets.top
                let highest = max(
                    geometry.contentSize.height - geometry.containerSize.height + geometry.contentInsets.bottom,
                    lowest
                )
                return Metrics(offset: geometry.contentOffset.y, range: lowest...highest)
            } action: { _, metrics in
                autoscroller.contentOffset = metrics.offset
                autoscroller.offsetRange = metrics.range
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                autoscroller.viewport = frame
            }
            .onChange(of: autoscroller.requestedOffset) { _, offset in
                guard let offset else { return }
                position.scrollTo(y: offset)
            }
    }
}

