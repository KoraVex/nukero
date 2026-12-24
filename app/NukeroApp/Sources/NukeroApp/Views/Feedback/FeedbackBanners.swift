import SwiftUI

/// Quiet rating request on the dashboard; shown only when `FeedbackPromptPolicy` allows it.
struct FeedbackRatingPromptCard: View {
    let onRate: () -> Void
    let onLater: () -> Void
    let onNever: () -> Void

    var body: some View {
        VGCard(padding: VGComponentTokens.Card.paddingCompact, accentBorder: VGTokens.Colors.accentPrimary.opacity(0.5)) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: VGPrimitives.Space.s10) { content; Spacer(minLength: 8); buttons }
                VStack(alignment: .leading, spacing: 10) { content; HStack { Spacer(); buttons } }
            }
        }
    }

    private var content: some View {
        HStack(spacing: VGPrimitives.Space.s10) {
            Image(systemName: "star.bubble.fill")
                .foregroundStyle(VGTokens.Colors.statusWarning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Как вам Nukero?"))
                    .font(VGTokens.Typography.bodyEmphasis)
                Text(L("Поставьте оценку и напишите пару слов — это помогает решить, что улучшать дальше."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            SakugaMenuButton {
                Button(L("Напомнить позже"), systemImage: "clock", action: onLater)
                Button(L("Больше не спрашивать"), systemImage: "bell.slash", action: onNever)
            } label: {
                Text(L("Позже"))
                    .font(VGTokens.Typography.caption)
            }
            .fixedSize()
            SakugaButton(L("Оценить"), systemImage: "star", variant: .primary, impact: .light, compact: true, action: onRate)
        }
    }
}

/// Offers to send crash summaries when automatic reports are off.
struct FeedbackCrashBanner: View {
    let crashes: [FeedbackService.PendingCrash]
    let isConfigured: Bool
    let onSend: () -> Void
    let onAlwaysSend: () -> Void
    let onDismiss: () -> Void

    private var processList: String {
        Array(Set(crashes.map(\.summary.process))).sorted().joined(separator: ", ")
    }

    var body: some View {
        VGCard(padding: VGComponentTokens.Card.paddingCompact, accentBorder: VGTokens.Colors.statusWarning.opacity(0.6)) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: VGPrimitives.Space.s10) {
                    Image(systemName: "ladybug.fill")
                        .foregroundStyle(VGTokens.Colors.statusWarning)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Обнаружен сбой: %@", processList))
                            .font(VGTokens.Typography.bodyEmphasis)
                        Text(L("Отправить разработчику тип ошибки и стек вызовов? Без адресов, ключей, имени компьютера и сайтов."))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    Spacer()
                    SakugaButton(L("Скрыть"), variant: .secondary, impact: .light, compact: true, action: onDismiss)
                    if isConfigured {
                        SakugaButton(L("Всегда отправлять"), variant: .secondary, impact: .light, compact: true, action: onAlwaysSend)
                        SakugaButton(L("Отправить"), systemImage: "paperplane", variant: .primary, impact: .light, compact: true, action: onSend)
                    }
                }
            }
        }
    }
}

/// Asked once: anonymous usage statistics stay off until the user agrees.
struct UsageConsentCard: View {
    let preview: () -> String
    let onAnswer: (Bool) -> Void
    @State private var shownPreview: String?

    var body: some View {
        VGCard(padding: VGComponentTokens.Card.paddingCompact, accentBorder: VGTokens.Colors.accentPrimary.opacity(0.5)) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: VGPrimitives.Space.s10) {
                    Image(systemName: "chart.bar.fill")
                        .foregroundStyle(VGTokens.Colors.accentPrimary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Отправлять анонимную статистику?"))
                            .font(VGTokens.Typography.bodyEmphasis)
                        Text(L("Раз в день: версии, сколько дней работала защита и счётчики сбоев. Без сайтов, адресов серверов и ключей. Выключается в настройках."))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                if let shownPreview {
                    Text(shownPreview)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    SakugaButton(L("Что отправится"), variant: .secondary, impact: .light, compact: true) {
                        shownPreview = shownPreview == nil ? preview() : nil
                    }
                    Spacer()
                    SakugaButton(L("Не отправлять"), variant: .secondary, impact: .light, compact: true) { onAnswer(false) }
                    SakugaButton(L("Отправлять"), variant: .secondary, impact: .light, compact: true) { onAnswer(true) }
                }
            }
        }
    }
}
