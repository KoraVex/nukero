import SwiftUI
import AppKit
import NukeroSchema

/// «Сайты и домены» on one page: ready-made presets, the user's own sites grouped by mode, and a folded
/// card with DNS and IP rules. Every change applies at once (no «Применить» bar) with an «Отменить» toast;
/// a saved rule profile replaces every rule, so it asks first (`RuleProfilesBar`).
public struct WebsitesManagementView: View {
    @Bindable var vm: NukeroViewModel

    @State private var query: String = ""
    @State private var newAction: RuleAction = .proxy
    @State private var collapsed: Set<RuleAction> = []
    @AppStorage("sitesAdvancedOpen") private var advancedOpen: Bool = false
    @State private var newIPText: String = ""
    @State private var newIPAction: RuleAction = .proxy
    /// Custom DoH being edited; sent only with «Применить», so a half-typed server never goes out.
    @State private var draftRemote: DNSUpstreamConfig? = nil
    @State private var draftDirect: DNSUpstreamConfig? = nil
    @State private var undo: UndoOffer? = nil
    @State private var confirmedId: String? = nil
    @State private var profileMenuOpen = false
    @FocusState private var finderFocused: Bool

    private struct UndoOffer: Equatable {
        let id = UUID()
        let text: String
        let previous: UserRules
        let sections: Set<RulesSection>
    }

    private struct PresetItem: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let help: String
        let key: WritableKeyPath<PresetsConfig, Bool>
    }

    private enum DNSRole { case remote, direct }

    private static let groupOrder: [RuleAction] = [.proxy, .direct, .block]

    // MARK: - Derived

    private var parsedInput: [String] { RulesStore.parseDomainList(query) }

    private func hasDomain(_ host: String) -> Bool {
        vm.rules.domains.contains { $0.domain.caseInsensitiveCompare(host) == .orderedSame }
    }

    private var freshDomains: [String] { parsedInput.filter { !hasDomain($0) } }

    /// What the list is narrowed by: the one site typed, or the raw text while it is not a site yet.
    /// Several sites at once only fill the add line.
    private var filterText: String {
        let parsed = parsedInput
        if parsed.count == 1 { return parsed[0] }
        if parsed.isEmpty { return RulesStore.cleanDomain(query) }
        return ""
    }

    private func rows(for action: RuleAction) -> [DomainRule] {
        let filter = filterText
        return vm.rules.domains.filter {
            $0.action == action && (filter.isEmpty || $0.domain.localizedCaseInsensitiveContains(filter))
        }
    }

    // MARK: - Body

    public var body: some View {
        VStack(spacing: 0) {
            VGPageHeader(
                title: L("Сайты и домены"),
                subtitle: L("Какие сайты идут через VPN, а какие мимо")
            ) {
                RuleProfilesBar(vm: vm, isOpen: $profileMenuOpen) { next, sections, text in
                    commit(next, sections: sections, confirm: nil, text: text)
                }
            }
            .zIndex(1)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    sectionTitle(L("Готовые наборы"))
                    presetsCard

                    sectionTitle(L("Свои сайты"))
                        .padding(.top, 12)
                    SiteFinderField(text: $query, focus: $finderFocused, onSubmit: addFreshDomains)
                    if !freshDomains.isEmpty {
                        addLine
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    groups

                    advancedCard
                        .padding(.top, 12)
                }
                .padding(VGTokens.Spacing.pagePadding)
                .padding(.bottom, undo == nil ? 0 : 56)
                .animation(.snappy(duration: 0.2), value: freshDomains.isEmpty)
            }
            .overlay {
                // A click anywhere below the open profile card closes it.
                if profileMenuOpen {
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture { profileMenuOpen = false }
                        .accessibilityHidden(true)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let undo {
                RuleUndoToast(text: undo.text) {
                    withAnimation(.easeOut(duration: 0.15)) { self.undo = nil }
                    Task { _ = await vm.commitRules(undo.previous, sections: undo.sections) }
                }
            }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .black, design: .rounded))
            .tracking(0.7)
            .foregroundStyle(SakugaTheme.dim)
            .padding(.horizontal, 2)
            .accessibilityAddTraits(.isHeader)
    }

    // MARK: - Presets

    private var presetItems: [PresetItem] {
        [
            PresetItem(
                id: "ai", title: L("AI-сервисы через туннель"), subtitle: "OpenAI, Anthropic, Cursor, GitHub",
                help: L("Сайты нейросетей всегда идут через VPN, даже если включён набор «Сервисы РФ напрямую»."),
                key: \.aiServicesProxy
            ),
            PresetItem(
                id: "ru", title: L("Сервисы РФ напрямую"), subtitle: L(".ru, .рф, Госуслуги, Банки"),
                help: L("Российские сайты открываются с вашего обычного IP — так работают банки и Госуслуги."),
                key: \.ruDirect
            ),
            PresetItem(
                id: "udp", title: L("UDP через туннель"), subtitle: L("Звонки, игры, WebRTC"),
                help: L("UDP идёт на сервер внутри зашифрованного соединения: собеседник и сайты видят только IP сервера. Если туннель недоступен, UDP блокируется, а не уходит напрямую. Если выключить, отклоняется только UDP, не подпавший ни под одно правило; UDP по правилам «Прокси» (приложения, домены, IP) по-прежнему идёт через туннель."),
                key: \.udpProxy
            ),
            PresetItem(
                id: "quic", title: L("Блокировка QUIC"), subtitle: L("Браузеры перейдут на TCP"),
                help: L("Блокирует HTTP/3 (UDP:443) на всех маршрутах. Браузеры автоматически переходят на HTTP/2 по TCP, который через туннель работает быстрее и стабильнее, чем QUIC внутри TCP."),
                key: \.blockQuic
            ),
            PresetItem(
                id: "ads", title: L("Блокировка рекламы"), subtitle: L("Встроенный список"),
                help: L("Использует встроенный локальный список category-ads-all.srs (+RAM для sing-box). Альтернатива без расхода памяти — выбрать AdGuard в настройках DNS (DoH) ниже."),
                key: \.blockAds
            )
        ]
    }

    private var presetsCard: some View {
        FlowLayout(spacing: 8, lineSpacing: 8) {
            ForEach(presetItems) { item in
                PresetChip(
                    title: item.title,
                    hint: "\(item.subtitle). \(item.help)",
                    isOn: vm.rules.presets[keyPath: item.key]
                ) { setPreset(item, !vm.rules.presets[keyPath: item.key]) }
            }
        }
    }

    private func setPreset(_ item: PresetItem, _ value: Bool) {
        guard vm.rules.presets[keyPath: item.key] != value else { return }
        var next = vm.rules
        next.presets[keyPath: item.key] = value
        commit(next, sections: [.sites], confirm: nil,
               text: value ? L("«%@» включён", item.title) : L("«%@» выключен", item.title))
    }

    // MARK: - Adding sites

    private var addLine: some View {
        let fresh = freshDomains
        let duplicates = parsedInput.filter { !fresh.contains($0) }
        return HStack(spacing: 10) {
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .heavy))
                .foregroundStyle(SakugaTheme.dim)
                .accessibilityHidden(true)
            Text(L("Добавить"))
                .foregroundStyle(SakugaTheme.dim)
            Text(fresh.joined(separator: ", "))
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundStyle(SakugaTheme.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(L("как"))
                .foregroundStyle(SakugaTheme.dim)
            RuleModeSwitch(selection: newAction, subject: L("новых сайтов")) { newAction = $0 }
            Spacer(minLength: 8)
            if !duplicates.isEmpty {
                Text(L("уже есть: %@", duplicates.joined(separator: ", ")))
                    .font(.system(size: 12))
                    .foregroundStyle(SakugaTheme.dim)
                    .lineLimit(1)
            }
            Button(action: addFreshDomains) {
                Text(L("Добавить"))
                    .font(.system(size: 13, weight: .heavy))
                    .foregroundStyle(SakugaTheme.background)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(Capsule().fill(SakugaTheme.ink))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .font(.system(size: 13))
        .padding(.horizontal, 12)
        .frame(minHeight: 42)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(SakugaTheme.divider, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
        )
    }

    private func addFreshDomains() {
        let fresh = freshDomains
        guard !fresh.isEmpty else { return }
        var next = vm.rules
        let added = fresh.map { DomainRule(domain: $0, action: newAction, enabled: true) }
        next.domains.append(contentsOf: added)
        collapsed.remove(newAction)
        query = ""
        let text = added.count == 1
            ? "\(added[0].domain) → \(newAction.displayName)"
            : L("Добавлено сайтов: %@ → %@", "\(added.count)", newAction.displayName)
        commit(next, sections: [.sites], confirm: added.first?.id, text: text)
    }

    // MARK: - Groups

    @ViewBuilder
    private var groups: some View {
        let filtering = !filterText.isEmpty
        let total = Self.groupOrder.reduce(0) { $0 + rows(for: $1).count }
        ForEach(Self.groupOrder, id: \.self) { action in
            let list = rows(for: action)
            if !filtering || !list.isEmpty {
                groupCard(action, rows: list, expanded: filtering || !collapsed.contains(action))
            }
        }
        if filtering && total == 0 {
            Text(freshDomains.isEmpty
                 ? L("Среди ваших сайтов такого нет")
                 : L("Среди ваших сайтов такого нет — его можно добавить строкой выше"))
                .font(.system(size: 13))
                .foregroundStyle(SakugaTheme.dim)
                .padding(.horizontal, 4)
                .padding(.vertical, 8)
        }
    }

    private func groupTitle(_ action: RuleAction) -> String {
        switch action {
        case .proxy: return L("Через туннель")
        case .direct: return L("Напрямую")
        case .block: return L("Блок")
        }
    }

    private func groupCard(_ action: RuleAction, rows list: [DomainRule], expanded: Bool) -> some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.78)) {
                    if collapsed.contains(action) { collapsed.remove(action) } else { collapsed.insert(action) }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundStyle(SakugaTheme.dim)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 12)
                    Circle()
                        .fill(RuleModeSwitch.tint(action))
                        .frame(width: 8, height: 8)
                    Text(groupTitle(action))
                        .font(.system(size: 14, weight: .heavy))
                        .foregroundStyle(SakugaTheme.ink)
                    Text("\(list.count)")
                        .font(.system(size: 12, weight: .heavy, design: .rounded))
                        .foregroundStyle(SakugaTheme.dim)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 1)
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(SakugaTheme.divider, lineWidth: 1))
                    Spacer()
                }
                .padding(.horizontal, 12)
                .frame(height: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(groupTitle(action)), \(list.count)")
            .accessibilityValue(expanded ? L("Развёрнуто") : L("Свёрнуто"))

            if expanded {
                if list.isEmpty {
                    Hairline()
                    Text(L("Пока пусто — выберите этот режим у сайта или при добавлении"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(SakugaTheme.dim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                }
                ForEach(list) { rule in
                    Hairline()
                    SiteRuleRow(
                        rule: rule,
                        isConfirmed: confirmedId == rule.id,
                        onSelect: { setMode(rule, $0) },
                        onTogglePause: { togglePause(rule) },
                        onDelete: { remove(rule) }
                    )
                }
            }
        }
        .lightCard()
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func setMode(_ rule: DomainRule, _ action: RuleAction) {
        guard !(rule.enabled && rule.action == action) else { return }
        var next = vm.rules
        guard let index = next.domains.firstIndex(where: { $0.id == rule.id }) else { return }
        next.domains[index].action = action
        next.domains[index].enabled = true
        collapsed.remove(action)
        commit(next, sections: [.sites], confirm: rule.id, text: "\(rule.domain) → \(action.displayName)")
    }

    private func togglePause(_ rule: DomainRule) {
        var next = vm.rules
        guard let index = next.domains.firstIndex(where: { $0.id == rule.id }) else { return }
        next.domains[index].enabled.toggle()
        commit(next, sections: [.sites], confirm: nil,
               text: rule.enabled ? L("%@: правило на паузе", rule.domain) : L("%@: правило снова действует", rule.domain))
    }

    private func remove(_ rule: DomainRule) {
        var next = vm.rules
        next.domains.removeAll { $0.id == rule.id }
        commit(next, sections: [.sites], confirm: nil, text: L("%@: правило удалено", rule.domain))
    }

    // MARK: - Advanced (DNS and IP rules)

    private var advancedCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { advancedOpen.toggle() }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundStyle(SakugaTheme.dim)
                        .rotationEffect(.degrees(advancedOpen ? 90 : 0))
                        .frame(width: 14)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Расширенные настройки"))
                            .font(.system(size: 14, weight: .heavy))
                            .foregroundStyle(SakugaTheme.ink)
                        Text(L("DNS-серверы и правила по IP-адресам · IP-правил: %@", "\(vm.rules.ipRules.count)"))
                            .font(.system(size: 12))
                            .foregroundStyle(SakugaTheme.dim)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(advancedOpen ? L("Развёрнуто") : L("Свёрнуто"))

            if advancedOpen {
                advancedBody
                    .padding(.leading, 38)
                    .padding(.trailing, 14)
                    .padding(.bottom, 14)
                    .transition(.opacity)
            }
        }
        .lightCard()
    }

    private var advancedBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                dnsPicker(L("DNS через туннель (DoH)"), role: .remote) {
                    Text("Cloudflare (1.1.1.1)").tag(RemoteDNSPreset.cloudflare.rawValue)
                    Text("Quad9 (9.9.9.9)").tag(RemoteDNSPreset.quad9.rawValue)
                    Text("Google (8.8.8.8)").tag(RemoteDNSPreset.google.rawValue)
                    Text("AdGuard (94.140.14.14)").tag(RemoteDNSPreset.adguard.rawValue)
                    Text(L("Свой DoH")).tag(RemoteDNSPreset.custom.rawValue)
                }
                dnsPicker(L("DNS для сайтов «напрямую» (DoH)"), role: .direct) {
                    Text("Yandex (77.88.8.8)").tag(DirectDNSPreset.yandex.rawValue)
                    Text("Cloudflare (1.1.1.1)").tag(DirectDNSPreset.cloudflare.rawValue)
                    Text(L("Свой DoH")).tag(DirectDNSPreset.custom.rawValue)
                }
            }

            if shownPreset(.remote) == RemoteDNSPreset.custom.rawValue {
                customDoHFields(L("Свой DoH через туннель"), role: .remote)
            }
            if shownPreset(.direct) == DirectDNSPreset.custom.rawValue {
                customDoHFields(L("Свой DoH для «напрямую»"), role: .direct)
            }

            Text(L("Правила по IP-адресам"))
                .font(.system(size: 12))
                .foregroundStyle(SakugaTheme.dim)
                .padding(.top, 4)

            HStack(spacing: 8) {
                TextField(L("IPv4 или сеть, напр. 203.0.113.0/24"), text: $newIPText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, design: .monospaced))
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: 9).fill(SakugaTheme.background))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(SakugaTheme.divider, lineWidth: 1.5))
                    .onSubmit(addIPRule)
                RuleModeSwitch(selection: newIPAction, subject: L("нового IP-правила")) { newIPAction = $0 }
                Button(action: addIPRule) {
                    Text(L("Добавить"))
                        .font(.system(size: 13, weight: .heavy))
                        .foregroundStyle(SakugaTheme.ink)
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .overlay(Capsule().strokeBorder(SakugaTheme.divider, lineWidth: 1.5))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(!isValidNewIP)
                .opacity(isValidNewIP ? 1 : 0.5)
            }

            let trimmedIP = newIPText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedIP.isEmpty && IPRuleReachability.parseIPv4CIDR(trimmedIP) == nil {
                Text(L("Нужен IPv4-адрес или сеть, например 203.0.113.0/24"))
                    .font(.system(size: 12))
                    .foregroundStyle(VGTokens.Colors.statusWarning)
            }

            if !vm.rules.ipRules.isEmpty {
                VStack(spacing: 0) {
                    ForEach(vm.rules.ipRules) { rule in
                        Hairline()
                        ipRuleRow(rule)
                    }
                }
            }
        }
    }

    private func upstream(_ role: DNSRole) -> DNSUpstreamConfig {
        role == .remote ? vm.rules.dns.remote : vm.rules.dns.direct
    }

    private func draft(_ role: DNSRole) -> DNSUpstreamConfig? {
        role == .remote ? draftRemote : draftDirect
    }

    private func setDraft(_ role: DNSRole, _ value: DNSUpstreamConfig?) {
        if role == .remote { draftRemote = value } else { draftDirect = value }
    }

    private func shownPreset(_ role: DNSRole) -> String {
        draft(role)?.preset ?? upstream(role).preset
    }

    private func customPreset(_ role: DNSRole) -> String {
        role == .remote ? RemoteDNSPreset.custom.rawValue : DirectDNSPreset.custom.rawValue
    }

    private func dnsPicker<Options: View>(_ label: String, role: DNSRole, @ViewBuilder options: () -> Options) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(SakugaTheme.dim)
            Picker(label, selection: Binding(
                get: { shownPreset(role) },
                set: { pickDNS($0, role: role) }
            )) {
                options()
            }
            .labelsHidden()
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A ready-made DNS applies at once; «Свой DoH» first opens the fields and waits for «Применить».
    private func pickDNS(_ preset: String, role: DNSRole) {
        if preset == customPreset(role) {
            var config = upstream(role)
            config.preset = preset
            setDraft(role, config)
            return
        }
        setDraft(role, nil)
        guard upstream(role).preset != preset else { return }
        var next = vm.rules
        if role == .remote { next.dns.remote.preset = preset } else { next.dns.direct.preset = preset }
        commit(next, sections: [.sites], confirm: nil, text: L("DNS изменён"))
    }

    private func customDoHFields(_ label: String, role: DNSRole) -> some View {
        func field(_ placeholder: String, width: CGFloat, _ key: WritableKeyPath<DNSUpstreamConfig, String?>) -> some View {
            TextField(placeholder, text: Binding(
                get: { (draft(role) ?? upstream(role))[keyPath: key] ?? "" },
                set: { value in
                    var config = draft(role) ?? upstream(role)
                    config[keyPath: key] = value
                    setDraft(role, config)
                }
            ))
            .textFieldStyle(.plain)
            .font(.system(size: 13, design: .monospaced))
            .padding(.horizontal, 10)
            .frame(width: width, height: 30)
            .background(RoundedRectangle(cornerRadius: 9).fill(SakugaTheme.background))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(SakugaTheme.divider, lineWidth: 1.5))
        }
        let pending = draft(role)
        let ready = pending.map { config in
            IPRuleReachability.parseIPv4CIDR(config.server ?? "") != nil
                && !(config.serverName ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        } ?? false
        return VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(SakugaTheme.dim)
            HStack(spacing: 8) {
                field("1.1.1.1", width: 120, \.server)
                field("SNI", width: 170, \.serverName)
                field("/dns-query", width: 120, \.path)
                if pending != nil {
                    Button {
                        guard let config = draft(role) else { return }
                        var next = vm.rules
                        if role == .remote { next.dns.remote = config } else { next.dns.direct = config }
                        setDraft(role, nil)
                        commit(next, sections: [.sites], confirm: nil, text: L("DNS изменён"))
                    } label: {
                        Text(L("Применить"))
                            .font(.system(size: 13, weight: .heavy))
                            .foregroundStyle(SakugaTheme.background)
                            .padding(.horizontal, 12)
                            .frame(height: 30)
                            .background(Capsule().fill(SakugaTheme.ink))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!ready)
                    .opacity(ready ? 1 : 0.5)
                    .help(L("Нужны IPv4-адрес сервера и его имя (SNI)"))
                }
            }
        }
    }

    private var isValidNewIP: Bool {
        let trimmed = newIPText.trimmingCharacters(in: .whitespacesAndNewlines)
        return IPRuleReachability.parseIPv4CIDR(trimmed) != nil
            && !vm.rules.ipRules.contains { $0.cidr == trimmed }
    }

    private func addIPRule() {
        let trimmed = newIPText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidNewIP else { return }
        var next = vm.rules
        next.ipRules.append(IPRule(cidr: trimmed, action: newIPAction, enabled: true))
        newIPText = ""
        commit(next, sections: [.sites], confirm: nil, text: "\(trimmed) → \(newIPAction.displayName)")
    }

    private func ipRuleRow(_ rule: IPRule) -> some View {
        HStack(spacing: 12) {
            Text("IP")
                .font(.system(size: 9, weight: .black, design: .rounded))
                .foregroundStyle(SakugaTheme.ink)
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6).fill(SakugaTheme.surface2))
                .accessibilityHidden(true)
            HStack(spacing: 8) {
                Text(rule.cidr)
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundStyle(SakugaTheme.ink)
                    .lineLimit(1)
                if let reason = IPRuleReachability.ineffectiveReason(
                    cidr: rule.cidr,
                    action: rule.action.rawValue,
                    relayIPs: vm.status.relayIp.map { [$0] } ?? []
                ) {
                    VGStatusBadge(L("Не действует"), tone: .warning)
                        .help(Self.bypassExplanation(reason))
                }
                if !rule.enabled {
                    VGStatusBadge(L("На паузе"), tone: .warning)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            RuleModeSwitch(selection: rule.enabled ? rule.action : nil, subject: rule.cidr) { action in
                guard !(rule.enabled && rule.action == action) else { return }
                var next = vm.rules
                guard let index = next.ipRules.firstIndex(where: { $0.id == rule.id }) else { return }
                next.ipRules[index].action = action
                next.ipRules[index].enabled = true
                commit(next, sections: [.sites], confirm: nil, text: "\(rule.cidr) → \(action.displayName)")
            }
            Menu {
                Button(L("Удалить правило"), systemImage: "trash", role: .destructive) {
                    var next = vm.rules
                    next.ipRules.removeAll { $0.id == rule.id }
                    commit(next, sections: [.sites], confirm: nil, text: L("%@: правило удалено", rule.cidr))
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .heavy))
                    .foregroundStyle(SakugaTheme.dim)
                    .frame(width: 28, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(L("Действия с %@", rule.cidr))
        }
        .frame(minHeight: 42)
    }

    // MARK: - Applying

    private func commit(_ next: UserRules, sections: Set<RulesSection>, confirm id: String?, text: String) {
        let previous = vm.rules
        Task {
            guard await vm.commitRules(next, sections: sections) else { return }
            if let id {
                confirmedId = id
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    if confirmedId == id { confirmedId = nil }
                }
            }
            showUndo(UndoOffer(text: text, previous: previous, sections: sections))
        }
    }

    private func showUndo(_ offer: UndoOffer) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { undo = offer }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            withAnimation(.easeOut(duration: 0.2)) {
                if undo?.id == offer.id { undo = nil }
            }
        }
    }
}

// MARK: - Pieces

private struct Hairline: View {
    var body: some View {
        Rectangle().fill(SakugaTheme.divider).frame(height: 1)
    }
}

private extension View {
    /// The light list card used on this page: card fill and a thin border, no offset shadow.
    func lightCard() -> some View {
        background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(SakugaTheme.card))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(SakugaTheme.divider, lineWidth: 1.5))
    }
}

/// One field that both narrows the list and takes new sites. Each key kicks up a little dust where the
/// text ends and the box gives a little; focusing throws accent lines off the corner (off in calm mode).
private struct SiteFinderField: View {
    @Binding var text: String
    var focus: FocusState<Bool>.Binding
    let onSubmit: () -> Void

    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false
    @State private var rect: CGRect = .zero
    @State private var scale: CGFloat = 1

    private var calm: Bool { quietMode || reduceMotion }
    private static let font = NSFont.systemFont(ofSize: 14, weight: .semibold)

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SakugaTheme.dim)
                .frame(width: 16)
                .accessibilityHidden(true)
            TextField(L("Найти или добавить сайт — можно ссылку или несколько через запятую"), text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 14, weight: .semibold))
                .focused(focus)
                .onSubmit(onSubmit)
                .onExitCommand { text = "" }
                .accessibilityLabel(L("Найти или добавить сайт"))
            if !text.isEmpty {
                Button {
                    text = ""
                    focus.wrappedValue = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(SakugaTheme.dim)
                }
                .buttonStyle(.plain)
                .help(L("Очистить"))
                .accessibilityLabel(L("Очистить"))
            }
            Text("↵")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(SakugaTheme.dim)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(SakugaTheme.divider, lineWidth: 1))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(SakugaTheme.card))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(focus.wrappedValue ? SakugaTheme.accent : SakugaTheme.divider, lineWidth: 1.5)
        )
        .scaleEffect(scale)
        .sakugaStageFrame($rect)
        .onChange(of: text) { old, new in
            guard !calm, new.count > old.count else { return }
            let width = (new as NSString).size(withAttributes: [.font: Self.font]).width
            let x = Double(rect.minX) + 12 + 16 + 10 + min(Double(width), Double(rect.width) - 90)
            fx?.puff(x: x, y: Double(rect.midY) + 6, n: 2, size: 5, vx: Double.random(in: -10...10), vy: -22, life: 0.4)
            bounce(from: 0.985)
        }
        .onChange(of: focus.wrappedValue) { _, focused in
            guard focused, !calm else { return }
            fx?.lines(x: Double(rect.maxX) - 10, y: Double(rect.minY) - 2, n: 3, dir: -1.05, len: 16, spread: 10, life: 0.4)
            bounce(from: 1.02)
        }
    }

    private func bounce(from start: CGFloat) {
        scale = start
        withAnimation(.spring(response: 0.22, dampingFraction: 0.45)) { scale = 1 }
    }
}

/// A site rule: letter tile, the domain («и поддомены»: rules match subdomains), slim mode switch, ⋯ menu.
private struct SiteRuleRow: View {
    let rule: DomainRule
    let isConfirmed: Bool
    let onSelect: (RuleAction) -> Void
    let onTogglePause: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false
    @State private var word = false
    @State private var stageRect: CGRect = .zero
    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    private var calm: Bool { quietMode || reduceMotion }
    private var isZone: Bool { rule.domain.hasPrefix(".") }

    private static let tileColors: [Color] = [
        Color(red: 0.85, green: 0.47, blue: 0.34), Color(red: 0.31, green: 0.49, blue: 0.97),
        Color(red: 0.06, green: 0.64, blue: 0.50), Color(red: 0.49, green: 0.48, blue: 0.95),
        Color(red: 0.88, green: 0.63, blue: 0.19), Color(red: 0.16, green: 0.67, blue: 0.93),
        Color(red: 0.76, green: 0.09, blue: 0.36)
    ]

    private var tileColor: Color {
        let sum = rule.domain.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) % 1_000_003 }
        return Self.tileColors[sum % Self.tileColors.count]
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(String(rule.domain.drop(while: { $0 == "." }).prefix(1)).uppercased())
                .font(.system(size: 11, weight: .black, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6).fill(tileColor))
                .opacity(rule.enabled ? 1 : 0.5)
                .accessibilityHidden(true)

            HStack(spacing: 8) {
                Text(rule.domain)
                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(SakugaTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(isZone ? L("вся зона") : L("и поддомены"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(SakugaTheme.dim)
                    .lineLimit(1)
                if !rule.enabled {
                    VGStatusBadge(L("На паузе"), tone: .warning)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            RuleModeSwitch(selection: rule.enabled ? rule.action : nil, subject: rule.domain, onSelect: onSelect)
                .overlay(alignment: .top) {
                    if word {
                        Text("カチッ!")
                            .font(.system(size: 18, weight: .black, design: .rounded))
                            .foregroundStyle(SakugaTheme.accent)
                            .shadow(color: SakugaTheme.background, radius: 0, x: 1.5, y: 1.5)
                            .rotationEffect(.degrees(-8))
                            .fixedSize()
                            .offset(y: -22)
                            .transition(.scale(scale: 2).combined(with: .opacity))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }

            Menu {
                if !isZone, let url = URL(string: "https://\(rule.domain)") {
                    Button(L("Открыть сайт"), systemImage: "safari") { NSWorkspace.shared.open(url) }
                }
                Button(L("Скопировать адрес"), systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(rule.domain, forType: .string)
                }
                Button(rule.enabled ? L("Приостановить правило") : L("Включить правило"),
                       systemImage: rule.enabled ? "pause" : "play",
                       action: onTogglePause)
                Divider().overlay(SakugaTheme.divider)
                Button(L("Удалить правило"), systemImage: "trash", role: .destructive, action: onDelete)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .heavy))
                    .foregroundStyle(SakugaTheme.dim)
                    .frame(width: 28, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(L("Действия с %@", rule.domain))
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(hovering ? SakugaTheme.surface2.opacity(0.5) : Color.clear)
        .overlay(
            Rectangle()
                .strokeBorder(SakugaTheme.accent.opacity(isConfirmed && !calm ? 0.7 : 0), lineWidth: 2)
                .animation(.easeOut(duration: 0.5), value: isConfirmed)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .sakugaStageFrame($stageRect)
        .onChange(of: isConfirmed) { _, now in
            guard now, !calm else { return }
            withAnimation(.spring(response: 0.14, dampingFraction: 0.5)) { word = true }
            fx?.kira(x: Double(stageRect.maxX) - 60, y: Double(stageRect.minY) + 8, r: 10, life: 0.6)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                withAnimation(.easeOut(duration: 0.2)) { word = false }
            }
        }
    }
}

/// A preset as a pill switch: lit when on. The details live in the hover tooltip.
private struct PresetChip: View {
    let title: String
    let hint: String
    let isOn: Bool
    let action: () -> Void

    @State private var squash: CGFloat = 1
    @State private var rect: CGRect = .zero
    @State private var hovering = false
    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    var body: some View {
        Button {
            let calm = quietMode || reduceMotion
            if !calm {
                squash = 0.9
                withAnimation(.spring(response: 0.28, dampingFraction: 0.45)) { squash = 1 }
                if !isOn { fx?.kira(x: Double(rect.maxX) - 8, y: Double(rect.minY) + 2, r: 8, life: 0.45) }
            }
            action()
        } label: {
            HStack(spacing: 7) {
                ZStack {
                    Circle()
                        .strokeBorder(isOn ? SakugaTheme.primary : SakugaTheme.dim, lineWidth: 1.5)
                    if isOn {
                        Circle().fill(SakugaTheme.primary).padding(2.5)
                    }
                }
                .frame(width: 12, height: 12)
                .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 13, weight: isOn ? .bold : .semibold))
                    .foregroundStyle(isOn ? SakugaTheme.ink : SakugaTheme.dim)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(Capsule().fill(isOn ? SakugaTheme.primary.opacity(0.2) : (hovering ? SakugaTheme.surface2.opacity(0.6) : SakugaTheme.card)))
            .overlay(Capsule().strokeBorder(isOn ? SakugaTheme.primary : SakugaTheme.divider, lineWidth: 1.5))
            .contentShape(Capsule())
            .scaleEffect(x: 1 + (1 - squash) * 0.25, y: squash)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
        .sakugaStageFrame($rect)
        .help(hint)
        .animation(.easeOut(duration: 0.15), value: isOn)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? L("Включено") : L("Отключено"))
        .accessibilityHint(hint)
        .accessibilityAddTraits(.isToggle)
    }
}

/// Lays children out left to right and wraps to a new line when the row is full.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let rows = arrange(subviews, width: width)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        let used = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? used, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }

    private struct Row { var indices: [Int] = []; var y: CGFloat = 0; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if !current.indices.isEmpty && needed > width {
                rows.append(current)
                current = Row(y: current.y + current.height + lineSpacing)
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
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
