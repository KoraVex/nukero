import SwiftUI
import AppKit

public struct ServerConfigView: View {
    @Bindable var vm: VPNGuardViewModel

    @State private var showingAddSheet: Bool = false
    @State private var serverToDelete: ServerProfile? = nil
    @State private var showingDeleteConfirmation: Bool = false
    @State private var subscriptionToDelete: SubscriptionInfo? = nil
    @State private var showingDeleteSubConfirmation: Bool = false
    @State private var serverToReplace: ServerProfile? = nil
    @State private var serverToRename: ServerProfile? = nil

    public var body: some View {
        VStack(spacing: 0) {
            VGPageHeader(
                title: L("Серверы"),
                subtitle: L("Профили серверов VLESS, Trojan, VMess, Shadowsocks, WireGuard и AmneziaWG, Auto-Failover")
            ) {
                ViewThatFits(in: .horizontal) {
                    serverHeaderActions(iconOnly: false)
                        .fixedSize(horizontal: true, vertical: false)
                    serverHeaderActions(iconOnly: true)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: VGTokens.Spacing.sectionGap) {
                    // Auto-Failover Compact Card
                    autoFailoverSection

                    // Unified Server Profiles List
                    if vm.isLoadingServers && vm.servers.isEmpty {
                        VGCard(padding: VGTokens.Spacing.cardPadding) {
                            VGLoadingStateView(L("Загрузка профилей серверов…"))
                        }
                    } else if vm.servers.isEmpty {
                        VGCard(padding: VGTokens.Spacing.cardPadding) {
                            VGEmptyStateView(
                                icon: "server.rack",
                                title: L("Нет сохранённых серверов"),
                                message: L("Добавьте профиль: ссылку vless://, trojan://, vmess:// или ss://, ключ vpn:// или конфигурацию WireGuard / AmneziaWG (.conf)."),
                                actionTitle: L("Добавить сервер")
                            ) {
                                showingAddSheet = true
                            }
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 14) {
                            if !vm.subscriptions.isEmpty {
                                ForEach(vm.subscriptions) { sub in
                                    subscriptionGroupSection(sub)
                                }
                                let subIds = Set(vm.subscriptions.map(\.id))
                                let standalone = vm.servers.filter { srv in
                                    guard let sid = srv.subscriptionId else { return true }
                                    return !subIds.contains(sid)
                                }
                                if !standalone.isEmpty {
                                    VStack(alignment: .leading, spacing: 10) {
                                        VGSectionHeader(L("Отдельные серверы (%@)", "\(standalone.count)")) {
                                            if let active = standalone.first(where: { $0.isActive }) {
                                                VGStatusBadge(L("Активен: %@", "\(active.name)"), tone: .protected, showDot: true)
                                            }
                                        }
                                        LazyVStack(spacing: 10) {
                                            ForEach(standalone) { server in
                                                serverCard(server: server)
                                            }
                                        }
                                    }
                                }
                            } else {
                                VGSectionHeader(L("Серверы (%@)", "\(vm.servers.count)")) {
                                    if let active = vm.servers.first(where: { $0.isActive }) {
                                        VGStatusBadge(L("Активен: %@", "\(active.name)"), tone: .protected, showDot: true)
                                    }
                                }

                                LazyVStack(spacing: 10) {
                                    ForEach(vm.servers) { server in
                                        serverCard(server: server)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(VGTokens.Spacing.pagePadding)
            }
        }
        .sheet(isPresented: $showingAddSheet) {
            AddServerSheet(vm: vm)
        }
        .sheet(item: $serverToReplace) { server in
            ReplaceServerConfigSheet(vm: vm, server: server)
        }
        .sheet(item: $serverToRename) { server in
            RenameServerSheet(vm: vm, server: server)
        }
        .confirmationDialog(
            L("Удалить профиль сервера?"),
            isPresented: $showingDeleteConfirmation,
            presenting: serverToDelete
        ) { server in
            Button(L("Удалить «%@»", "\(server.name)"), role: .destructive) {
                Task { await vm.deleteServer(id: server.id) }
            }
            Button(L("Отмена"), role: .cancel) {}
        } message: { server in
            Text(L("Вы уверены, что хотите удалить сервер «%@» (%@:%@)?", "\(server.name)", "\(server.host)", "\(server.port)"))
        }
        .confirmationDialog(
            L("Удалить подписку?"),
            isPresented: $showingDeleteSubConfirmation,
            presenting: subscriptionToDelete
        ) { sub in
            Button(L("Удалить подписку «%@»", "\(sub.name)"), role: .destructive) {
                Task { _ = await vm.deleteSubscription(id: sub.id) }
            }
            Button(L("Отмена"), role: .cancel) {}
        } message: { sub in
            Text(L("Неактивные серверы этой подписки будут удалены. Активный сервер останется сохранённым."))
        }
    }

    // MARK: - Header Actions
    @ViewBuilder
    private func serverHeaderActions(iconOnly: Bool) -> some View {
        HStack(spacing: 8) {
            SakugaButton(L("Пинг"), systemImage: "speedometer", variant: .secondary, impact: .medium, iconOnly: iconOnly, isLoading: vm.isPingingServers) {
                Task { await vm.pingAllServers() }
            }
            .disabled(vm.isPingingServers || vm.servers.isEmpty)
            .help(L("Измерить реальную сквозную задержку до всех серверов"))

            SakugaButton(L("Обновить"), systemImage: "arrow.clockwise", variant: .secondary, impact: .medium, iconOnly: iconOnly, isLoading: vm.isLoadingServers) {
                Task {
                    await vm.loadServers()
                    await vm.refreshStatus(fast: false)
                }
            }
            .disabled(vm.isLoadingServers)
            .help(L("Обновить список серверов и статус"))

            SakugaButton(L("Добавить сервер"), systemImage: "plus", variant: .primary, impact: .medium, iconOnly: iconOnly) {
                showingAddSheet = true
            }
            .help(L("Добавить новый профиль сервера или подписку"))
        }
    }

    // MARK: - Subscription Group Section
    private func subscriptionGroupSection(_ sub: SubscriptionInfo) -> some View {
        let subServers = vm.servers.filter { $0.subscriptionId == sub.id }
        let isRefreshing = vm.refreshingSubscriptionId == sub.id
        return VStack(alignment: .leading, spacing: 10) {
            VGCard(padding: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(VGTokens.Typography.iconMedium)
                            .foregroundStyle(VGTokens.Colors.accentPrimary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(sub.name)
                                    .font(VGTokens.Typography.cardTitle)
                                    .foregroundStyle(VGTokens.Colors.textPrimary)
                                VGStatusBadge("\(subServers.count)", tone: .neutral)
                            }
                            Text(sub.urlHost)
                                .font(VGTokens.Typography.monoCaption)
                                .foregroundStyle(VGTokens.Colors.textSecondary)
                        }
                        Spacer()
                        SakugaButton(L("Обновить"), systemImage: "arrow.clockwise", variant: .secondary, impact: .light, compact: true, isLoading: isRefreshing) {
                            Task { _ = await vm.refreshSubscription(id: sub.id) }
                        }
                        .disabled(vm.refreshingSubscriptionId != nil)

                        SakugaButton(L("Удалить"), systemImage: "trash", variant: .secondary, impact: .light, compact: true) {
                            subscriptionToDelete = sub
                            showingDeleteSubConfirmation = true
                        }
                    }

                    if let ui = sub.userInfo {
                        subscriptionUsageBar(ui)
                    }
                }
            }

            LazyVStack(spacing: 10) {
                ForEach(subServers) { server in
                    serverCard(server: server)
                }
            }
        }
    }

    @ViewBuilder
    private func subscriptionUsageBar(_ ui: SubscriptionUserInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if let total = ui.total, total > 0 {
                    let used = ui.usedBytes
                    Text(L("Трафик: %@ / %@", ByteCountFormatter.string(fromByteCount: used, countStyle: .binary), ByteCountFormatter.string(fromByteCount: total, countStyle: .binary)))
                        .font(VGTokens.Typography.caption)
                        .monospacedDigit()
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
                Spacer()
                if let expire = ui.expire, expire > 0 {
                    let date = Date(timeIntervalSince1970: TimeInterval(expire))
                    Text(L("До %@", date.formatted(date: .abbreviated, time: .omitted)))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(date < Date() ? VGTokens.Colors.statusDanger : VGTokens.Colors.textSecondary)
                }
            }
            if let total = ui.total, total > 0 {
                let ratio = min(1.0, max(0.0, Double(ui.usedBytes) / Double(total)))
                ProgressView(value: ratio)
                    .tint(ratio > 0.9 ? VGTokens.Colors.statusWarning : VGTokens.Colors.accentPrimary)
            }
        }
    }

    // MARK: - Auto-Failover Section
    private var autoFailoverSection: some View {
        let isFailed = vm.tunnelHealthOk == false
        return VGCard(padding: 14) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                        .fill((isFailed ? VGTokens.Colors.statusDanger : VGTokens.Colors.statusProtected).opacity(0.14))
                        .frame(width: 34, height: 34)
                    Image(systemName: vm.isRunningFailover ? "arrow.triangle.2.circlepath" : "waveform.path.ecg")
                        .font(VGTokens.Typography.iconMedium)
                        .foregroundStyle(isFailed ? VGTokens.Colors.statusDanger : VGTokens.Colors.statusProtected)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(L("Автопереключение при обрыве (Auto-Failover)"))
                            .font(VGTokens.Typography.cardTitle)
                            .foregroundStyle(VGTokens.Colors.textPrimary)

                        if let ok = vm.tunnelHealthOk {
                            VGStatusBadge(
                                ok ? L("Туннель ОК · %@ мс", "\(vm.tunnelLatencyMs ?? 0)") : L("Туннель не отвечает"),
                                tone: ok ? .protected : .danger,
                                showDot: true
                            )
                        }
                    }

                    if let cooldown = vm.failoverCooldownUntil {
                        TimelineView(.periodic(from: .now, by: 1.0)) { context in
                            let remaining = cooldown.timeIntervalSince(context.date)
                            if remaining > 0 {
                                Text(L("Рабочих серверов нет, повтор через %@ с. Kill-Switch остаётся активным.", "\(Int(ceil(remaining)))"))
                                    .font(VGTokens.Typography.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(VGTokens.Colors.statusWarning)
                            } else {
                                failoverDetailText
                            }
                        }
                    } else {
                        failoverDetailText
                    }
                }

                Spacer()

                SakugaCompactToggle(
                    isOn: Binding(
                        get: { vm.autoFailoverEnabled },
                        set: { newValue in Task { await vm.setAutoFailover(newValue) } }
                    ),
                    label: L("Автопереключение при обрыве (Auto-Failover)")
                )
                .disabled(!vm.isFailoverAvailable || vm.isSavingFailoverSetting)
                .help(vm.isFailoverAvailable
                      ? L("Фоновая служба VPNGuard сама меняет мёртвый сервер — даже когда приложение закрыто")
                      : L("Обновите компоненты VPNGuard, чтобы включить фоновое автопереключение"))
            }
        }
    }

    /// One line on what background failover is doing, from the state vpnguard-netwatch publishes.
    private var failoverDetailText: some View {
        let (text, tone): (String, Color) = {
            guard let failover = vm.backendFailover else {
                return (L("Обновите компоненты VPNGuard: автопереключение теперь работает в фоновой службе"), VGTokens.Colors.textSecondary)
            }
            guard failover.enabled else {
                return (L("Выключено: Kill-Switch держит защиту, но мёртвый сервер не заменяется"), VGTokens.Colors.textSecondary)
            }
            switch failover.phase {
            case .repairing:
                return (L("Туннель не отвечает — перезапуск движка и обновление адреса в PF…"), VGTokens.Colors.statusWarning)
            case .switching:
                return (L("Переключение сервера…"), VGTokens.Colors.statusWarning)
            default:
                break
            }
            if failover.isOnFallback {
                return (L("Работает резервный сервер; вернёмся на основной, когда он снова ответит"), VGTokens.Colors.statusWarning)
            }
            if vm.servers.count < 2 {
                return (L("Добавьте второй сервер — пока возможен только ремонт текущего"), VGTokens.Colors.textSecondary)
            }
            return (L("Работает в фоне, даже без входа в систему: ≈15 с без ответа — ремонт, затем другой сервер (сначала другой протокол) и возврат на основной"),
                    VGTokens.Colors.textSecondary)
        }()
        return Text(text)
            .font(VGTokens.Typography.caption)
            .foregroundStyle(tone)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Unified Server Card
    private func serverCard(server: ServerProfile) -> some View {
        let iconTint = server.isActive ? VGTokens.Colors.statusProtected : VGTokens.Colors.accentPrimary
        return VGCard(
            padding: VGTokens.Spacing.cardPadding,
            accentBorder: server.isActive ? VGTokens.Colors.statusProtected.opacity(0.4) : nil
        ) {
            VStack(alignment: .leading, spacing: VGTokens.Spacing.gridGap) {
                HStack(alignment: .center, spacing: VGTokens.Spacing.gridGap) {
                    ZStack {
                        RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                            .fill(iconTint.opacity(VGComponentTokens.Badge.fillOpacity))
                            .frame(width: 36, height: 36)
                        if let code = serverCountryCode(for: server) {
                            Text(code)
                                .font(VGTokens.Typography.monoCaption.weight(.bold))
                                .foregroundStyle(iconTint)
                        } else {
                            Image(systemName: server.isActive ? "checkmark.shield.fill" : "server.rack")
                                .font(VGTokens.Typography.cardTitle)
                                .foregroundStyle(iconTint)
                        }
                    }
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: VGPrimitives.Space.s2) {
                        Text(server.name)
                            .font(VGTokens.Typography.cardTitle)
                            .foregroundStyle(VGTokens.Colors.textPrimary)
                            .lineLimit(1)

                        Text("\(server.host):\(server.port)")
                            .font(VGTokens.Typography.monoCaption.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                    }

                    Spacer(minLength: VGTokens.Spacing.gridGap)

                    if server.allowInsecure {
                        VGStatusBadge("allowInsecure", tone: .warning)
                            .help(L("Проверка TLS-сертификата сервера отключена (allowInsecure=true) — уязвимо к MITM"))
                    }

                    if let ping = vm.serverLatencies[server.id] {
                        latencyBadge(for: ping)
                    }

                    if server.isActive {
                        VGStatusBadge(L("Активен"), tone: .protected, showDot: true)
                    } else {
                        HStack(spacing: VGTokens.Spacing.inlineGap) {
                            SakugaButton(
                                L("Подключить"),
                                systemImage: "bolt.fill",
                                variant: .primary,
                                impact: .medium,
                                isLoading: vm.activatingServerId == server.id
                            ) {
                                Task { await vm.activateServer(id: server.id) }
                            }
                            .disabled(vm.activatingServerId != nil)

                            Button {
                                serverToDelete = server
                                showingDeleteConfirmation = true
                            } label: {
                                Image(systemName: "trash")
                                    .font(VGTokens.Typography.body)
                            }
                            .buttonStyle(VGIconButtonStyle(isDestructive: true))
                            .help(L("Удалить профиль сервера"))
                            .accessibilityLabel(L("Удалить сервер %@", "\(server.name)"))
                        }
                    }
                }

                Divider().opacity(0.45)

                Text(serverMetadataLine(for: server))
                    .font(VGTokens.Typography.monoCaption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .contextMenu {
            if !server.isActive {
                Button {
                    Task { await vm.activateServer(id: server.id) }
                } label: {
                    Label(L("Подключить"), systemImage: "bolt.fill")
                }
            }

            Button {
                serverToRename = server
            } label: {
                Label(L("Переименовать…"), systemImage: "pencil")
            }
            .disabled(vm.isUpdatingServer)

            Button {
                serverToReplace = server
            } label: {
                Label(L("Заменить конфигурацию…"), systemImage: "arrow.triangle.2.circlepath.doc.on.clipboard")
            }
            .disabled(vm.isUpdatingServer || vm.activatingServerId != nil)

            let candidates = vm.relayCandidates(for: server)
            if !server.isAmneziaWG && (!candidates.isEmpty || server.relayServerId != nil) {
                Menu {
                    Button {
                        Task { _ = await vm.setServerRelay(id: server.id, relayServerId: nil) }
                    } label: {
                        if server.relayServerId == nil {
                            Label(L("Напрямую (без релея)"), systemImage: "checkmark")
                        } else {
                            Text(L("Напрямую (без релея)"))
                        }
                    }

                    if !candidates.isEmpty {
                        Divider()
                        ForEach(candidates) { candidate in
                            Button {
                                Task { _ = await vm.setServerRelay(id: server.id, relayServerId: candidate.id) }
                            } label: {
                                if server.relayServerId == candidate.id {
                                    Label(candidate.name, systemImage: "checkmark")
                                } else {
                                    Text(candidate.name)
                                }
                            }
                        }
                    }
                } label: {
                    Label(L("Входной релей"), systemImage: "arrow.triangle.branch")
                }
                .disabled(vm.isUpdatingServer || vm.activatingServerId != nil)
            }

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("\(server.host):\(server.port)", forType: .string)
                vm.showToast(L("Адрес сервера скопирован"), isError: false)
            } label: {
                Label(L("Копировать адрес"), systemImage: "doc.on.doc")
            }

            if !server.isActive {
                Divider()
                Button(role: .destructive) {
                    serverToDelete = server
                    showingDeleteConfirmation = true
                } label: {
                    Label(L("Удалить профиль"), systemImage: "trash")
                }
            }
        }
    }

    @ViewBuilder
    private func latencyBadge(for ping: ServerPingResult) -> some View {
        if ping.reachable, let ms = ping.latencyMs {
            // Thresholds calibrated for end-to-end HTTPS URL-test (TCP + tunnel + TLS + HTTP 204)
            let tone: VGStatusBadge.Tone = ms < 500 ? .protected : (ms < 1000 ? .warning : .danger)
            VGStatusBadge(L("%@ мс", "\(ms)"), tone: tone)
        } else {
            VGStatusBadge(L("Недоступен"), tone: .danger)
        }
    }

    private func serverMetadataLine(for server: ServerProfile) -> String {
        var parts = [server.protocolDisplay]
        if server.isAmneziaWG {
            return parts.joined()
        }
        if let relayName = server.relayServerName, !relayName.isEmpty {
            parts.append(L("Через: %@", relayName))
        }
        if let flow = server.flow, !flow.isEmpty {
            parts.append(VGFormatters.formatProtocol(flow))
        }
        if let sni = server.sni, !sni.isEmpty {
            parts.append("SNI: \(sni)")
        }
        if server.allowInsecure {
            parts.append(L("TLS без проверки (allowInsecure)"))
        }
        return parts.joined(separator: " · ")
    }

    private func serverCountryCode(for server: ServerProfile) -> String? {
        let text = server.name.lowercased()
        if text.contains("индия") || text.contains("india") { return "IN" }
        if text.contains("россия") || text.contains("russia") { return "RU" }
        if text.contains("германия") || text.contains("germany") { return "DE" }
        if text.contains("сша") || text.contains("usa") || text.contains("united states") { return "US" }
        return nil
    }
}

// MARK: - Add Server Sheet (any format + advanced Xray JSON)
private struct AddServerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: VPNGuardViewModel

    enum ImportMode: String, CaseIterable, Identifiable {
        case profile = "Профиль"
        case json = "JSON Xray"

        var id: String { rawValue }

        /// Display name in the chosen language (the raw value is the stable Russian key).
        var title: String { L(rawValue) }
    }

    @State private var mode: ImportMode = .profile
    @State private var profileInput: String = ""
    @State private var profileName: String = ""
    @State private var isImporting: Bool = false
    @State private var serverJsonText: String = ""
    @State private var showingRawJsonConfirmation: Bool = false

    /// Empty means «use the name the format carries» (or the backend's default for a bare .conf).
    private var trimmedName: String {
        profileName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isNameValid: Bool {
        trimmedName.isEmpty || ServerProfile.normalizedName(trimmedName) != nil
    }

    private var canImport: Bool {
        ServerImportFormat.isSubmittable(profileInput) && isNameValid
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Добавить сервер"))
                        .font(VGTokens.Typography.sheetTitle)
                    Text(L("Ссылка VLESS, ключ Amnezia или конфигурация AmneziaWG"))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }

                Spacer()

                SakugaTabs(
                    items: ImportMode.allCases.map { SakugaTabItem(id: $0, title: $0.title) },
                    selection: $mode,
                    compact: true
                )
                .fixedSize()
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().opacity(0.6)

            Group {
                if mode == .profile {
                    VStack(alignment: .leading, spacing: 14) {
                        ServerConfigInputField(text: $profileInput, onFileLoaded: suggestName(fromFile:))
                        ServerImportPreview(text: profileInput)
                        ServerNameField(name: $profileName, placeholder: L("Название (необязательно)"))
                    }
                } else {
                    jsonContent
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().opacity(0.6)

            HStack {
                SakugaButton(L("Закрыть"), variant: .secondary, impact: .light, compact: true) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if mode == .profile {
                    if ServerImportFormat.detect(profileInput) == .subscription {
                        SakugaButton(
                            L("Добавить подписку"),
                            variant: .primary,
                            impact: .high,
                            compact: true,
                            isLoading: isImporting
                        ) {
                            importAction(activateImmediately: false)
                        }
                        .disabled(!canImport || isImporting)
                    } else {
                        SakugaButton(L("Добавить"), variant: .secondary, impact: .medium, compact: true) {
                            importAction(activateImmediately: false)
                        }
                        .disabled(!canImport || isImporting)

                        SakugaButton(
                            L("Добавить и подключить"),
                            variant: .primary,
                            impact: .high,
                            compact: true,
                            isLoading: isImporting
                        ) {
                            importAction(activateImmediately: true)
                        }
                        .disabled(!canImport || isImporting)
                    }
                } else {
                    SakugaButton(
                        L("Проверить и применить"),
                        variant: .primary,
                        impact: .high,
                        compact: true,
                        isLoading: vm.isUpdatingServer
                    ) {
                        showingRawJsonConfirmation = true
                    }
                    .disabled(serverJsonText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || vm.isUpdatingServer)
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 560)
        .background(SakugaTheme.background)
        .confirmationDialog(
            L("Применить новую конфигурацию сервера?"),
            isPresented: $showingRawJsonConfirmation,
            titleVisibility: .visible
        ) {
            Button(L("Проверить и обновить")) {
                Task {
                    let success = await vm.updateServerConfig(jsonText: serverJsonText)
                    if success {
                        serverJsonText = ""
                        dismiss()
                    }
                }
            }
            Button(L("Отмена"), role: .cancel) {}
        } message: {
            Text(L("Конфиг будет протестирован через Xray test. В случае успеха демоны Xray и sing-box будут безопасно перезапущены."))
        }
    }

    private var jsonContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Вставьте JSON-конфиг Xray-core. Прямые маршруты (freedom/direct) будут удалены автоматически."))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)

            TextEditor(text: $serverJsonText)
                .font(VGTokens.Typography.monoCaption)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: 180)
                .background(SakugaTheme.surface2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                        .strokeBorder(SakugaTheme.ink, lineWidth: VGComponentTokens.Card.borderWidth)
                )
        }
    }

    /// An AmneziaWG .conf carries no name of its own, so its file name is the best default.
    /// Other formats keep their built-in name unless the user types one.
    private func suggestName(fromFile url: URL) {
        guard trimmedName.isEmpty, ServerImportFormat.detect(profileInput) == .amneziaWGConf else { return }
        profileName = ServerProfile.normalizedName(url.deletingPathExtension().lastPathComponent) ?? ""
    }

    private func importAction(activateImmediately: Bool) {
        guard canImport else { return }
        isImporting = true
        let text = profileInput
        let name = trimmedName.isEmpty ? nil : trimmedName
        let isSub = ServerImportFormat.detect(text) == .subscription
        Task {
            let success: Bool
            if isSub {
                success = await vm.importSubscription(url: text, name: name)
            } else {
                success = await vm.importServer(text: text, name: name, activateImmediately: activateImmediately)
            }
            isImporting = false
            if success {
                profileInput = ""
                profileName = ""
                dismiss()
            }
        }
    }
}

// MARK: - Replace Server Config Sheet
/// Replaces one profile's config in place (any format), keeping its id and name.
/// AmneziaWG profiles are edited only this way: there is no Xray JSON to show for them.
private struct ReplaceServerConfigSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: VPNGuardViewModel
    let server: ServerProfile

    @State private var input: String = ""

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Заменить конфигурацию"))
                    .font(VGTokens.Typography.sheetTitle)
                Text("«\(server.name)» · \(server.protocolDisplay)")
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 14) {
                ServerConfigInputField(text: $input, placeholder: L("Новая ссылка, ключ vpn:// или содержимое .conf"))
                ServerImportPreview(text: input)
                if server.isActive {
                    Text(L("Сервер активен: новая конфигурация будет проверена и применена сразу, при ошибке вернётся прежняя."))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().opacity(0.6)

            HStack {
                SakugaButton(L("Отмена"), variant: .secondary, impact: .light, compact: true) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                SakugaButton(
                    L("Заменить"),
                    variant: .primary,
                    impact: .high,
                    compact: true,
                    isLoading: vm.isUpdatingServer
                ) {
                    let text = input
                    Task {
                        if await vm.replaceServerConfig(id: server.id, text: text) {
                            input = ""
                            dismiss()
                        }
                    }
                }
                .disabled(!ServerImportFormat.isSubmittable(input) || vm.isUpdatingServer)
            }
            .padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 560)
        .background(SakugaTheme.background)
    }
}

// MARK: - Server Name
/// Name input shared by «Добавить сервер» and «Переименовать»; mirrors the backend's rules.
private struct ServerNameField: View {
    @Binding var name: String
    var placeholder: String

    private var isInvalid: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && ServerProfile.normalizedName(trimmed) == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField(placeholder, text: $name)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(L("Название сервера"))
            if isInvalid {
                Text(VPNGuardService.invalidNameMessage)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.statusDanger)
            }
        }
    }
}

// MARK: - Rename Server Sheet
/// Renames one profile. The tunnel is not touched: the name is in no daemon config.
private struct RenameServerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: VPNGuardViewModel
    let server: ServerProfile

    @State private var name: String

    init(vm: VPNGuardViewModel, server: ServerProfile) {
        self.vm = vm
        self.server = server
        _name = State(initialValue: server.name)
    }

    private var newName: String? {
        ServerProfile.normalizedName(name)
    }

    private var canSave: Bool {
        guard !vm.isUpdatingServer, let newName else { return false }
        return newName != server.name
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Переименовать сервер"))
                    .font(VGTokens.Typography.sheetTitle)
                Text("\(server.host):\(server.port) · \(server.protocolDisplay)")
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 10) {
                ServerNameField(name: $name, placeholder: L("Название"))
                    .onSubmit(save)
                Text(L("Флаг в начале названия (например, 🇩🇪) показывается в списке серверов и в меню."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().opacity(0.6)

            HStack {
                SakugaButton(L("Отмена"), variant: .secondary, impact: .light, compact: true) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                SakugaButton(
                    L("Сохранить"),
                    variant: .primary,
                    impact: .medium,
                    compact: true,
                    isLoading: vm.isUpdatingServer,
                    action: save
                )
                .disabled(!canSave)
            }
            .padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 440)
        .background(SakugaTheme.background)
    }

    private func save() {
        guard canSave, let newName else { return }
        Task {
            if await vm.renameServer(id: server.id, name: newName) {
                dismiss()
            }
        }
    }
}
