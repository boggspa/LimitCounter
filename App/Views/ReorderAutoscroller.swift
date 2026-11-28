import Combine
import SwiftUI


// MARK: - ReorderAutoscroller

/// Scrolls the dashboard while a dragged item nears the top or bottom of
/// the visible area, so a card can travel the whole list in one drag.
@MainActor
final class ReorderAutoscroller: ObservableObject {
    /// The scroll view's visible frame, in global coordinates.
    var viewport: CGRect = .zero
    var contentOffset: CGFloat = 0
    var offsetRange: ClosedRange<CGFloat> = 0...0
    /// The offset the scroll view should move to next.
    @Published private(set) var requestedOffset: CGFloat?

    /// How close to an edge the pointer must come, and the fastest scroll.
    private static let edgeBand: CGFloat = 56
    private static let maximumSpeed: CGFloat = 900

    private var velocity: CGFloat = 0
    private var ticker: Task<Void, Never>?

    func steer(pointerY: CGFloat) {
        guard viewport.height > Self.edgeBand * 3 else { return stop() }
        let top = viewport.minY + Self.edgeBand
        let bottom = viewport.maxY - Self.edgeBand
        if pointerY < top {
            velocity = -Self.speed(depth: top - pointerY)
        } else if pointerY > bottom {
            velocity = Self.speed(depth: pointerY - bottom)
        } else {
            velocity = 0
        }
        if velocity == 0 {
            stop()
        } else if ticker == nil {
            startTicking()
        }
    }

    func stop() {
        velocity = 0
        ticker?.cancel()
        ticker = nil
    }

    private static func speed(depth: CGFloat) -> CGFloat {
        min(max(depth, 0), edgeBand) / edgeBand * maximumSpeed
    }

    private func startTicking() {
        ticker = Task { @MainActor [weak self] in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                guard let self, self.velocity != 0 else { return }
                let now = ContinuousClock.now
                let elapsed = now - last
                last = now
                let seconds = CGFloat(elapsed.components.seconds)
                    + CGFloat(elapsed.components.attoseconds) / 1e18
                let target = min(
                    max(self.contentOffset + self.velocity * seconds, self.offsetRange.lowerBound),
                    self.offsetRange.upperBound
                )
                guard target != self.contentOffset else { continue }
                self.contentOffset = target
                self.requestedOffset = target
            }
        }
    }
}


// MARK: - ReorderAutoscrollerKey

struct ReorderAutoscrollerKey: EnvironmentKey {
    static let defaultValue: ReorderAutoscroller? = nil
}

