import SwiftUI

public struct WebsitesManagementView: View {
    @Bindable var vm: NukeroViewModel

    @FocusState private var editingDomain: Bool
    @State private var newDomainText: String = ""
    @State private var newDomainAction: RuleAction = .proxy
    @State private var selectedFilter: DomainFilter = .all
    @State private var searchDomain: String = ""
    @State private var newIPText: String = ""
    @State private var newIPAction: RuleAction = .proxy
    private enum Pane { case domains, profiles, network }
    @State private var pane: Pane = .domains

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

            SakugaTabs(items: [
                SakugaTabItem(id: Pane.domains, title: L("Домены")),
                SakugaTabItem(id: Pane.profiles, title: L("Профили и пресеты")),
                SakugaTabItem(id: Pane.network, title: L("DNS и IP"))
            ], selection: $pane)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, VGTokens.Spacing.pagePadding)
            .padding(.top, 12)

            switch pane {
            case .domains:
                domainEditor
            case .profiles:
                ScrollView {
                    VStack(spacing: VGTokens.Spacing.sectionGap) {
                        RuleProfilesBar(vm: vm)
                        presetsBlock
                    }
                    .padding(VGTokens.Spacing.pagePadding)
                }
            case .network:
                ScrollView {
                    advancedRoutingBlock.padding(VGTokens.Spacing.pagePadding)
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

    @ViewBuilder
    private var domainEditor: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "globe")
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .accessibilityHidden(true)
                    TextField(L("Домен или URL…"), text: $newDomainText)
                        .textFieldStyle(.plain)
                        .font(VGTokens.Typography.caption)
                        .focused($editingDomain)
                        .onSubmit { addDomainAction() }

                    if !newDomainText.isEmpty {
                        Button {
                            newDomainText = ""
                            editingDomain = true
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
                .frame(height: VGPrimitives.Space.s32)
                .background(SakugaTheme.card, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control))
                .overlay {
                    RoundedRectangle(cornerRadius: VGTokens.Radius.control)
                        .strokeBorder(editingDomain ? SakugaTheme.accentText : SakugaTheme.dim, lineWidth: editingDomain ? 2 : 1)
                }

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

            if !vm.rules.domains.isEmpty {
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
                        helpText: L("UDP идёт на сервер внутри зашифрованного соединения: собеседник и сайты видят только IP сервера. Если туннель недоступен, UDP блокируется, а не уходит напрямую. Если выключить, отклоняется только UDP, не подпавший ни под одно правило; UDP по правилам «Прокси» (приложения, домены, IP) по-прежнему идёт через туннель."),
                        isOn: $vm.rules.presets.udpProxy
                    )

                    presetToggle(
                        title: L("Блокировка QUIC"),
                        subtitle: L("UDP:443 — браузеры перейдут на TCP"),
                        helpText: L("Блокирует HTTP/3 (UDP:443) на всех маршрутах. Браузеры автоматически переходят на HTTP/2 по TCP, который через туннель работает быстрее и стабильнее, чем QUIC внутри TCP."),
                        isOn: $vm.rules.presets.blockQuic
                    )

                    presetToggle(
                        title: L("Блокировка рекламы"),
                        subtitle: L("Локальный rule-set (или выберите AdGuard DoH)"),
                        helpText: L("Использует встроенный локальный список category-ads-all.srs (+RAM для sing-box). Альтернатива без расхода памяти — выбрать AdGuard в настройках DNS (DoH) ниже."),
                        isOn: $vm.rules.presets.blockAds
                    )
                }
            }
        }
    }

    private var advancedRoutingBlock: some View {
        VGCard(padding: VGComponentTokens.Card.paddingCompact) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "slider.horizontal.3")
                        .font(VGTokens.Typography.captionStrong)
                        .foregroundStyle(VGTokens.Colors.accentPrimary)
                    Text(L("DNS (DoH) и IP/CIDR-правила"))
                        .font(VGTokens.Typography.captionEmphasis)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                    if !vm.rules.ipRules.isEmpty {
                        VGStatusBadge("\(vm.rules.ipRules.count) IP", tone: .neutral)
                    }
                }
                Divider().opacity(0.4)

                // DoH settings
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("Удалённый DNS (DoH, через туннель)"))
                            .font(VGTokens.Typography.captionEmphasis)
                        Picker("", selection: Binding(
                            get: { vm.rules.dns.remote.preset },
                            set: {
                                vm.rules.dns.remote.preset = $0
                                vm.hasUnappliedChanges = true
                            }
                        )) {
                            Text("Cloudflare (1.1.1.1)").tag(RemoteDNSPreset.cloudflare.rawValue)
                            Text("Quad9 (9.9.9.9)").tag(RemoteDNSPreset.quad9.rawValue)
                            Text("Google (8.8.8.8)").tag(RemoteDNSPreset.google.rawValue)
                            Text("AdGuard (94.140.14.14)").tag(RemoteDNSPreset.adguard.rawValue)
                            Text(L("Свой DoH")).tag(RemoteDNSPreset.custom.rawValue)
                        }
                        .labelsHidden()
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("Прямой DNS (DoH, для direct-правил)"))
                            .font(VGTokens.Typography.captionEmphasis)
                        Picker("", selection: Binding(
                            get: { vm.rules.dns.direct.preset },
                            set: {
                                vm.rules.dns.direct.preset = $0
                                vm.hasUnappliedChanges = true
                            }
                        )) {
                            Text("Yandex (77.88.8.8)").tag(DirectDNSPreset.yandex.rawValue)
                            Text("Cloudflare (1.1.1.1)").tag(DirectDNSPreset.cloudflare.rawValue)
                            Text(L("Свой DoH")).tag(DirectDNSPreset.custom.rawValue)
                        }
                        .labelsHidden()
                    }
                }

                if vm.rules.dns.remote.preset == RemoteDNSPreset.custom.rawValue {
                    customDoHFields(
                        label: L("Свой удалённый DoH (IPv4 + SNI)"),
                        upstream: $vm.rules.dns.remote
                    )
                }
                if vm.rules.dns.direct.preset == DirectDNSPreset.custom.rawValue {
                    customDoHFields(
                        label: L("Свой прямой DoH (IPv4 + SNI)"),
                        upstream: $vm.rules.dns.direct
                    )
                }

                Divider().opacity(0.4)

                // IP/CIDR rules
                Text(L("IPv4 / CIDR правила (%@)", "\(vm.rules.ipRules.count)"))
                    .font(VGTokens.Typography.captionEmphasis)

                HStack(spacing: 8) {
                    TextField(L("IPv4 или CIDR (например, 203.0.113.0/24)…"), text: $newIPText)
                        .textFieldStyle(.roundedBorder)
                        .font(VGTokens.Typography.monoCaption)
                        .onSubmit { addIPRuleAction() }

                    SakugaTabs(
                        items: RuleAction.allCases.map { SakugaTabItem(id: $0, title: $0.displayName) },
                        selection: $newIPAction,
                        compact: true
                    )
                    .fixedSize()

                    SakugaButton(L("Добавить"), systemImage: "plus", variant: .secondary, impact: .light, compact: true, action: addIPRuleAction)
                        .disabled(newIPText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if !vm.rules.ipRules.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(vm.rules.ipRules) { ipRule in
                            HStack(spacing: 8) {
                                Text(ipRule.cidr)
                                    .font(VGTokens.Typography.monoCaption)
                                if let reason = IPRuleReachability.ineffectiveReason(
                                    cidr: ipRule.cidr,
                                    action: ipRule.action.rawValue,
                                    relayIPs: vm.status.relayIp.map { [$0] } ?? []
                                ) {
                                    VGStatusBadge(L("Не действует"), tone: .warning)
                                        .help(Self.bypassExplanation(reason))
                                }
                                Spacer()
                                VGStatusBadge(ipRule.action.displayName, tone: ipRule.action == .proxy ? .accent : (ipRule.action == .direct ? .protected : .danger))
                                Button {
                                    vm.rules.ipRules.removeAll { $0.id == ipRule.id }
                                    vm.hasUnappliedChanges = true
                                } label: {
                                    Image(systemName: "trash")
                                        .font(VGTokens.Typography.caption)
                                }
                                .buttonStyle(VGIconButtonStyle(isDestructive: true))
                            }
                        }
                    }
                }
            }
        }
    }

    private func customDoHFields(label: String, upstream: Binding<DNSUpstreamConfig>) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)
            TextField("1.1.1.1", text: Binding(
                get: { upstream.wrappedValue.server ?? "" },
                set: { upstream.wrappedValue.server = $0; vm.hasUnappliedChanges = true }
            ))
            .textFieldStyle(.roundedBorder)
            .frame(width: 120)
            TextField("SNI", text: Binding(
                get: { upstream.wrappedValue.serverName ?? "" },
                set: { upstream.wrappedValue.serverName = $0; vm.hasUnappliedChanges = true }
            ))
            .textFieldStyle(.roundedBorder)
            .frame(width: 160)
            TextField("/dns-query", text: Binding(
                get: { upstream.wrappedValue.path ?? "/dns-query" },
                set: { upstream.wrappedValue.path = $0; vm.hasUnappliedChanges = true }
            ))
            .textFieldStyle(.roundedBorder)
            .frame(width: 120)
        }
    }

    private func addIPRuleAction() {
        let trimmed = newIPText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        vm.rules.ipRules.append(IPRule(cidr: trimmed, action: newIPAction, enabled: true))
        vm.hasUnappliedChanges = true
        newIPText = ""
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
                compact: true,
                inline: true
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

extension WebsitesManagementView {
    /// Why an IP rule never matches: these ranges are routed around the tunnel, so `proxy`/`block` have no effect.
    static func bypassExplanation(_ reason: IPRuleBypassReason) -> String {
        switch reason {
        case .privateNetwork:
            return L("Адреса локальной сети идут мимо туннеля, поэтому правило «через VPN» или «блокировать» на них не действует.")
        case .loopback:
            return L("Адреса 127.0.0.0/8 — это сам Mac, они не проходят через туннель.")
        case .linkLocal:
            return L("Link-local адреса 169.254.0.0/16 идут мимо туннеля, правило на них не действует.")
        case .multicast:
            return L("Multicast-адреса идут мимо туннеля, правило на них не действует.")
        case .broadcast:
            return L("Широковещательный адрес идёт мимо туннеля, правило на него не действует.")
        case .serverAddress:
            return L("Это адрес VPN-сервера: соединение с ним всегда идёт напрямую, иначе туннель замкнётся сам на себя.")
        }
    }
}
