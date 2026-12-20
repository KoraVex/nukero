import SwiftUI

/// Five stars, an always-visible comment box and an exact preview of what will be sent (ADR 0009).
public struct FeedbackSheet: View {
    @Bindable var vm: NukeroViewModel
    let onClose: () -> Void

    private let feedback = FeedbackService.shared

    @State private var rating: Int = 0
    @State private var comment: String = ""
    @State private var replyTo: String = ""
    @State private var attachDiagnostics: Bool = false
    @State private var showPreview: Bool = false
    @State private var eventID = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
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
        switch rating {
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
            Text(L("Оценить Nukero"))
                .font(VGTokens.Typography.sheetTitle)
            Spacer()
        }
    }

    private var stars: some View {
        VStack(spacing: 8) {
            SakugaStarRating(value: $rating)
            Text(ratingCaption)
                .font(VGTokens.Typography.captionEmphasis)
                .foregroundStyle(VGTokens.Colors.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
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
                 : L("Укажите, если хотите получить ответ."))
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

    private var outgoing: FeedbackRecord {
        var record = feedback.makeFeedbackRecord(rating: rating, comment: comment, replyTo: replyTo,
                                                 diagnostics: attachDiagnostics ? diagnosticsText : nil)
        record.eventId = eventID
        return record
    }

    private var previewText: String {
        if attachDiagnostics && isPreparingDiagnostics { return L("Собираю…") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return (try? String(decoding: encoder.encode(outgoing), as: UTF8.self)) ?? ""
    }

    private var autoReportsSection: some View {
        VGCard(padding: 12) {
            HStack(alignment: .center, spacing: 12) {
                Text(L("Автоматически отправлять отчёты о сбоях и сводки ошибок"))
                    .font(VGTokens.Typography.bodyEmphasis)
                Spacer(minLength: 8)
                SakugaCompactToggle(isOn: $autoReports, label: L("Автоматически отправлять отчёты о сбоях и сводки ошибок"))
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
                try await feedback.sendFeedback(outgoing)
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
