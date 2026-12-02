import SwiftUI
#if os(macOS)
import AppKit
#endif



#if os(macOS)
// MARK: - TransparentWindowConfigurator

public struct TransparentWindowConfigurator: NSViewRepresentable {
    public var cornerRadius: CGFloat = 22

    public init(cornerRadius: CGFloat = 22) {
        self.cornerRadius = cornerRadius
    }

    public func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            configure(view.window)
        }
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            configure(nsView.window)
        }
    }

    private func configure(_ window: NSWindow?) {
        guard let window else { return }
        window.isOpaque = false
        window.backgroundColor = NSColor(red: 0.02, green: 0.025, blue: 0.04, alpha: 0.30)
        window.hasShadow = true
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.toolbarStyle = .unifiedCompact
        // Only the dashboard's dedicated titlebar strip should move this
        // window. Background dragging also claims drags that start on meters.
        window.isMovableByWindowBackground = false

        if let contentView = window.contentView {
            contentView.wantsLayer = true
            if contentView.layer == nil {
                contentView.makeBackingLayer()
            }
            contentView.layer?.backgroundColor = NSColor(red: 0.018, green: 0.022, blue: 0.032, alpha: 0.20).cgColor
            contentView.layer?.cornerRadius = cornerRadius
            contentView.layer?.cornerCurve = .continuous
            contentView.layer?.masksToBounds = true
        }
    }
}
#endif
