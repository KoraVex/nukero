import SwiftUI
import Darwin
import NukeroSchema

/// «Проверка защиты»: a plain verdict, the exit-check note and the 16 checks in four groups.
struct DiagnosticsAuditSection: View {
    @Bindable var vm: NukeroViewModel

    @State private var expanded: Set<Int> = []
    @State private var showReferenceConsent = false

    var body: some View {
        VStack(alignment: .leading, spacing: VGTokens.Spacing.gridGap) {
            verdictCard

            if currentSessionHoldsGid888() {
                VGErrorBanner(message: L("Текущая пользовательская сессия всё ещё содержит GID 888 (nukero). Выйдите из системы или перезагрузите Mac для полной изоляции профиля браузера."))
            }

            if let report = vm.auditReport {
                if AuditPresentation.count(.waitingForReference, in: report) > 0 {
                    referenceNote(waiting: AuditPresentation.count(.waitingForReference, in: report))
                }
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 380), spacing: VGTokens.Spacing.gridGap, alignment: .top)],
                    alignment: .leading,
                    spacing: VGTokens.Spacing.gridGap
                ) {
                    ForEach(AuditGroup.allCases) { group in
                        let items = AuditPresentation.items(of: group, in: report)
                        if !items.isEmpty {
                            groupCard(group, items: items)
                        }
                    }
                }
            }
        }
        .confirmationDialog(
            L("Сравнить с вашим IP?"),
            isPresented: $showReferenceConsent,
            titleVisibility: .visible
        ) {
            Button(L("Узнать мой IP и сравнить")) {
                Task { await vm.acquireReferenceIP() }
            }
            Button(L("Отмена"), role: .cancel) {}
        } message: {
            Text(L("Ваш реальный IP-адрес будет отправлен внешнему сервису api.ipify.org в обход VPN. Он нужен только чтобы проверить, что выход туннеля с ним не совпадает. Адрес хранится в памяти на этом Mac до 1 часа и сбрасывается при смене сети."))
        }
    }

    // MARK: Verdict

    private var verdictCard: some View {
        let style = verdictStyle
        return VGCard(padding: 18, accentBorder: style.color.opacity(0.7)) {
            HStack(alignment: .center, spacing: 16) {
                Image(systemName: style.icon)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(style.color)
                    .frame(width: 54, height: 54)
                    .background(style.color.opacity(0.16), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(style.title)
                        .font(VGTokens.Typography.pageTitle)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                    Text(style.subtitle)
                        .font(VGTokens.Typography.body)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let report = vm.auditReport {
                        countPills(report)
                            .padding(.top, 4)
                    }
                }

                Spacer(minLength: 12)

                VStack(alignment: .trailing, spacing: 6) {
                    SakugaButton(
                        vm.isRunningAudit ? L("Проверяем…") : (vm.auditReport == nil ? L("Проверить защиту") : L("Проверить снова")),
                        systemImage: "play.fill",
                        variant: .primary,
                        impact: .high,
                        isLoading: vm.isRunningAudit
                    ) {
                        Task { await vm.runSecurityAudit() }
                    }
                    .disabled(vm.isRunningAudit || vm.isAcquiringReference)

                    if let last = vm.lastAudit {
                        Text(L("Проверено в %@", VGFormatters.formatLocalTime(last.date)))
                            .font(VGTokens.Typography.caption)
                            .monospacedDigit()
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                    }
                }
            }
        }
    }

    private struct VerdictStyle {
        let icon: String
        let color: Color
        let title: String
        let subtitle: String
    }

    private var verdictStyle: VerdictStyle {
        if vm.isRunningAudit {
            return VerdictStyle(icon: "hourglass", color: SakugaTheme.effectLine,
                                title: L("Проверяем защиту…"),
                                subtitle: L("16 проверок занимают до 20 секунд. Интернет при этом работает."))
        }
        guard let report = vm.auditReport else {
            return VerdictStyle(icon: "shield.lefthalf.filled", color: SakugaTheme.effectLine,
                                title: L("Проверьте, нет ли утечек"),
                                subtitle: L("16 проверок: kill-switch, DNS, изоляция программ и выход в интернет."))
        }
        switch AuditPresentation.verdict(for: report) {
        case .clean:
            return VerdictStyle(icon: "checkmark.shield.fill", color: VGTokens.Colors.statusProtected,
                                title: L("Утечек не найдено"),
                                subtitle: L("Интернет без VPN закрыт, DNS и программы изолированы."))
        case .warnings:
            return VerdictStyle(icon: "exclamationmark.shield.fill", color: VGTokens.Colors.statusWarning,
                                title: L("Есть замечания"),
                                subtitle: L("Защита работает, но часть проверок прошла не полностью."))
        case .incomplete:
            return VerdictStyle(icon: "questionmark.circle.fill", color: VGTokens.Colors.statusWarning,
                                title: L("Проверка не завершена"),
                                subtitle: L("Часть проверок не удалось выполнить — попробуйте ещё раз через минуту."))
        case .problem:
            return VerdictStyle(icon: "xmark.shield.fill", color: VGTokens.Colors.statusDanger,
                                title: L("Найдена проблема"),
                                subtitle: L("Посмотрите отмеченные проверки ниже или отправьте отчёт в поддержку."))
        }
    }

    private func countPills(_ report: AuditReport) -> some View {
        let pills: [(String, VGStatusBadge.Tone, Int)] = [
            (L("Пройдено: %@", "\(AuditPresentation.count(.passed, in: report))"), .protected, AuditPresentation.count(.passed, in: report)),
            (L("Проблемы: %@", "\(AuditPresentation.count(.failed, in: report))"), .danger, AuditPresentation.count(.failed, in: report)),
            (L("Замечания: %@", "\(AuditPresentation.count(.degraded, in: report))"), .warning, AuditPresentation.count(.degraded, in: report)),
            (L("Не проверено: %@", "\(AuditPresentation.count(.unknown, in: report))"), .warning, AuditPresentation.count(.unknown, in: report)),
            (L("Ждут сравнения с вашим IP: %@", "\(AuditPresentation.count(.waitingForReference, in: report))"), .neutral, AuditPresentation.count(.waitingForReference, in: report)),
            (L("Не нужны в этой сети: %@", "\(AuditPresentation.count(.notApplicable, in: report))"), .neutral, AuditPresentation.count(.notApplicable, in: report)),
        ]
        return HStack(spacing: 6) {
            ForEach(Array(pills.enumerated()).filter { $0.element.2 > 0 }, id: \.offset) { _, pill in
                VGStatusBadge(pill.0, tone: pill.1, showDot: false)
            }
        }
    }

    // MARK: Reference note

    private func referenceNote(waiting: Int) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.left.arrow.right.circle")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(SakugaTheme.effectLine)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Проверки выхода ждут сравнения: %@", "\(waiting)"))
                    .font(VGTokens.Typography.captionStrong)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                Text(L("Чтобы убедиться, что сайты видят IP сервера, нужно один раз узнать ваш настоящий IP."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            SakugaButton(
                vm.isAcquiringReference ? L("Сравниваем…") : L("Сравнить с моим IP…"),
                systemImage: "network",
                variant: .secondary,
                impact: .medium,
                isLoading: vm.isAcquiringReference
            ) {
                showReferenceConsent = true
            }
            .disabled(vm.isAcquiringReference || vm.isRunningAudit)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                .strokeBorder(SakugaTheme.effectLine.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
        )
    }

    // MARK: Groups

    private func groupCard(_ group: AuditGroup, items: [AuditTestItem]) -> some View {
        let states = items.map(AuditCheckState.init)
        let applicable = states.filter { $0 != .notApplicable }.count
        let passed = states.filter { $0 == .passed }.count
        let tone: VGStatusBadge.Tone = states.contains(.failed) ? .danger
            : (states.contains(.degraded) || states.contains(.unknown)) ? .warning
            : states.contains(.waitingForReference) ? .neutral : .protected

        return VGCard(padding: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: group.systemImage)
                        .font(VGTokens.Typography.bodyEmphasis)
                        .foregroundStyle(SakugaTheme.ink)
                        .frame(width: 30, height: 30)
                        .background(SakugaTheme.surface2, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(group.title)
                            .font(VGTokens.Typography.sectionTitle)
                            .foregroundStyle(VGTokens.Colors.textPrimary)
                        Text(group.subtitle)
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                    }
                    Spacer(minLength: 8)
                    VGStatusBadge(L("%@ из %@", "\(passed)", "\(applicable)"), tone: tone, showDot: false)
                }
                .padding(14)

                Divider().overlay(SakugaTheme.divider)

                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 {
                        Divider().overlay(SakugaTheme.divider.opacity(0.6)).padding(.leading, 42)
                    }
                    checkRow(item)
                }
            }
        }
    }

    private func checkRow(_ item: AuditTestItem) -> some View {
        let state = AuditCheckState(item)
        let isOpen = expanded.contains(item.id)
        return Button {
            withAnimation(.easeOut(duration: 0.18)) {
                if isOpen { expanded.remove(item.id) } else { expanded.insert(item.id) }
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: stateIcon(state))
                    .font(VGTokens.Typography.body)
                    .foregroundStyle(stateColor(state))
                    .frame(width: 18)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(AuditPresentation.title(for: item))
                        .font(VGTokens.Typography.bodyEmphasis)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(AuditPresentation.explanation(for: item))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(state == .failed ? VGTokens.Colors.statusDanger : VGTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if isOpen {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("#\(item.id) \(item.name)")
                                .font(VGTokens.Typography.monoCaptionEmphasis)
                                .foregroundStyle(VGTokens.Colors.textPrimary)
                            Text(item.localizedDetails)
                                .font(VGTokens.Typography.monoCaption)
                                .foregroundStyle(VGTokens.Colors.textSecondary)
                        }
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(SakugaTheme.surface2, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .padding(.top, 4)
                    }
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right")
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .padding(.top, 3)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("\(AuditPresentation.title(for: item)). \(AuditPresentation.explanation(for: item))"))
        .accessibilityHint(Text(isOpen ? L("Скрыть технические подробности") : L("Показать технические подробности")))
    }

    private func stateIcon(_ state: AuditCheckState) -> String {
        switch state {
        case .passed: return "checkmark.circle.fill"
        case .waitingForReference: return "arrow.left.arrow.right.circle.fill"
        case .notApplicable: return "minus.circle.fill"
        case .degraded: return "exclamationmark.triangle.fill"
        case .unknown: return "questionmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        }
    }

    private func stateColor(_ state: AuditCheckState) -> Color {
        switch state {
        case .passed: return VGTokens.Colors.statusProtected
        case .waitingForReference: return SakugaTheme.effectLine
        case .notApplicable: return VGTokens.Colors.textSecondary
        case .degraded, .unknown: return VGTokens.Colors.statusWarning
        case .failed: return VGTokens.Colors.statusDanger
        }
    }

    private func currentSessionHoldsGid888() -> Bool {
        let count = Darwin.getgroups(0, nil)
        guard count > 0 else { return false }
        var gids = [gid_t](repeating: 0, count: Int(count))
        let actual = Darwin.getgroups(count, &gids)
        guard actual > 0 else { return false }
        return gids.prefix(Int(actual)).contains(888)
    }
}
