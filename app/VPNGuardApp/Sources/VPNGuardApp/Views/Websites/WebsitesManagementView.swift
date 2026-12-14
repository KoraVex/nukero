import SwiftUI

public struct WebsitesManagementView: View {
    @Bindable var vm: VPNGuardViewModel

    @State private var newDomainText: String = ""
    @State private var newDomainAction: RuleAction = .proxy
    @State private var selectedFilter: DomainFilter = .all
    @State private var searchDomain: String = ""

    enum DomainFilter: String, CaseIterable, Identifiable {
        case all = "Все"
        case proxy = "Туннель"
        case direct = "Напрямую"
        case block = "Блок"

        var id: String { rawValue }

        /// Display name in the chosen language (the raw value is the stable Russian key).
        var title: String { L(rawValue) }
    }

    private var filteredDomains: [DomainRule] {
        vm.rules.domains.filter { rule in
            if !searchDomain.isEmpty && !rule.domain.localizedCaseInsensitiveContains(searchDomain) {
                return false
            }
            switch selectedFilter {
            case .all: return true
            case .proxy: return rule.action == .proxy
            case .direct: return rule.action == .direct
            case .block: return rule.action == .block
            }
        }
    }

    private func binding(for rule: DomainRule) -> Binding<DomainRule> {
        Binding(
            get: { vm.rules.domains.first(where: { $0.id == rule.id }) ?? rule },
            set: { updated in
                if let idx = vm.rules.domains.firstIndex(where: { $0.id == rule.id }) {
                    vm.rules.domains[idx] = updated
                }
            }
        )
    }

    public var body: some View {
        VStack(spacing: 0) {
            VGPageHeader(
                title: L("Сайты и домены"),
                subtitle: L("Пользовательские правила маршрутизации и системные пресеты")
            )

            VStack(spacing: 12) {
                presetsBlock

                HStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "globe")
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .accessibilityHidden(true)
                        TextField(L("Домен или URL (например, 2ip.io или https://ai.com)…"), text: $newDomainText)
                            .textFieldStyle(.plain)
                            .font(VGTokens.Typography.caption)
                            .onSubmit { addDomainAction() }

                        if !newDomainText.isEmpty {
                            Button {
                                newDomainText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(VGTokens.Typography.caption)
                            }
                            .buttonStyle(VGIconButtonStyle())
                            .help(L("Очистить поле домена"))
                            .accessibilityLabel(L("Очистить поле домена"))
                        }
                    }
                    .padding(.horizontal, VGPrimitives.Space.s10)
                    .padding(.vertical, newDomainText.isEmpty ? VGPrimitives.Space.s6 : VGPrimitives.Space.s2)
                    .frame(minHeight: 30)
                    .background(
                        RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                            .fill(VGTokens.Colors.surfaceLevel2)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                            .strokeBorder(VGTokens.Colors.borderSubtle, lineWidth: VGComponentTokens.Card.borderWidth)
                    )

                    SakugaTabs(
                        items: RuleAction.allCases.map { SakugaTabItem(id: $0, title: $0.displayName) },
                        selection: $newDomainAction,
                        compact: true
                    )
                    .fixedSize()

                    SakugaButton(L("Добавить"), systemImage: "plus", variant: .primary, impact: .medium, compact: true, action: addDomainAction)
                        .fixedSize()
                        .disabled(newDomainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: VGTokens.Spacing.gridGap) {
                        SakugaTabs(
                            items: DomainFilter.allCases.map { SakugaTabItem(id: $0, title: $0.title) },
                            selection: $selectedFilter
                        )

                        Spacer(minLength: VGTokens.Spacing.inlineGap)

                        VGSearchField(L("Поиск по доменам…"), text: $searchDomain)
                            .frame(minWidth: 180, maxWidth: 240)
                    }

                    VStack(alignment: .leading, spacing: VGTokens.Spacing.inlineGap) {
                        SakugaTabs(
                            items: DomainFilter.allCases.map { SakugaTabItem(id: $0, title: $0.title) },
                            selection: $selectedFilter
                        )

                        VGSearchField(L("Поиск по доменам…"), text: $searchDomain)
                    }
                }
            }
            .padding(.horizontal, VGTokens.Spacing.pagePadding)
            .padding(.vertical, 14)

            Divider().opacity(0.5)

            if vm.rules.domains.isEmpty {
                VGEmptyStateView(
                    icon: "globe",
                    title: L("Нет пользовательских правил сайтов"),
                    message: L("Добавьте домен в поле выше, чтобы направить его в туннель, напрямую или заблокировать.")
                )
            } else if filteredDomains.isEmpty {
                VGEmptyStateView(
                    icon: "magnifyingglass",
                    title: L("Домены не найдены"),
                    message: L("Попробуйте изменить фильтр или строку поиска.")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(filteredDomains) { rule in
                            DomainRuleRow(
                                rule: binding(for: rule),
                                onChanged: { vm.hasUnappliedChanges = true },
                                onDelete: { vm.removeDomain(id: rule.id) }
                            )
                        }
                    }
                    .padding(.horizontal, VGTokens.Spacing.pagePadding)
                    .padding(.vertical, 14)
                }
            }

            if vm.hasUnappliedChanges {
                VGUnsavedChangesBar(
                    isApplying: vm.isApplyingRules,
                    onDiscard: { vm.discardChanges() },
                    onApply: { Task { await vm.applyChanges() } }
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.2), value: vm.hasUnappliedChanges)
    }

    private var presetsBlock: some View {
        VGCard(padding: VGComponentTokens.Card.paddingCompact) {
            VStack(alignment: .leading, spacing: VGTokens.Spacing.inlineGap) {
                Text(L("Системные пресеты маршрутизации"))
                    .font(VGTokens.Typography.captionEmphasis)
                    .foregroundStyle(VGTokens.Colors.textSecondary)

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 220), spacing: VGTokens.Spacing.gridGap)],
                    alignment: .leading,
                    spacing: VGTokens.Spacing.inlineGap
                ) {
                    presetToggle(
                        title: L("AI-сервисы через туннель"),
                        subtitle: "OpenAI, Anthropic, Cursor, GitHub",
                        isOn: $vm.rules.presets.aiServicesProxy
                    )

                    presetToggle(
                        title: L("Сервисы РФ напрямую"),
                        subtitle: L(".ru, .рф, Госуслуги, Банки"),
                        isOn: $vm.rules.presets.ruDirect
                    )

                    presetToggle(
                        title: L("UDP через туннель"),
                        subtitle: L("Звонки, игры, WebRTC"),
                        helpText: L("UDP идёт на сервер внутри зашифрованного VLESS-соединения: собеседник и сайты видят только IP сервера. Если туннель недоступен, UDP блокируется, а не уходит напрямую. Выключите, чтобы отклонять весь UDP вне прямых маршрутов."),
                        isOn: $vm.rules.presets.udpProxy
                    )

                    presetToggle(
                        title: L("Блокировка QUIC"),
                        subtitle: L("UDP:443 — браузеры перейдут на TCP"),
                        helpText: L("Блокирует HTTP/3 (UDP:443) на всех маршрутах. Браузеры автоматически переходят на HTTP/2 по TCP, который через туннель работает быстрее и стабильнее, чем QUIC внутри TCP."),
                        isOn: $vm.rules.presets.blockQuic
                    )
                }
            }
        }
    }

    private func presetToggle(title: String, subtitle: String, helpText: String? = nil, isOn: Binding<Bool>) -> some View {
        HStack(spacing: VGTokens.Spacing.inlineGap) {
            VStack(alignment: .leading, spacing: VGPrimitives.Space.s2) {
                Text(title)
                    .font(VGTokens.Typography.bodyEmphasis)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: VGPrimitives.Space.s6)

            SakugaCompactToggle(isOn: isOn, label: title)
                .onChange(of: isOn.wrappedValue) { _, _ in
                    vm.hasUnappliedChanges = true
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(helpText ?? subtitle)
    }

    private func addDomainAction() {
        let clean = vm.sanitizeDomain(newDomainText)
        guard !clean.isEmpty else { return }
        vm.addDomain(input: clean, action: newDomainAction)
        newDomainText = ""
    }
}

private struct DomainRuleRow: View {
    @Binding var rule: DomainRule
    let onChanged: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: VGTokens.Radius.badge, style: .continuous)
                        .fill(actionColor.opacity(0.14))
                        .frame(width: 28, height: 28)
                    Image(systemName: actionIcon)
                        .font(VGTokens.Typography.iconSmall)
                        .foregroundStyle(actionColor)
                        .accessibilityHidden(true)
                }

                Text(rule.domain)
                    .font(VGTokens.Typography.monoCaptionEmphasis)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .opacity(rule.enabled ? 1.0 : 0.45)

            Spacer(minLength: 12)

            SakugaTabs(
                items: RuleAction.allCases.map { SakugaTabItem(id: $0, title: $0.displayName) },
                selection: $rule.action,
                compact: true
            )
            .fixedSize()
            .opacity(rule.enabled ? 1.0 : 0.45)
            .onChange(of: rule.action) { _, _ in
                onChanged()
            }

            SakugaCompactToggle(
                isOn: $rule.enabled,
                label: rule.enabled ? L("Отключить правило для %@", "\(rule.domain)") : L("Включить правило для %@", "\(rule.domain)")
            )
            .onChange(of: rule.enabled) { _, _ in
                onChanged()
            }
            .help(rule.enabled ? L("Отключить правило") : L("Включить правило"))

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(VGTokens.Typography.body)
            }
            .buttonStyle(VGIconButtonStyle(isDestructive: true))
            .help(L("Удалить правило"))
            .accessibilityLabel(L("Удалить правило для %@", "\(rule.domain)"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .vgHoverRow(cornerRadius: VGTokens.Radius.control)
    }

    private var actionColor: Color {
        switch rule.action {
        case .proxy: return VGTokens.Colors.accentPrimary
        case .direct: return VGTokens.Colors.statusProtected
        case .block: return VGTokens.Colors.statusDanger
        }
    }

    private var actionIcon: String {
        switch rule.action {
        case .proxy: return "shield.fill"
        case .direct: return "globe"
        case .block: return "xmark.octagon.fill"
        }
    }
}
