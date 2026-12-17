import SwiftUI

/// Sheets and popovers with their own Sakuga stage.
///
/// A sheet or popover is a separate window but inherits the parent's `sakugaFX` engine, while the
/// `"sakugaStage"` coordinate space only exists in the parent window. Without a stage of its own,
/// a control inside the sheet would paint its burst on the parent window's canvas at the sheet's local
/// coordinates — effects land in the wrong place. Every presentation therefore goes through these
/// wrappers (raw `.sheet(` / `.popover(` are forbidden by `ContractTests`).
public extension View {
    func sakugaSheet<Content: View>(
        isPresented: Binding<Bool>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) {
            SakugaStageContainer { content() }
        }
    }

    func sakugaSheet<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        sheet(item: item, onDismiss: onDismiss) { value in
            SakugaStageContainer { content(value) }
        }
    }

    /// An opaque Paper & Ink popover (no system vibrancy) with its own stage.
    func sakugaPopover<Content: View>(
        isPresented: Binding<Bool>,
        attachmentAnchor: PopoverAttachmentAnchor = .rect(.bounds),
        arrowEdge: Edge = .top,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        popover(isPresented: isPresented, attachmentAnchor: attachmentAnchor, arrowEdge: arrowEdge) {
            SakugaStageContainer(isPopover: true) {
                content()
                    .overlay(
                        RoundedRectangle(cornerRadius: SakugaTheme.Metrics.cardRadius, style: .continuous)
                            .strokeBorder(SakugaTheme.ink, lineWidth: SakugaTheme.Metrics.borderWidth)
                    )
                    .padding(3)
            }
            .presentationBackground(SakugaTheme.card)
        }
    }
}

/// Click-to-toggle for a popover trigger. The popover closes on the mouse-down outside it, so the
/// same click then reaches the trigger; within `reopenGuard` of a close it must not reopen.
enum SakugaPopoverToggle {
    static let reopenGuard: TimeInterval = 0.35

    static func mayOpen(open: Bool, closedAt: Date, now: Date = Date()) -> Bool {
        open || now.timeIntervalSince(closedAt) >= reopenGuard
    }
}
