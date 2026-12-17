import SwiftUI

/// Five stars, an always-visible comment box and an exact preview of what will be sent (ADR 0009).
public struct FeedbackSheet: View {
    @Bindable var vm: NukeroViewModel
    let onClose: () -> Void

    private let feedback = FeedbackService.shared

    @State private var rating: Int = 0
    @State private var hoverRating: Int = 0
    @State private var comment: String = ""
    @State private var replyTo: String = ""
    @State private var attachDiagnostics: Bool = false
    @State private var showPreview: Bool = false
    @State private var diagnosticsText: String? = nil
    @State private var isPreparingDiagnostics: Bool = false
    @State private var isSending: Bool = false
    @State private var errorMessage: String? = nil
    @AppStorage(FeedbackService.autoReportsKey) private var autoReports: Bool = false

    public init(vm: NukeroViewModel, onClose: @escaping () -> Void) {
        self.vm = vm
        self.onClose = onClose
    }

    private var ratingCaption: String {
        switch hoverRating > 0 ? hoverRating : rating {
        case 1: return L("Очень плохо")
        case 2: return L("Плохо")
        case 3: return L("Нормально")
        case 4: return L("Хорошо")
        case 5: return L("Отлично")
        default: return L("Выберите оценку")
        }
    }

    private var commentPlaceholder: String {
        switch rating {
        case 1...3: return L("Что пошло не так? Опишите, что вы делали и что ожидали увидеть.")
        case 4...5: return L("Что понравилось? Чего не хватает, что улучшить?")
        default: return L("Пожелания, идеи, что мешает — любые подробности помогут.")
        }
    }

    private var replyToIsInvalid: Bool {
        !replyTo.trimmingCharacters(in: .whitespaces).isEmpty && FeedbackText.normalizedReplyTo(replyTo) == nil
    }

    private var canSend: Bool {
        rating > 0 && !isSending && !isPreparingDiagnostics && feedback.isConfigured && !replyToIsInvalid
            && comment.count <= FeedbackLimits.commentMax
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
                .padding(VGTokens.Spacing.sheetPadding)
            Divider().overlay(SakugaTheme.divider)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    stars
                    commentField
                    replyField
                    attachments
                    autoReportsSection
                    if !feedback.isConfigured {
                        VGErrorBanner(
                            message: L("Отправка отзывов ещё не настроена в этой сборке."),
                            tone: .warning
                        )
                    }
                    if let errorMessage {
                        VGErrorBanner(message: errorMessage)
                    }
                }
                .padding(VGTokens.Spacing.sheetPadding)
            }
            .frame(maxHeight: 560)
            Divider().overlay(SakugaTheme.divider)
            footer
                .padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 560)
        .background(SakugaTheme.background)
        .onChange(of: attachDiagnostics) { _, attach in
            if attach && diagnosticsText == nil { prepareDiagnostics() }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "star.bubble")
                .font(VGTokens.Typography.iconMedium)
                .foregroundStyle(VGTokens.Colors.accentPrimary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Оценить Nukero"))
                    .font(VGTokens.Typography.sheetTitle)
                Text(L("Отзыв читает разработчик. Ключи, адреса серверов и посещённые сайты не отправляются."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode = false

    private var stars: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ForEach(1...5, id: \.self) { value in
                    let filled = value <= (hoverRating > 0 ? hoverRating : rating)
                    Button {
                        rating = value
                    } label: {
                        Image(systemName: filled ? "star.fill" : "star")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(filled ? SakugaTheme.accentText : SakugaTheme.dim)
                            .scaleEffect(!reduceMotion && !quietMode && hoverRating == value ? 1.14 : 1)
                            .animation(reduceMotion || quietMode ? nil : .spring(duration: 0.2), value: hoverRating)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in hoverRating = inside ? value : (hoverRating == value ? 0 : hoverRating) }
                    .accessibilityLabel(L("%@ из 5", "\(value)"))
                    .accessibilityAddTraits(value == rating ? .isSelected : [])
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L("Оценка"))
            Text(ratingCaption)
                .font(VGTokens.Typography.captionEmphasis)
                .foregroundStyle(VGTokens.Colors.textSecondary)
        }
    }

    private var commentField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Комментарий"))
                .font(VGTokens.Typography.captionStrong)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $comment)
                    .font(VGTokens.Typography.body)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .accessibilityLabel(L("Комментарий"))
                if comment.isEmpty {
                    Text(commentPlaceholder)
                        .font(VGTokens.Typography.body)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: 130)
            .background(SakugaTheme.surface2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                    .strokeBorder(SakugaTheme.ink, lineWidth: VGComponentTokens.Card.borderWidth)
            )
            HStack {
                Spacer()
                Text("\(comment.count)/\(FeedbackLimits.commentMax)")
                    .font(VGTokens.Typography.monoMicro)
                    .foregroundStyle(comment.count > FeedbackLimits.commentMax ? VGTokens.Colors.statusDanger : VGTokens.Colors.textSecondary)
            }
        }
    }

    private var replyField: some View {
        VStack(alignment: .leading, spacing: 6) {
            SakugaField(L("Почта для ответа (необязательно)"), text: $replyTo, isInvalid: replyToIsInvalid, monospaced: false)
                .textContentType(.emailAddress)
            Text(replyToIsInvalid
                 ? L("Похоже, адрес введён с ошибкой.")
                 : L("Укажите, если хотите получить ответ. Почта видна только разработчику."))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(replyToIsInvalid ? VGTokens.Colors.statusDanger : VGTokens.Colors.textSecondary)
        }
    }

    private var attachments: some View {
        VStack(alignment: .leading, spacing: 8) {
            SakugaCheckbox(isChecked: $attachDiagnostics, label: L("Приложить диагностику (логи и аудит без ключей, адресов и Wi-Fi)"))
                .font(VGTokens.Typography.caption)
            DisclosureGroup(isExpanded: $showPreview) {
                ScrollView {
                    Text(previewText)
                        .font(VGTokens.Typography.monoCaption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                }
                .frame(height: 180)
                .background(SakugaTheme.surface2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
            } label: {
                Text(L("Что будет отправлено"))
                    .font(VGTokens.Typography.caption)
            }
        }
    }

    private var previewText: String {
        var parts = [L("Техническая сводка:"), feedback.summaryText()]
        if attachDiagnostics {
            parts.append("")
            parts.append(L("Диагностика:"))
            parts.append(isPreparingDiagnostics ? L("Собираю…") : (diagnosticsText ?? ""))
        }
        return parts.joined(separator: "\n")
    }

    private var autoReportsSection: some View {
        VGCard(padding: 12) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Отправлять отчёты о сбоях автоматически"))
                        .font(VGTokens.Typography.bodyEmphasis)
                    Text(L("Если Nukero или его службы упадут, разработчик получит тип ошибки и стек вызовов, а раз в сутки — список ошибок приложения. Без адресов, ключей и сайтов."))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                SakugaCompactToggle(isOn: $autoReports, label: L("Отправлять отчёты о сбоях автоматически"))
            }
        }
    }

    private var footer: some View {
        HStack {
            SakugaButton(L("Отмена"), variant: .secondary, impact: .light) { onClose() }
            Spacer()
            SakugaButton(L("Отправить"), systemImage: "paperplane", variant: .primary, impact: .high, isLoading: isSending) {
                send()
            }
            .disabled(!canSend)
        }
    }

    private func prepareDiagnostics() {
        isPreparingDiagnostics = true
        Task {
            let report = await vm.prepareSupportReport()
            diagnosticsText = feedback.diagnosticsAttachment(supportReport: report)
            isPreparingDiagnostics = false
        }
    }

    private func send() {
        guard canSend else { return }
        isSending = true
        errorMessage = nil
        Task {
            do {
                try await feedback.sendFeedback(
                    rating: rating,
                    comment: comment,
                    replyTo: replyTo,
                    diagnostics: attachDiagnostics ? diagnosticsText : nil
                )
                isSending = false
                vm.showToast(L("Спасибо! Отзыв отправлен."), isError: false)
                onClose()
            } catch {
                isSending = false
                errorMessage = L("Не удалось отправить: %@", error.localizedDescription)
            }
        }
    }
}
