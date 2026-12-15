import SwiftUI
import AppKit
import VPNGuardSchema

public struct ServerConfigView: View {
    @Bindable var vm: VPNGuardViewModel

    @State private var showingAddSheet: Bool = false
    @State private var addSheetInitialInput: String = ""
    @State private var pendingHttpProxyURL: String? = nil
    @State private var showingHttpProxyWarning: Bool = false
    @State private var searchQuery: String = ""
    @State private var serverToDelete: ServerProfile? = nil
    @State private var showingDeleteConfirmation: Bool = false
    @State private var subscriptionToDelete: SubscriptionInfo? = nil
    @State private var showingDeleteSubConfirmation: Bool = false
    @State private var serverToReplace: ServerProfile? = nil
    @State private var serverToRename: ServerProfile? = nil
    @State private var exportedServer: VPNGuardService.ExportedServer? = nil
    @State private var isExportingServer: Bool = false
    @State private var showingBackupSheet: Bool = false
    @State private var serverForAntiDPI: ServerProfile? = nil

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

                    if vm.status.needsReconnect == true, let active = vm.activeServer {
                        VGCard(padding: 12, accentBorder: VGTokens.Colors.statusWarning.opacity(0.6)) {
                            HStack(spacing: 10) {
                                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                                    .font(VGTokens.Typography.iconMedium)
                                    .foregroundStyle(VGTokens.Colors.statusWarning)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L("Параметры активного сервера обновились в подписке"))
                                        .font(VGTokens.Typography.cardTitle)
                                    Text(L("Текущая сессия не прервана. Переподключитесь, чтобы применить новые параметры."))
                                        .font(VGTokens.Typography.caption)
                                        .foregroundStyle(VGTokens.Colors.textSecondary)
                                }
                                Spacer()
                                SakugaButton(L("Переподключить"), systemImage: "bolt.fill", variant: .primary, impact: .medium, compact: true) {
                                    Task { _ = await vm.activateServer(id: active.id) }
                                }
                                .disabled(vm.activatingServerId != nil)
                            }
                        }
                    }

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
                            serverToolbar

                            let subNames = Dictionary(uniqueKeysWithValues: vm.subscriptions.map { ($0.id, $0.name) })
                            let matching = ServerListSorting.filter(vm.servers, query: searchQuery, subscriptionNames: subNames)

                            if matching.isEmpty {
                                VGCard(padding: VGTokens.Spacing.cardPadding) {
                                    VGEmptyStateView(
                                        icon: "magnifyingglass",
                                        title: L("Ничего не найдено"),
                                        message: L("По запросу «%@» нет подходящих серверов.", searchQuery),
                                        actionTitle: L("Сбросить поиск")
                                    ) {
                                        searchQuery = ""
                                    }
                                }
                            } else if !vm.subscriptions.isEmpty {
                                ForEach(vm.subscriptions) { sub in
                                    let subServers = ServerListSorting.sort(
                                        matching.filter { $0.subscriptionId == sub.id },
                                        mode: vm.sortMode,
                                        latencies: vm.serverLatencies
                                    )
                                    if !subServers.isEmpty || searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        subscriptionGroupSection(sub, servers: subServers)
                                    }
                                }
                                let subIds = Set(vm.subscriptions.map(\.id))
                                let standalone = ServerListSorting.sort(
                                    matching.filter { srv in
                                        guard let sid = srv.subscriptionId else { return true }
                                        return !subIds.contains(sid)
                                    },
                                    mode: vm.sortMode,
                                    latencies: vm.serverLatencies
                                )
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
                                let sortedAll = ServerListSorting.sort(
                                    matching,
                                    mode: vm.sortMode,
                                    latencies: vm.serverLatencies
                                )
                                VGSectionHeader(L("Серверы (%@)", "\(sortedAll.count)")) {
                                    if let active = sortedAll.first(where: { $0.isActive }) {
                                        VGStatusBadge(L("Активен: %@", "\(active.name)"), tone: .protected, showDot: true)
                                    }
                                }

                                LazyVStack(spacing: 10) {
                                    ForEach(sortedAll) { server in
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
        .sheet(isPresented: $showingAddSheet, onDismiss: { addSheetInitialInput = "" }) {
            AddServerSheet(vm: vm, initialInput: addSheetInitialInput)
        }
        .confirmationDialog(
            L("Добавить HTTP-прокси без шифрования?"),
            isPresented: $showingHttpProxyWarning,
            titleVisibility: .visible
        ) {
            Button(L("Добавить HTTP-прокси")) {
                if let url = pendingHttpProxyURL {
                    pendingHttpProxyURL = nil
                    Task { _ = await vm.importServer(text: url, activateImmediately: false) }
                }
            }
            Button(L("Отмена"), role: .cancel) {
                pendingHttpProxyURL = nil
            }
        } message: {
            Text(L("Трафик до HTTP-прокси не шифруется и не поддерживает UDP. Используйте его как exit-узел за VLESS/Trojan (2-hop)."))
        }
        .sheet(item: $serverToReplace) { server in
            ReplaceServerConfigSheet(vm: vm, server: server)
        }
        .sheet(item: $serverToRename) { server in
            RenameServerSheet(vm: vm, server: server)
        }
        .sheet(item: $exportedServer) { exported in
            ServerExportSheet(exported: exported)
        }
        .sheet(isPresented: $showingBackupSheet) {
            BackupSheet(vm: vm)
        }
        .sheet(item: $serverForAntiDPI) { server in
            AntiDPISheet(vm: vm, server: server)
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

            SakugaButton(L("Из буфера"), systemImage: "doc.on.clipboard", variant: .secondary, impact: .medium, iconOnly: iconOnly) {
                handleClipboardImport()
            }
            .help(L("Импортировать сервер или подписку из буфера обмена"))

            SakugaButton(L("Резервная копия"), systemImage: "archivebox", variant: .secondary, impact: .medium, iconOnly: iconOnly) {
                showingBackupSheet = true
            }
            .help(L("Зашифрованная резервная копия серверов, подписок и правил"))

            SakugaButton(L("Добавить сервер"), systemImage: "plus", variant: .primary, impact: .medium, iconOnly: iconOnly) {
                addSheetInitialInput = ""
                showingAddSheet = true
            }
            .help(L("Добавить новый профиль сервера или подписку"))
        }
    }

    private func handleClipboardImport() {
        let raw = NSPasteboard.general.string(forType: .string) ?? ""
        switch ClipboardImportClassifier.classify(raw) {
        case .server(let text):
            Task { _ = await vm.importServer(text: text, activateImmediately: false) }
        case .subscription(let url):
            Task { _ = await vm.importSubscription(url: url) }
        case .httpProxyWithWarning(let url):
            pendingHttpProxyURL = url
            showingHttpProxyWarning = true
        case .ambiguous(let text):
            addSheetInitialInput = text
            showingAddSheet = true
        }
    }

    private var serverToolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                TextField(L("Поиск серверов…"), text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(VGTokens.Typography.body)
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                    .fill(VGTokens.Colors.surfaceLevel2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                    .strokeBorder(VGTokens.Colors.borderSubtle, lineWidth: 1)
            )

            Picker(L("Сортировка"), selection: Binding(
                get: { vm.sortMode },
                set: { vm.sortMode = $0 }
            )) {
                Text(L("Вручную")).tag(ServerSortMode.manual)
                Text(L("По пингу")).tag(ServerSortMode.latencyAsc)
                Text(L("По имени")).tag(ServerSortMode.nameAsc)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 130)

            if vm.isSelectingFastest {
                SakugaButton(L("Отмена"), systemImage: "xmark", variant: .secondary, impact: .light, compact: true) {
                    vm.cancelSelectFastest()
                }
            } else {
                SakugaButton(L("Самый быстрый"), systemImage: "bolt.horizontal.fill", variant: .secondary, impact: .medium, compact: true) {
                    vm.selectFastestServer()
                }
                .disabled(vm.servers.count < 2 || vm.activatingServerId != nil)
                .help(L("Найти сервер с минимальной задержкой и подключиться к нему"))
            }
        }
    }

    // MARK: - Subscription Group Section
    private func subscriptionGroupSection(_ sub: SubscriptionInfo, servers subServers: [ServerProfile]) -> some View {
        let isRefreshing = vm.refreshingSubscriptionId == sub.id
        let isSearching = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isCollapsed = !isSearching && vm.collapsedSubscriptionIds.contains(sub.id)
        let hasActive = subServers.contains(where: \.isActive)
        return VStack(alignment: .leading, spacing: 10) {
            VGCard(padding: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Button {
                            vm.toggleSubscriptionCollapsed(sub.id)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                                    .font(VGTokens.Typography.captionStrong)
                                    .foregroundStyle(VGTokens.Colors.textSecondary)
                                    .frame(width: 12)
                                Image(systemName: "antenna.radiowaves.left.and.right")
                                    .font(VGTokens.Typography.iconMedium)
                                    .foregroundStyle(VGTokens.Colors.accentPrimary)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(sub.name)
                                            .font(VGTokens.Typography.cardTitle)
                                            .foregroundStyle(VGTokens.Colors.textPrimary)
                                        VGStatusBadge("\(subServers.count)", tone: hasActive ? .protected : .neutral, showDot: hasActive)
                                    }
                                    Text(sub.urlHost)
                                        .font(VGTokens.Typography.monoCaption)
                                        .foregroundStyle(VGTokens.Colors.textSecondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Spacer()
                        SakugaButton(L("Обновить"), systemImage: "arrow.clockwise", variant: .secondary, impact: .light, compact: true, isLoading: isRefreshing) {
                            Task { _ = await vm.refreshSubscription(id: sub.id) }
                        }
                        .disabled(vm.refreshingSubscriptionId != nil)

                        Menu {
                            Picker(L("User-Agent подписки"), selection: Binding(
                                get: { storedUserAgent(of: sub) },
                                set: { choice in
                                    // Changing it reloads the list at once; a failure keeps the old list and choice.
                                    Task { _ = await vm.refreshSubscription(id: sub.id, userAgent: choice) }
                                }
                            )) {
                                ForEach(SubscriptionUserAgent.allCases, id: \.self) { option in
                                    Text(option.title).tag(option)
                                }
                            }
                            .pickerStyle(.inline)
                            Text(L("Если подписка не загружается или пришла страница вместо серверов, попробуйте другой User-Agent."))
                        } label: {
                            Image(systemName: "person.crop.rectangle")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help(L("User-Agent подписки"))
                        .disabled(vm.refreshingSubscriptionId != nil)

                        SakugaButton(L("Удалить"), systemImage: "trash", variant: .secondary, impact: .light, compact: true) {
                            subscriptionToDelete = sub
                            showingDeleteSubConfirmation = true
                        }
                    }

                    if let ui = sub.userInfo {
                        subscriptionUsageBar(ui)
                    }

                    subscriptionAlertBanner(sub)

                    if let announce = sub.announce, !announce.isEmpty {
                        Text(announce)
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .padding(.top, 2)
                    }

                    if sub.webPageUrl != nil || sub.supportUrl != nil || sub.sendHwid || SubscriptionUserAgentBadge.title(forStored: sub.userAgent) != nil {
                        HStack(spacing: 10) {
                            if let uaTitle = SubscriptionUserAgentBadge.title(forStored: sub.userAgent) {
                                VGStatusBadge("UA: \(uaTitle)", tone: .neutral)
                            }
                            if sub.sendHwid {
                                VGStatusBadge("HWID", tone: .neutral)
                            }
                            if let web = sub.webPageUrl, let url = safeHTTPSURL(web) {
                                Button(L("Личный кабинет")) {
                                    NSWorkspace.shared.open(url)
                                }
                                .buttonStyle(.link)
                                .font(VGTokens.Typography.caption)
                            }
                            if let support = sub.supportUrl, let url = safeHTTPSURL(support) {
                                Button(L("Поддержка")) {
                                    NSWorkspace.shared.open(url)
                                }
                                .buttonStyle(.link)
                                .font(VGTokens.Typography.caption)
                            }
                        }
                    }
                }
            }

            if !isCollapsed {
                LazyVStack(spacing: 10) {
                    ForEach(subServers) { server in
                        serverCard(server: server)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func subscriptionAlertBanner(_ sub: SubscriptionInfo) -> some View {
        let state = SubscriptionAlertEvaluator.evaluate(sub.userInfo, now: Date())
        if !state.isEmpty {
            let tint = state.isCritical ? VGTokens.Colors.statusDanger : VGTokens.Colors.statusWarning
            let providerURL = (sub.webPageUrl.flatMap(safeHTTPSURL)) ?? (sub.supportUrl.flatMap(safeHTTPSURL))
            HStack(spacing: 8) {
                Image(systemName: state.isCritical ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(SubscriptionAlertText.message(for: state).joined(separator: " · "))
                    .font(VGTokens.Typography.captionStrong)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if let providerURL {
                    Button(L("Открыть страницу провайдера")) {
                        NSWorkspace.shared.open(providerURL)
                    }
                    .buttonStyle(.link)
                    .font(VGTokens.Typography.caption)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(tint.opacity(0.5), lineWidth: 1))
            .accessibilityElement(children: .combine)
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
            VStack(alignment: .leading, spacing: 12) {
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

                if vm.autoFailoverEnabled && (vm.isFailbackSettingAvailable || vm.preferredServerWhileOnFallback != nil) {
                    failbackRow
                }
            }
        }
    }

    /// Automatic return to the preferred server, and a manual return while a fallback runs.
    private var failbackRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Rectangle()
                .fill(VGTokens.Colors.divider)
                .frame(height: 1)

            if vm.isFailbackSettingAvailable {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Автовозврат на основной сервер"))
                            .font(VGTokens.Typography.body)
                            .foregroundStyle(VGTokens.Colors.textPrimary)
                        Text(vm.autoFailbackEnabled
                             ? L("Не раньше чем через 15 минут стабильной работы резервного сервера и после трёх успешных проверок основного")
                             : L("Резервный сервер остаётся, пока вы не вернётесь вручную — без лишних обрывов соединений"))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    SakugaCompactToggle(
                        isOn: Binding(
                            get: { vm.autoFailbackEnabled },
                            set: { newValue in Task { await vm.setAutoFailback(newValue) } }
                        ),
                        label: L("Автовозврат на основной сервер")
                    )
                    .disabled(vm.isSavingFailoverSetting)
                    .help(L("Каждое переключение обрывает текущие соединения. Выключите, если сеть нестабильна (например, раздача с телефона)"))
                }
            }

            if let preferred = vm.preferredServerWhileOnFallback {
                HStack(spacing: 10) {
                    Text(L("Основной сервер: %@", preferred.name))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer()
                    SakugaButton(L("Вернуться сейчас"), systemImage: "arrow.uturn.backward", variant: .secondary,
                                 impact: .light, compact: true) {
                        Task { await vm.returnToPreferredServer() }
                    }
                    .disabled(vm.activatingServerId != nil || vm.isRunningFailover)
                }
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
                return (failover.failback == false
                        ? L("Работает резервный сервер; на основной вернётесь вручную")
                        : L("Работает резервный сервер; вернёмся на основной, когда он стабильно ответит"),
                        VGTokens.Colors.statusWarning)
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

                    if server.orphaned {
                        VGStatusBadge(L("Нет в подписке"), tone: .warning)
                            .help(L("Сервер пропал из подписки, но оставлен, потому что он активен или служит входным релеем. Если он вернётся в подписку, отметка снимется; если перестанет использоваться, следующее обновление его удалит."))
                    }

                    if server.isUnencryptedProxy {
                        VGStatusBadge(L("Без шифрования"), tone: .warning)
                            .help(
                                server.protocol.lowercased() == "http"
                                    ? L("Трафик до HTTP-прокси не шифруется и не поддерживает UDP. Безопасно как exit-узел за VLESS/Trojan (2-hop).")
                                    : L("Трафик до SOCKS5-прокси не шифруется. Безопасно как exit-узел за VLESS/Trojan (2-hop).")
                            )
                    }

                    if let anti = server.antiDpi, anti.tlsFragment != nil || anti.udpNoise != nil {
                        VGStatusBadge("DPI", tone: .accent)
                            .help(anti.tlsFragment != nil
                                ? L("Включена фрагментация TLS ClientHello")
                                : L("Включены UDP-шумовые пакеты"))
                    }

                    if server.vlessEncryption {
                        VGStatusBadge("PQ", tone: .accent)
                            .help(L("Включено постквантовое шифрование VLESS (encryption)"))
                    }

                    if server.tlsPinned {
                        VGStatusBadge(L("Пин TLS"), tone: .neutral)
                            .help(L("Сертификат сервера закреплён по SHA-256: подключение возможно только к серверу с этим сертификатом"))
                    } else if server.tlsInsecureIgnored {
                        VGStatusBadge("insecure", tone: .warning)
                            .help(L("Ссылка просила отключить проверку TLS-сертификата. Xray 26 так больше не умеет, поэтому сертификат проверяется. Если у сервера самоподписанный сертификат, подключиться не получится — попросите у провайдера ссылку с пином (pcs=…)."))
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

            Button {
                guard !isExportingServer else { return }
                isExportingServer = true
                Task {
                    let res = await vm.exportServer(id: server.id)
                    isExportingServer = false
                    if let res {
                        exportedServer = res
                    }
                }
            } label: {
                Label(L("Экспортировать / QR…"), systemImage: "qrcode")
            }
            .disabled(isExportingServer)

            if let anti = server.antiDpi, anti.applicability != .none {
                Button {
                    serverForAntiDPI = server
                } label: {
                    Label(L("Защита от DPI…"), systemImage: "shield.lefthalf.filled")
                }
                .disabled(vm.isUpdatingServer || vm.activatingServerId != nil)
            }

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
        if server.tlsPinned {
            parts.append(L("Пин TLS"))
        } else if server.tlsInsecureIgnored {
            parts.append(L("insecure игнорируется: сертификат проверяется"))
        }
        return parts.joined(separator: " · ")
    }

    private func storedUserAgent(of sub: SubscriptionInfo) -> SubscriptionUserAgent {
        (try? SubscriptionUserAgent.parse(sub.userAgent)) ?? .default
    }

    private func safeHTTPSURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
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
    let initialInput: String

    init(vm: VPNGuardViewModel, initialInput: String = "") {
        self.vm = vm
        self.initialInput = initialInput
        self._profileInput = State(initialValue: initialInput)
    }

    enum ImportMode: String, CaseIterable, Identifiable {
        case profile = "Профиль"
        case json = "JSON Xray"

        var id: String { rawValue }

        /// Display name in the chosen language (the raw value is the stable Russian key).
        var title: String { L(rawValue) }
    }

    @State private var mode: ImportMode = .profile
    @State private var profileInput: String
    @State private var profileName: String = ""
    @State private var sendHwid: Bool = false
    @State private var userAgent: SubscriptionUserAgent = .default
    @State private var isImporting: Bool = false
    @State private var serverJsonText: String = ""
    @State private var showingRawJsonConfirmation: Bool = false
    /// A pasted `happ://routing/…` link opens the routing-profile import over this sheet.
    @State private var happRoutingInput: String? = nil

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
                        ServerImportPreview(text: profileInput, onImportHappRouting: { happRoutingInput = $0 })
                        ServerNameField(name: $profileName, placeholder: L("Название (необязательно)"))
                        if ServerImportFormat.detect(profileInput) == .subscription {
                            Toggle(L("Передавать HWID устройства (для панелей с лимитом устройств)"), isOn: $sendHwid)
                                .toggleStyle(.checkbox)
                                .font(VGTokens.Typography.caption)
                            Picker(L("User-Agent подписки"), selection: $userAgent) {
                                ForEach(SubscriptionUserAgent.allCases, id: \.self) { option in
                                    Text(option.title).tag(option)
                                }
                            }
                            .font(VGTokens.Typography.caption)
                            if let hint = userAgent.hint {
                                Text(hint)
                                    .font(VGTokens.Typography.caption)
                                    .foregroundStyle(VGTokens.Colors.textSecondary)
                            }
                        }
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
        .sheet(isPresented: Binding(get: { happRoutingInput != nil }, set: { if !$0 { happRoutingInput = nil } })) {
            HappRoutingImportSheet(vm: vm, initialInput: happRoutingInput ?? "") {
                profileInput = ""
            }
        }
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
        let hwidFlag = sendHwid
        let uaChoice = userAgent
        Task {
            let success: Bool
            if isSub {
                success = await vm.importSubscription(url: text, name: name, sendHwid: hwidFlag, userAgent: uaChoice)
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
struct ServerNameField: View {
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
