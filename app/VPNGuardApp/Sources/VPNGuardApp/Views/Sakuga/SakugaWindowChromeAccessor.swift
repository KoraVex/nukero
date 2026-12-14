import SwiftUI
import AppKit

/// Makes the hosting window's title bar transparent over an opaque Sakuga background.
struct SakugaWindowChromeAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            if let window = view?.window {
                configure(window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            if let window = nsView?.window {
                configure(window)
            }
        }
    }

    private func configure(_ window: NSWindow) {
        if !window.titlebarAppearsTransparent {
            window.titlebarAppearsTransparent = true
        }
        if window.titleVisibility != .hidden {
            window.titleVisibility = .hidden
        }
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        if !window.isOpaque {
            window.isOpaque = true
        }
        window.backgroundColor = NSColor(SakugaTheme.background)
    }
}
