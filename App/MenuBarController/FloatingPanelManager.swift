import SwiftUI
import AppKit

#if os(macOS)
// MARK: - FloatingPanelManager

@MainActor
final class FloatingPanelManager: NSObject {
    static let shared = FloatingPanelManager()

    private weak var appState: AppStateStore?
    private var panels: [String: NSPanel] = [:]
    private var delegates: [String: FloatingPanelDelegate] = [:]
    private let panelStore = PinnedPanelStore.shared

    func configure(appState: AppStateStore) {
        self.appState = appState
        reconcile()
    }

    func reconcile() {
        guard let appState else { return }

        let visibleStates = panelStore.visibleStates
        let visibleIDs = Set(visibleStates.map(\.id))

        for state in visibleStates {
            showPanel(for: state, appState: appState)
        }

        let staleIDs = panels.keys.filter { !visibleIDs.contains($0) }
        for id in staleIDs {
            panels[id]?.close()
            panels[id] = nil
            delegates[id] = nil
        }
    }

    private func showPanel(for state: PinnedPanelState, appState: AppStateStore) {
        if let panel = panels[state.id] {
            panel.orderFront(nil)
            return
        }

        let panel = NSPanel(
            contentRect: defaultFrame(for: state),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = panelTitle(for: state)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = NSColor(calibratedWhite: 0.02, alpha: 0.22)
        panel.hasShadow = true
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.setFrameAutosaveName(state.frameAutosaveName)

        switch state.kind {
        case .overview:
            panel.contentViewController = NSHostingController(
                rootView: FloatingOverviewPanelView(appState: appState)
                    .environmentObject(appState)
            )
            panel.minSize = NSSize(width: 260, height: 220)
        case .provider:
            let providerID = state.providerID ?? .openai
            panel.contentViewController = NSHostingController(
                rootView: FloatingProviderPanelView(appState: appState, providerID: providerID)
                    .environmentObject(appState)
            )
            panel.minSize = NSSize(width: 250, height: 180)
        }

        let delegate = FloatingPanelDelegate { [weak self] in
            self?.panelStore.setVisible(false, kind: state.kind, providerID: state.providerID)
            self?.panels[state.id] = nil
            self?.delegates[state.id] = nil
        }
        panel.delegate = delegate
        panels[state.id] = panel
        delegates[state.id] = delegate

        panel.orderFrontRegardless()
    }

    private func defaultFrame(for state: PinnedPanelState) -> NSRect {
        let size: NSSize = state.kind == .overview
            ? NSSize(width: 300, height: 300)
            : NSSize(width: 292, height: 244)
        let origin = NSScreen.main.map { screen in
            NSPoint(
                x: screen.visibleFrame.maxX - size.width - 24,
                y: screen.visibleFrame.maxY - size.height - 48
            )
        } ?? NSPoint(x: 120, y: 120)
        return NSRect(origin: origin, size: size)
    }

    private func panelTitle(for state: PinnedPanelState) -> String {
        switch state.kind {
        case .overview:
            return "Limit Counter Overview"
        case .provider:
            return "\(state.providerID?.displayName ?? "Provider") Usage"
        }
    }
}

private final class FloatingPanelDelegate: NSObject, NSWindowDelegate {
    private let onClose: () -> Void

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }
}
#endif
