import AppKit
import SwiftUI

/// Banners of the menu bar window; shown only while something needs attention.
struct MenuBarErrorBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        VGCard(padding: VGPrimitives.Space.s10, accentBorder: VGTokens.Colors.statusDanger.opacity(0.6)) {
            HStack(spacing: VGPrimitives.Space.s8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(VGTokens.Typography.captionStrong)
                    .foregroundStyle(VGTokens.Colors.statusDanger)
                    .accessibilityHidden(true)

                Text(message)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .lineLimit(3)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(message)

                Spacer(minLength: VGPrimitives.Space.s4)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(VGTokens.Typography.caption)
                }
                .buttonStyle(VGIconButtonStyle())
                .help(L("Скопировать текст ошибки"))
                .accessibilityLabel(L("Скопировать текст ошибки"))

                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(VGTokens.Typography.caption)
                }
                .buttonStyle(VGIconButtonStyle())
                .help(L("Закрыть уведомление"))
                .accessibilityLabel(L("Закрыть уведомление об ошибке"))
            }
        }
    }
}

struct MenuBarPauseBanner: View {
    @Bindable var vm: NukeroViewModel
    let endDate: Date

    var body: some View {
        VGCard(padding: VGPrimitives.Space.s10, accentBorder: VGTokens.Colors.statusWarning.opacity(0.6)) {
            VStack(alignment: .leading, spacing: VGPrimitives.Space.s8) {
                HStack(spacing: VGPrimitives.Space.s8) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(VGTokens.Typography.captionStrong)
                        .foregroundStyle(VGTokens.Colors.statusWarning)
                        .accessibilityHidden(true)

                    Text(L("Авторизация Wi-Fi"))
                        .font(VGTokens.Typography.captionStrong)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer()

                    TimelineView(.periodic(from: .now, by: 1.0)) { context in
                        Text(VGFormatters.formatCountdown(until: endDate, now: context.date) ?? "00:00")
                            .font(VGTokens.Typography.monoCaptionEmphasis)
                            .monospacedDigit()
                            .foregroundStyle(VGTokens.Colors.statusWarning)
                    }
                }

                SakugaButton(L("Вернуть защиту"), variant: .protected, impact: .high, fullWidth: true, compact: true) {
                    Task { await vm.resumeFromPauseNow() }
                }
                .disabled(vm.isTogglingPause)
            }
        }
    }
}

struct MenuBarReconnectBanner: View {
    @Bindable var vm: NukeroViewModel
    let serverID: String

    var body: some View {
        VGCard(padding: VGPrimitives.Space.s8, accentBorder: VGTokens.Colors.statusWarning.opacity(0.6)) {
            HStack(spacing: VGPrimitives.Space.s8) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(VGTokens.Typography.captionStrong)
                    .foregroundStyle(VGTokens.Colors.statusWarning)
                Text(L("Конфиг обновлён"))
                    .font(VGTokens.Typography.caption)
                    .lineLimit(1)
                Spacer()
                SakugaButton(L("Переподключить"), variant: .primary, impact: .medium, compact: true) {
                    Task { _ = await vm.activateServer(id: serverID) }
                }
                .disabled(vm.activatingServerId != nil)
            }
        }
    }
}
