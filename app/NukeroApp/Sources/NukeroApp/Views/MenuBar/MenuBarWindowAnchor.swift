import AppKit
import SwiftUI

/// Clips the whole MenuBarExtra(.window) content to the card silhouette. SwiftUI paints its own system
/// material behind the content with a smaller corner radius, and no public modifier removes it, so it
/// showed as grey wedges outside the ink outline. The card plus its straight-down hard shadow is exactly
/// one rounded rectangle of the card radius; a layer radius also follows every resize by itself.
enum MenuBarWindowShape {
    static func apply(to contentView: NSView) {
        contentView.wantsLayer = true
        guard let layer = contentView.layer else { return }
        layer.cornerRadius = SakugaTheme.Metrics.cardRadius
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
    }
}

/// Sizes the MenuBarExtra(.window) window to the card, top edge pinned under the menu bar. SwiftUI grows
/// that window with its content but never shrinks it back. Used as a background of the card, so the
/// view's own size is the card size. Also reports opening and closing: the content stays mounted in a
/// closed window, so `onDisappear` never fires there.
struct MenuBarWindowAnchor: NSViewRepresentable {
    let onVisibilityChange: (Bool) -> Void

    func makeNSView(context: Context) -> CardSizeView { CardSizeView() }

    func updateNSView(_ nsView: CardSizeView, context: Context) {
        nsView.onVisibilityChange = onVisibilityChange
    }

    final class CardSizeView: NSView {
        var onVisibilityChange: ((Bool) -> Void)?
        private var isWindowVisible = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            guard let window else { return }
            center.addObserver(
                self, selector: #selector(occlusionChanged),
                name: NSWindow.didChangeOcclusionStateNotification, object: window
            )
            window.isOpaque = false
            window.backgroundColor = .clear
            if let contentView = window.contentView { MenuBarWindowShape.apply(to: contentView) }
            fitWindow()
        }

        // Must stay in the same layout pass as the card: the hosting view centres a shorter card in a
        // taller window, so a window one frame late makes the closing list drop and creep back up.
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            fitWindow()
        }

        @objc private func occlusionChanged() {
            let visible = window?.occlusionState.contains(.visible) == true
            guard visible != isWindowVisible else { return }
            isWindowVisible = visible
            onVisibilityChange?(visible)
        }

        private func fitWindow() {
            guard let window, frame.height > 0 else { return }
            let old = window.frame
            let size = NSSize(width: VGComponentTokens.Popover.width, height: ceil(frame.height))
            guard size != old.size else { return }
            window.setFrame(NSRect(origin: NSPoint(x: old.minX, y: old.maxY - size.height), size: size), display: false)
            window.invalidateShadow()
        }
    }
}
