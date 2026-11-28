import SwiftUI
import AppKit

#if os(macOS)
// MARK: - MenuBarController
@MainActor
final class MenuBarController: NSObject {
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private let appState: AppStateStore

    init(appState: AppStateStore) {
        self.appState = appState
        super.init()
        setupStatusItem()
        setupPopover()
        FloatingPanelManager.shared.configure(appState: appState)
        ProviderSetupPresenter.shared.configure(appState: appState)
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem?.button {
            if let image = NSImage(named: "MenuBarIcon") {
                image.size = NSSize(width: 18, height: 18)
                image.isTemplate = false
                button.image = image
            } else {
                button.image = NSImage(systemSymbolName: "chart.bar.fill", accessibilityDescription: "Limit Counter")
            }
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = "Limit Counter"
            button.action = #selector(togglePopover)
            button.target = self
        }
    }

    private func setupPopover() {
        popover.behavior = .semitransient
        popover.animates = true
        popover.contentSize = NSSize(width: 376, height: 560)
        popover.contentViewController = NSHostingController(
            rootView: MenuBarPopoverView(appState: appState)
                .environmentObject(appState)
                .frame(width: 376, height: 560)
        )
    }

    func updateMenu() {
        FloatingPanelManager.shared.reconcile()
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }

        if popover.isShown {
            popover.performClose(nil)
        } else {
            FloatingPanelManager.shared.reconcile()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}










#endif
