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

/// Pure geometry helper for sizing and anchoring the MenuBarExtra(.window) frame below the menu bar.
enum MenuBarPopoverGeometry {
    static func resolvedContentSize(
        measured: CGSize,
        fitting: CGSize?,
        fixedWidth: CGFloat
    ) -> NSSize? {
        if measured.width > 20, measured.height > 20 {
            return NSSize(width: fixedWidth, height: ceil(measured.height))
        }
        if let fitting, fitting.width > 20, fitting.height > 20 {
            return NSSize(width: fixedWidth, height: ceil(fitting.height))
        }
        return nil
    }

    static func anchoredFrame(
        currentFrame: NSRect,
        targetFrameSize: NSSize,
        anchorMaxY: CGFloat?,
        visibleFrame: NSRect
    ) -> NSRect {
        let targetMaxY = min(anchorMaxY ?? (visibleFrame.maxY - 4), visibleFrame.maxY)
        let newY = max(visibleFrame.minY, targetMaxY - targetFrameSize.height)
        return NSRect(
            x: currentFrame.origin.x,
            y: newY,
            width: targetFrameSize.width,
            height: targetFrameSize.height
        )
    }
}

/// Keeps the MenuBarExtra(.window) top edge pinned below the menu bar and forces the window
/// to shrink/grow to match SwiftUI's measured content size so no stale gaps or wide borders remain.
struct MenuBarWindowAnchor: NSViewRepresentable {

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AnchorNSView {
        let view = AnchorNSView(frame: .zero)
        view.onWindowOrLayoutChange = { [weak coordinator = context.coordinator, weak view] in
            guard let coordinator, let view else { return }
            coordinator.attach(to: view.window)
            coordinator.targetContentSize = view.frame.size
            coordinator.scheduleReanchor()
        }
        return view
    }

    func updateNSView(_ nsView: AnchorNSView, context: Context) {}

    final class AnchorNSView: NSView {
        var onWindowOrLayoutChange: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowOrLayoutChange?()
        }

        override func setFrameSize(_ newSize: NSSize) {
            let changed = abs(frame.width - newSize.width) > 0.25 || abs(frame.height - newSize.height) > 0.25
            super.setFrameSize(newSize)
            if changed {
                onWindowOrLayoutChange?()
            }
        }
    }

    final class Coordinator {
        private weak var window: NSWindow?
        private var observers: [NSObjectProtocol] = []
        private var anchorMaxY: CGFloat?
        private var lastScreenID: ObjectIdentifier?
        private var isAdjustingFrame = false
        private var pendingReanchor = false
        var targetContentSize: CGSize = .zero

        deinit {
            removeObservers()
        }

        private func removeObservers() {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers.removeAll()
        }

        func attach(to window: NSWindow?) {
            guard let window, self.window !== window else { return }
            removeObservers()
            self.window = window
            window.isOpaque = false
            window.backgroundColor = .clear
            clipToCard(window)
            resetAnchor(for: window)

            let nc = NotificationCenter.default
            observers.append(nc.addObserver(
                forName: NSWindow.didResizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.scheduleReanchor()
            })
            observers.append(nc.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                guard let self, let win = self.window else { return }
                win.backgroundColor = .clear
                self.clipToCard(win)
                self.resetAnchor(for: win)
                self.reanchorIfNeeded()
                self.scheduleReanchor()
            })
            observers.append(nc.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                guard let self, let win = self.window else { return }
                self.resetAnchor(for: win)
                self.reanchorIfNeeded()
            })
        }

        private func clipToCard(_ window: NSWindow) {
            guard let contentView = window.contentView else { return }
            MenuBarWindowShape.apply(to: contentView)
            window.invalidateShadow()
        }

        func scheduleReanchor() {
            guard !pendingReanchor else { return }
            pendingReanchor = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingReanchor = false
                self.reanchorIfNeeded()
            }
        }

        private func resetAnchor(for window: NSWindow) {
            let screen = window.screen ?? NSScreen.main
            self.lastScreenID = screen.map { ObjectIdentifier($0) }
            if let visibleMaxY = screen?.visibleFrame.maxY {
                self.anchorMaxY = window.frame.maxY >= visibleMaxY - 20 ? window.frame.maxY : (visibleMaxY - 4)
            } else {
                self.anchorMaxY = window.frame.maxY
            }
        }

        func reanchorIfNeeded() {
            guard !isAdjustingFrame,
                  let window, window.isVisible,
                  let screen = window.screen ?? NSScreen.main else { return }

            let currentScreenID = ObjectIdentifier(screen)
            if lastScreenID != currentScreenID {
                resetAnchor(for: window)
            }

            let visible = screen.visibleFrame
            let frame = window.frame
            var targetFrameSize = frame.size

            let measured = targetContentSize.width > 20 && targetContentSize.height > 20
            let fitting = measured ? nil : window.contentView?.fittingSize
            if let desiredContentSize = MenuBarPopoverGeometry.resolvedContentSize(
                measured: targetContentSize,
                fitting: fitting,
                fixedWidth: VGComponentTokens.Popover.width
            ) {
                let fittedFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: desiredContentSize)).size
                if abs(fittedFrameSize.width - frame.width) > 0.25 || abs(fittedFrameSize.height - frame.height) > 0.25 {
                    targetFrameSize = fittedFrameSize
                }

                // Unlock minSize/contentMinSize if AppKit/NSHostingView cached a larger expanded minimum.
                if window.contentMinSize.width > desiredContentSize.width || window.contentMinSize.height > desiredContentSize.height {
                    window.contentMinSize = NSSize(
                        width: min(window.contentMinSize.width, desiredContentSize.width),
                        height: min(window.contentMinSize.height, desiredContentSize.height)
                    )
                }
            }

            let desired = MenuBarPopoverGeometry.anchoredFrame(
                currentFrame: frame,
                targetFrameSize: targetFrameSize,
                anchorMaxY: anchorMaxY,
                visibleFrame: visible
            )

            if window.minSize.width > desired.width || window.minSize.height > desired.height {
                window.minSize = NSSize(
                    width: min(window.minSize.width, desired.width),
                    height: min(window.minSize.height, desired.height)
                )
            }

            let sizeChanged = abs(desired.width - frame.width) > 0.25 || abs(desired.height - frame.height) > 0.25
            let originChanged = abs(desired.origin.y - frame.origin.y) > 0.25 && (sizeChanged || abs(frame.maxY - min(anchorMaxY ?? (visible.maxY - 4), visible.maxY)) > 2.0)

            if sizeChanged || originChanged {
                isAdjustingFrame = true
                window.setFrame(desired, display: false)
                if sizeChanged { window.invalidateShadow() }
                isAdjustingFrame = false
            }
        }
    }
}
