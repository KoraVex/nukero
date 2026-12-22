import SwiftUI
import AppKit
import NukeroSchema

public struct ServerConfigView: View {
    @Bindable var vm: NukeroViewModel

    @State private var showingAddSheet: Bool = false
    @State private var addSheetInitialInput: String = ""
    @State private var showingAddMenu: Bool = false
    @State private var pendingHttpProxyURL: String? = nil
    @State private var showingHttpProxyWarning: Bool = false
    @State private var searchQuery: String = ""
    @State private var serverToDelete: ServerProfile? = nil
    @State private var showingDeleteConfirmation: Bool = false
    @State private var subscriptionToDelete: SubscriptionInfo? = nil
    @State private var showingDeleteSubConfirmation: Bool = false
    @State private var serverToReplace: ServerProfile? = nil
    @State private var serverToRename: ServerProfile? = nil
    @State private var exportedServer: NukeroService.ExportedServer? = nil
    @State private var isExportingServer: Bool = false
    @State private var showingBackupSheet: Bool = false
    @State private var showingBackupServers: Bool = false
    @State private var serverForAntiDPI: ServerProfile? = nil
    @State private var expandedServerId: String? = nil
    @State private var isRefreshingAll: Bool = false

    @AppStorage(ServerGroupLayout.orderDefaultsKey) private var groupOrderRaw: String = ""
    @State private var draggingGroupId: String? = nil
    @State private var dragOffset: CGFloat = 0
    @State private var groupHeights: [String: CGFloat] = [:]
    @State private var slamWord: (id: String, text: String)? = nil
    @State private var groupsMemo = GroupsMemo()
    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    private static let groupSpacing: CGFloat = 12

    /// One list on the page: the owner's own servers or one subscription.
    private struct ServerGroup: Identifiable {
        let id: String
        let title: String
        let servers: [ServerProfile]
        let subscription: SubscriptionInfo?
    }

    private final class GroupsMemo {
        struct Key: Equatable {
            let servers: [ServerProfile]
            let subscriptions: [SubscriptionInfo]
            let sortMode: ServerSortMode
            let latencies: [String: ServerPingResult]
            let searchQuery: String
            let groupOrderRaw: String
            let languageCode: String
        }
        var lastKey: Key?
        var cachedMatching: [ServerProfile] = []
        var cachedGroups: [ServerGroup] = []
    }

    public var body: some View {
        VStack(spacing: 0) {
            VGPageHeader(
                title: L("Серверы"),
                subtitle: L("Подключение и подписки")
            ) {
                serverHeaderActions
            }

            ScrollView {
                VStack(alignment: .leading, spacing: VGTokens.Spacing.sectionGap) {
                    if !vm.servers.isEmpty { failoverBar }

                    if vm.status.needsReconnect == true, let active = vm.activeServer {
                        reconnectBanner(active)
                    }

                    if vm.isLoadingServers && vm.servers.isEmpty {
                        VGCard(padding: VGTokens.Spacing.cardPadding) {
                            VGLoadingStateView(L("Загрузка профилей серверов…"))
                        }
                    } else if vm.servers.isEmpty {
                        VGCard(padding: VGTokens.Spacing.cardPadding) {
                            VGEmptyStateView(
                                icon: "server.rack",
                                title: L("Нет сохранённых серверов"),
                                message: L("Добавьте профиль: ссылку vless://, trojan://, vmess:// или ss://, ключ vpn:// или конфигурацию WireGuard / AmneziaWG (.conf).")
                            )
                        }
                    } else {
                        serverList
                    }
                }
                .padding(VGTokens.Spacing.pagePadding)
            }
        }
        .sakugaSheet(isPresented: $showingAddSheet, onDismiss: { addSheetInitialInput = "" }) {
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
        .sakugaSheet(item: $serverToReplace) { server in
            ReplaceServerConfigSheet(vm: vm, server: server)
        }
        .sakugaSheet(item: $serverToRename) { server in
            RenameServerSheet(vm: vm, server: server)
        }
        .sakugaSheet(item: $exportedServer) { exported in
            ServerExportSheet(exported: exported)
        }
        .sakugaSheet(isPresented: $showingBackupSheet) {
            BackupSheet(vm: vm)
        }
        .sakugaSheet(isPresented: $showingBackupServers) {
            BackupServersSheet(vm: vm)
        }
        .sakugaSheet(item: $serverForAntiDPI) { server in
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

    // MARK: - Header

    /// One primary action (Добавить) on the right; secondary actions share its height and border.
    private var serverHeaderActions: some View {
        HStack(spacing: 8) {
            SakugaButton(L("Пинг"), systemImage: "speedometer", variant: .secondary, impact: .medium, compact: true, isLoading: vm.isPingingServers) {
                Task { await vm.pingAllServers() }
            }
            .disabled(vm.isPingingServers || vm.servers.isEmpty)
            .help(L("Измерить реальную сквозную задержку до всех серверов"))

            SakugaButton(L("Обновить списки и подписки"), systemImage: "arrow.clockwise", variant: .secondary, impact: .light, compact: true, iconOnly: true, isLoading: isRefreshingAll) {
                refreshEverything()
            }
            .disabled(isRefreshingAll || vm.isLoadingServers || vm.refreshingSubscriptionId != nil)
            .help(L("Обновить списки и подписки"))

            SakugaButton(L("Добавить"), systemImage: "plus", variant: .primary, impact: .medium, compact: true) {
                showingAddMenu.toggle()
            }
            .help(L("Добавить новый профиль сервера или подписку"))
            .sakugaPopover(isPresented: $showingAddMenu, arrowEdge: .bottom) {
                addMenu
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var addMenu: some View {
        VStack(alignment: .leading, spacing: 2) {
            addMenuItem(L("Ссылка, ключ или подписка…"), systemImage: "link") {
                addSheetInitialInput = ""
                showingAddSheet = true
            }
            addMenuItem(L("Из буфера обмена"), systemImage: "doc.on.clipboard") {
                handleClipboardImport()
            }
            Rectangle().fill(SakugaTheme.divider).frame(height: 1).padding(.vertical, 4)
            addMenuItem(L("Из резервной копии…"), systemImage: "archivebox") {
                showingBackupSheet = true
            }
        }
        .padding(8)
        .frame(width: 260)
    }

    private func addMenuItem(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button {
            showingAddMenu = false
            action()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SakugaTheme.accentText)
                    .frame(width: 18)
                Text(title)
                    .font(VGTokens.Typography.bodyEmphasis)
                    .foregroundStyle(SakugaTheme.ink)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(AddMenuItemStyle())
    }

    private func refreshEverything() {
        guard !isRefreshingAll else { return }
        isRefreshingAll = true
        Task {
            await vm.loadServers(force: true)
            for sub in vm.subscriptions {
                _ = await vm.refreshSubscription(id: sub.id)
            }
            await vm.refreshStatus(fast: false)
            isRefreshingAll = false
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

    // MARK: - Failover bar

    /// Failover in one row: both switches, what happens on a failure, and the backup order sheet.
    private var failoverBar: some View {
        VGCard(padding: 12) {
            HStack(spacing: 14) {
                HStack(spacing: 8) {
                    SakugaCompactToggle(
                        isOn: Binding(
                            get: { vm.autoFailoverEnabled },
                            set: { newValue in Task { await vm.setAutoFailover(newValue) } }
                        ),
                        label: L("Автопереключение")
                    )
                    .disabled(!vm.isFailoverAvailable || vm.isSavingFailoverSetting)
                    Text(L("Автопереключение"))
                        .font(VGTokens.Typography.bodyEmphasis)
                        .foregroundStyle(SakugaTheme.ink)
                }
                .help(vm.isFailoverAvailable
                      ? L("Фоновая служба Nukero сама меняет мёртвый сервер — даже когда приложение закрыто")
                      : L("Обновите компоненты Nukero, чтобы включить фоновое автопереключение"))
                .fixedSize()

                if vm.autoFailoverEnabled && vm.isFailbackSettingAvailable {
                    barDivider
                    HStack(spacing: 8) {
                        SakugaCompactToggle(
                            isOn: Binding(
                                get: { vm.autoFailbackEnabled },
                                set: { newValue in Task { await vm.setAutoFailback(newValue) } }
                            ),
                            label: L("Автовозврат")
                        )
                        .disabled(vm.isSavingFailoverSetting)
                        Text(L("Автовозврат"))
                            .font(VGTokens.Typography.bodyEmphasis)
                            .foregroundStyle(SakugaTheme.ink)
                    }
                    .help(vm.autoFailbackEnabled
                          ? L("Не раньше чем через 15 минут стабильной работы резервного сервера и после трёх успешных проверок основного")
                          : L("Резервный сервер остаётся, пока вы не вернётесь вручную — без лишних обрывов соединений"))
                    .fixedSize()
                }

                barDivider

                failoverStatusLine
                    .frame(maxWidth: .infinity, alignment: .leading)

                if vm.preferredServerWhileOnFallback != nil {
                    SakugaButton(L("Вернуться"), systemImage: "arrow.uturn.backward", variant: .secondary, impact: .light, compact: true) {
                        Task { await vm.returnToPreferredServer() }
                    }
                    .disabled(vm.activatingServerId != nil || vm.isRunningFailover)
                    .fixedSize()
                }

                SakugaButton(L("Запасные серверы"), systemImage: "list.number", variant: .secondary, impact: .medium, compact: true, opensSheet: true) {
                    showingBackupServers = true
                }
                .disabled(!vm.isFailoverAvailable || vm.servers.count < 2)
                .fixedSize()
            }
        }
    }

    private var barDivider: some View {
        Rectangle()
            .fill(SakugaTheme.divider)
            .frame(width: 1.5, height: 26)
    }

    /// What failover does right now; a running repair, switch or cooldown wins over the plan.
    @ViewBuilder
    private var failoverStatusLine: some View {
        if let cooldown = vm.failoverCooldownUntil, cooldown > Date() {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                let remaining = cooldown.timeIntervalSince(context.date)
                statusText(
                    remaining > 0
                        ? L("Рабочих серверов нет, повтор через %@ с. Kill-Switch остаётся активным.", "\(Int(ceil(remaining)))")
                        : vm.failoverSummaryText,
                    tint: remaining > 0 ? VGTokens.Colors.statusWarning : SakugaTheme.dim
                )
            }
        } else if vm.backendFailover?.phase == .repairing {
            statusText(L("Туннель не отвечает — перезапуск движка и обновление адреса в PF…"), tint: VGTokens.Colors.statusWarning)
        } else if vm.backendFailover?.phase == .switching {
            statusText(L("Переключение сервера…"), tint: VGTokens.Colors.statusWarning)
        } else {
            statusText(vm.failoverSummaryText, tint: vm.preferredServerWhileOnFallback != nil ? VGTokens.Colors.statusWarning : SakugaTheme.dim)
        }
    }

    private func statusText(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(VGTokens.Typography.caption)
            .monospacedDigit()
            .foregroundStyle(tint)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func reconnectBanner(_ active: ServerProfile) -> some View {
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

    // MARK: - List

    private var isSearching: Bool {
        !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Memoized filter + grouping so unrelated state changes (hover, drag, expand, latency in manual mode)
    /// skip rebuilding and sorting server groups on every body evaluation.
    private func resolveMatchingAndGroups() -> (matching: [ServerProfile], groups: [ServerGroup]) {
        let key = GroupsMemo.Key(
            servers: vm.servers,
            subscriptions: vm.subscriptions,
            sortMode: vm.sortMode,
            latencies: vm.sortMode == .latencyAsc ? vm.serverLatencies : [:],
            searchQuery: searchQuery,
            groupOrderRaw: groupOrderRaw,
            languageCode: L10n.languageCode
        )
        if groupsMemo.lastKey == key {
            return (groupsMemo.cachedMatching, groupsMemo.cachedGroups)
        }
        let subNames = Dictionary(vm.subscriptions.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let matching = ServerListSorting.filter(vm.servers, query: searchQuery, subscriptionNames: subNames)
        let groups = buildGroups(from: matching)
        groupsMemo.lastKey = key
        groupsMemo.cachedMatching = matching
        groupsMemo.cachedGroups = groups
        return (matching, groups)
    }

    /// The groups in the owner's order; the active server is pinned above them, not repeated inside.
    private func buildGroups(from matching: [ServerProfile]) -> [ServerGroup] {
        let subIds = Set(vm.subscriptions.map(\.id))
        let rest = matching.filter { !$0.isActive }
        var byId: [String: ServerGroup] = [:]
        var natural: [String] = []

        let own = rest.filter { srv in srv.subscriptionId.map { !subIds.contains($0) } ?? true }
        if !own.isEmpty || vm.subscriptions.isEmpty {
            byId[ServerGroupLayout.ownGroupId] = ServerGroup(
                id: ServerGroupLayout.ownGroupId,
                title: L("Свои серверы"),
                servers: ServerListSorting.sort(own, mode: vm.sortMode, latencies: vm.serverLatencies),
                subscription: nil
            )
            natural.append(ServerGroupLayout.ownGroupId)
        }
        for sub in vm.subscriptions where byId[sub.id] == nil {
            let servers = ServerListSorting.sort(rest.filter { $0.subscriptionId == sub.id }, mode: vm.sortMode, latencies: vm.serverLatencies)
            byId[sub.id] = ServerGroup(id: sub.id, title: sub.name, servers: servers, subscription: sub)
            natural.append(sub.id)
        }
        let order = ServerGroupLayout.ordered(available: natural, stored: ServerGroupLayout.decode(groupOrderRaw))
        return order.compactMap { byId[$0] }.filter { !isSearching || !$0.servers.isEmpty }
    }

    @ViewBuilder
    private var serverList: some View {
        let resolved = resolveMatchingAndGroups()
        let matching = resolved.matching
        let groups = resolved.groups
        let active = matching.first(where: \.isActive)

        VStack(alignment: .leading, spacing: 14) {
            serverToolbar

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
            } else {
                if let active {
                    VStack(alignment: .leading, spacing: 8) {
                        sectionLabel(L("Сейчас"))
                        serverRow(active)
                    }
                }

                if !groups.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            sectionLabel(L("Все серверы"))
                            Spacer()
                            if !isSearching && groups.count > 1 {
                                let allCollapsed = groups.allSatisfy { vm.collapsedSubscriptionIds.contains($0.id) }
                                Button(allCollapsed ? L("Развернуть все") : L("Свернуть все")) {
                                    withAnimation(calm ? .easeInOut(duration: 0.18) : .spring(response: 0.34, dampingFraction: 0.75)) {
                                        vm.setGroupsCollapsed(groups.map(\.id), collapsed: !allCollapsed)
                                    }
                                }
                                .buttonStyle(.plain)
                                .font(VGTokens.Typography.captionStrong)
                                .foregroundStyle(SakugaTheme.accentText)
                            }
                        }
                        groupStack(groups)
                    }
                }
            }
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .heavy, design: .rounded))
            .tracking(0.8)
            .foregroundStyle(SakugaTheme.dim)
            .padding(.leading, 4)
    }

    private var serverToolbar: some View {
        HStack(spacing: 10) {
            VGSearchField(L("Поиск серверов…"), text: $searchQuery)

            SakugaSegmented(
                items: [
                    .init(id: ServerSortMode.manual, title: L("Вручную")),
                    .init(id: ServerSortMode.latencyAsc, title: L("По пингу")),
                    .init(id: ServerSortMode.nameAsc, title: L("По имени"))
                ],
                selection: Binding(get: { vm.sortMode }, set: { vm.sortMode = $0 }),
                label: L("Сортировка")
            )
            .fixedSize()

            if vm.isSelectingFastest {
                SakugaButton(L("Отмена"), systemImage: "xmark", variant: .secondary, impact: .light, compact: true) {
                    vm.cancelSelectFastest()
                }
                .fixedSize()
            } else {
                SakugaButton(L("Самый быстрый"), systemImage: "bolt.horizontal.fill", variant: .secondary, impact: .medium, compact: true) {
                    vm.selectFastestServer()
                }
                .disabled(vm.servers.count < 2 || vm.activatingServerId != nil)
                .help(L("Найти сервер с минимальной задержкой и подключиться к нему"))
                .fixedSize()
            }
        }
    }

    // MARK: - Groups (reorder by drag or ↑ ↓ on the grip)

    private var calm: Bool { quietMode || reduceMotion }

    private func groupStack(_ groups: [ServerGroup]) -> some View {
        let ids = groups.map(\.id)
        let draggedIndex = draggingGroupId.flatMap { ids.firstIndex(of: $0) }
        let target = draggedIndex.map { targetIndex(ids: ids, from: $0, offset: dragOffset) }
        let liftedHeight = (draggingGroupId.flatMap { groupHeights[$0] } ?? 0) + Self.groupSpacing

        return VStack(alignment: .leading, spacing: Self.groupSpacing) {
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                let isLifted = group.id == draggingGroupId
                let shift: CGFloat = {
                    guard let from = draggedIndex, let to = target, !isLifted else { return 0 }
                    if from < to, index > from, index <= to { return -liftedHeight }
                    if to < from, index >= to, index < from { return liftedHeight }
                    return 0
                }()
                groupCard(group, ids: ids, isLifted: isLifted)
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: GroupHeightKey.self, value: [group.id: geo.size.height])
                    })
                    .offset(y: isLifted ? dragOffset : shift)
                    .scaleEffect(isLifted ? 1.015 : 1)
                    .rotation3DEffect(.degrees(isLifted && !calm ? 4 : 0), axis: (x: 1, y: 0, z: 0), perspective: 0.6)
                    .shadow(color: isLifted ? SakugaTheme.softShadow : .clear, radius: 0, x: 5, y: 7)
                    .zIndex(isLifted ? 10 : 0)
                    .animation(isLifted ? nil : .spring(response: 0.28, dampingFraction: 0.78), value: shift)
            }
        }
        .onPreferenceChange(GroupHeightKey.self) { groupHeights = $0 }
    }

    private func groupCard(_ group: ServerGroup, ids: [String], isLifted: Bool) -> some View {
        let isCollapsed = !isSearching && vm.collapsedSubscriptionIds.contains(group.id)
        let drag = DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                if draggingGroupId == nil {
                    withAnimation(.spring(response: 0.2, dampingFraction: 0.6)) { draggingGroupId = group.id }
                }
                dragOffset = value.translation.height
            }
            .onEnded { _ in
                finishDrag(ids: ids)
            }
            .map { _ in () }

        return ServerGroupCard(
            title: group.title,
            count: group.servers.count,
            isCollapsed: isCollapsed,
            isLifted: isLifted,
            onToggle: { vm.toggleSubscriptionCollapsed(group.id) },
            gripGesture: AnyGesture(drag),
            onMove: { delta in moveGroup(group.id, by: delta, ids: ids) }
        ) {
            groupSummary(group)
        } content: {
            groupBody(group)
        }
        .overlay(alignment: .topTrailing) {
            if let slamWord, slamWord.id == group.id {
                Text(slamWord.text)
                    .font(.system(size: 22, weight: .black, design: .rounded))
                    .foregroundStyle(SakugaTheme.accent)
                    .rotationEffect(.degrees(-6))
                    .offset(x: -40, y: -18)
                    .transition(.scale(scale: 2).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private func targetIndex(ids: [String], from: Int, offset: CGFloat) -> Int {
        var index = from
        var remaining = offset
        if offset > 0 {
            while index + 1 < ids.count {
                let step = (groupHeights[ids[index + 1]] ?? 60) + Self.groupSpacing
                guard remaining > step / 2 else { break }
                remaining -= step
                index += 1
            }
        } else {
            while index > 0 {
                let step = (groupHeights[ids[index - 1]] ?? 60) + Self.groupSpacing
                guard -remaining > step / 2 else { break }
                remaining += step
                index -= 1
            }
        }
        return index
    }

    private func finishDrag(ids: [String]) {
        guard let id = draggingGroupId, let from = ids.firstIndex(of: id) else {
            draggingGroupId = nil
            dragOffset = 0
            return
        }
        let to = targetIndex(ids: ids, from: from, offset: dragOffset)
        withAnimation(.spring(response: 0.22, dampingFraction: 0.62)) {
            if to != from { saveOrder(ServerGroupLayout.move(ids, from: from, to: to), visible: ids) }
            draggingGroupId = nil
            dragOffset = 0
        }
        if to != from { slam(id) }
    }

    private func moveGroup(_ id: String, by delta: Int, ids: [String]) {
        guard let from = ids.firstIndex(of: id) else { return }
        let to = min(max(from + delta, 0), ids.count - 1)
        guard to != from else { return }
        withAnimation(.spring(response: 0.26, dampingFraction: 0.7)) {
            saveOrder(ServerGroupLayout.move(ids, from: from, to: to), visible: ids)
        }
        slam(id)
    }

    /// Stores the new order of the visible groups; groups hidden by a search keep their places after them.
    private func saveOrder(_ newVisible: [String], visible: [String]) {
        let stored = ServerGroupLayout.decode(groupOrderRaw)
        let hidden = stored.filter { !visible.contains($0) }
        groupOrderRaw = ServerGroupLayout.encode(newVisible + hidden)
    }

    private func slam(_ id: String) {
        guard !calm else { return }
        withAnimation(.spring(response: 0.14, dampingFraction: 0.5)) { slamWord = (id, "ガシャン!") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            withAnimation(.easeOut(duration: 0.2)) {
                if slamWord?.id == id { slamWord = nil }
            }
        }
    }

    @ViewBuilder
    private func groupSummary(_ group: ServerGroup) -> some View {
        if let sub = group.subscription {
            HStack(spacing: 10) {
                if let ui = sub.userInfo {
                    subscriptionUsageMeter(ui)
                }
                SakugaButton(L("Обновить"), systemImage: "arrow.clockwise", variant: .secondary, impact: .light, compact: true, iconOnly: true,
                             isLoading: vm.refreshingSubscriptionId == sub.id) {
                    Task { _ = await vm.refreshSubscription(id: sub.id) }
                }
                .disabled(vm.refreshingSubscriptionId != nil)
                .help(L("Обновить подписку"))
                subscriptionMenu(sub)
            }
        } else if let best = bestServer(in: group.servers) {
            let flag = ServerDisplayName.split(best.server.name).flag ?? ""
            Text(L("лучший: %@ %@ мс", flag, "\(best.ms)"))
                .font(VGTokens.Typography.monoCaption.weight(.bold))
                .foregroundStyle(SakugaTheme.dim)
        }
    }

    private func bestServer(in servers: [ServerProfile]) -> (server: ServerProfile, ms: Int)? {
        servers.compactMap { srv -> (ServerProfile, Int)? in
            guard let ping = vm.serverLatencies[srv.id], ping.reachable, let ms = ping.latencyMs else { return nil }
            return (srv, ms)
        }
        .min { $0.1 < $1.1 }
        .map { (server: $0.0, ms: $0.1) }
    }

    @ViewBuilder
    private func groupBody(_ group: ServerGroup) -> some View {
        if let sub = group.subscription {
            subscriptionAlertBanner(sub)
            subscriptionAddressBanners(sub)
            if let announce = sub.announce, !announce.isEmpty {
                Text(announce)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(SakugaTheme.dim)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
        if group.servers.isEmpty {
            Text(group.subscription == nil ? L("Здесь появятся серверы, добавленные вручную") : L("В подписке пока нет серверов"))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(SakugaTheme.dim)
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
        } else {
            LazyVStack(spacing: 8) {
                ForEach(group.servers) { server in
                    serverRow(server)
                }
            }
        }
    }

    private func serverRow(_ server: ServerProfile) -> some View {
        ServerRow(
            server: server,
            ping: vm.serverLatencies[server.id],
            isPinging: vm.isPingingServers,
            isExpanded: expandedServerId == server.id,
            isActivating: vm.activatingServerId == server.id,
            activationLocked: vm.activatingServerId != nil,
            onToggle: {
                withAnimation(calm ? .easeInOut(duration: 0.16) : .spring(response: 0.3, dampingFraction: 0.72)) {
                    expandedServerId = expandedServerId == server.id ? nil : server.id
                }
            },
            actions: rowActions(server)
        ) {
            serverActions(server)
        }
    }

    private func rowActions(_ server: ServerProfile) -> ServerRowActions {
        ServerRowActions(
            connect: { Task { await vm.activateServer(id: server.id) } },
            pingAgain: { Task { await vm.pingAllServers() } },
            antiDPI: (server.antiDpi.map { $0.applicability != .none } ?? false) ? { serverForAntiDPI = server } : nil,
            rename: { serverToRename = server },
            export: { exportServer(server) },
            replace: { serverToReplace = server },
            delete: server.isActive ? nil : {
                serverToDelete = server
                showingDeleteConfirmation = true
            },
            copyAddress: { copyAddress(server) }
        )
    }

    private func exportServer(_ server: ServerProfile) {
        guard !isExportingServer else { return }
        isExportingServer = true
        Task {
            let res = await vm.exportServer(id: server.id)
            isExportingServer = false
            if let res {
                exportedServer = res
            }
        }
    }

    private func copyAddress(_ server: ServerProfile) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(server.host):\(server.port)", forType: .string)
        vm.showToast(L("Адрес сервера скопирован"), isError: false)
    }

    // MARK: - Subscription parts

    private func subscriptionMenu(_ sub: SubscriptionInfo) -> some View {
        SakugaMenuButton {
            SakugaMenuNote(sub.urlHost)
            Section {
                let current = storedUserAgent(of: sub)
                ForEach(SubscriptionUserAgent.allCases, id: \.self) { option in
                    Button {
                        // Changing it reloads the list at once; a failure keeps the old list and choice.
                        guard option != current else { return }
                        Task { _ = await vm.refreshSubscription(id: sub.id, userAgent: option) }
                    } label: {
                        Label { Text(option.title) } icon: { SakugaMenuCheck(option == current) }
                    }
                }
            } header: {
                SakugaMenuHeader(text: L("User-Agent подписки"))
            }
            .disabled(vm.refreshingSubscriptionId != nil)
            if sub.sendHwid {
                SakugaMenuNote(L("Отправляется HWID устройства"))
            }
            if let fallback = sub.fallbackHost {
                SakugaMenuNote(L("Запасной адрес: %@", DeepLinkParser.stripBidi(fallback)))
            }
            if sub.webPageUrl != nil || sub.supportUrl != nil {
                Divider().overlay(SakugaTheme.divider)
            }
            if let web = sub.webPageUrl, let url = safeHTTPSURL(web) {
                Button(L("Личный кабинет"), systemImage: "person.crop.circle") { NSWorkspace.shared.open(url) }
            }
            if let support = sub.supportUrl, let url = safeHTTPSURL(support) {
                Button(L("Поддержка"), systemImage: "questionmark.bubble") { NSWorkspace.shared.open(url) }
            }
            Divider().overlay(SakugaTheme.divider)
            Button(role: .destructive) {
                subscriptionToDelete = sub
                showingDeleteSubConfirmation = true
            } label: {
                Label(L("Удалить подписку"), systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .heavy))
                .foregroundStyle(SakugaTheme.dim)
                .frame(width: 30, height: 30)
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(SakugaTheme.divider, lineWidth: 1.5))
        }
        .fixedSize()
        .help(L("Настройки подписки"))
        .accessibilityLabel(L("Настройки подписки %@", sub.name))
    }

    /// Traffic and term in one line: a short meter, "X из Y" and the end date.
    @ViewBuilder
    private func subscriptionUsageMeter(_ ui: SubscriptionUserInfo) -> some View {
        let total = ui.total ?? 0
        let ratio = total > 0 ? min(1.0, max(0.0, Double(ui.usedBytes) / Double(total))) : 0
        let expiry = (ui.expire ?? 0) > 0 ? Date(timeIntervalSince1970: TimeInterval(ui.expire ?? 0)) : nil
        HStack(spacing: 8) {
            if total > 0 {
                ZStack(alignment: .leading) {
                    Capsule().fill(SakugaTheme.track)
                    Capsule()
                        .fill(ratio > 0.9 ? VGTokens.Colors.statusWarning : SakugaTheme.primary)
                        .frame(width: 56 * ratio)
                }
                .frame(width: 56, height: 6)
                .accessibilityHidden(true)
            }
            Text(usageText(ui: ui, total: total, expiry: expiry))
                .font(VGTokens.Typography.caption)
                .monospacedDigit()
                .foregroundStyle(expiry.map { $0 < Date() } == true ? VGTokens.Colors.statusDanger : SakugaTheme.dim)
                .lineLimit(1)
        }
    }

    private func usageText(ui: SubscriptionUserInfo, total: Int64, expiry: Date?) -> String {
        var parts: [String] = []
        if total > 0 {
            parts.append(L("%@ из %@",
                           VGFormatters.formatBytes(ui.usedBytes),
                           VGFormatters.formatBytes(total)))
        }
        if let expiry {
            parts.append(L("до %@", expiry.formatted(.dateTime.day().month(.abbreviated))))
        }
        return parts.joined(separator: " · ")
    }

    /// Provider proposals (`new-url`/`new-domain`, `fallback-url`) wait here for the owner: nothing
    /// changes before a click, and «Перейти» switches only if the new address returns a valid list.
    @ViewBuilder
    private func subscriptionAddressBanners(_ sub: SubscriptionInfo) -> some View {
        if let host = sub.pendingUrlHost {
            addressBanner(
                text: host == sub.urlHost
                    ? L("Провайдер выдал новую ссылку подписки на том же адресе %@.", DeepLinkParser.stripBidi(host))
                    : L("Провайдер сообщает новый адрес подписки: %@ (сейчас %@).", DeepLinkParser.stripBidi(host), sub.urlHost),
                accept: L("Перейти"),
                decline: L("Оставить прежний"),
                sub: sub,
                onAccept: .acceptNewAddress,
                onDecline: .declineNewAddress
            )
        }
        if let host = sub.pendingFallbackHost {
            addressBanner(
                text: L("Провайдер предлагает запасной адрес %@ — на случай, если основной перестанет открываться.", DeepLinkParser.stripBidi(host)),
                accept: L("Разрешить"),
                decline: L("Не нужно"),
                sub: sub,
                onAccept: .acceptFallback,
                onDecline: .declineFallback
            )
        }
    }

    private func addressBanner(
        text: String,
        accept: String,
        decline: String,
        sub: SubscriptionInfo,
        onAccept: NukeroService.SubscriptionAddressAnswer,
        onDecline: NukeroService.SubscriptionAddressAnswer
    ) -> some View {
        let tint = VGTokens.Colors.accentPrimary
        return HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.swap")
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(text)
                .font(VGTokens.Typography.captionStrong)
                .foregroundStyle(VGTokens.Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(decline) {
                Task { _ = await vm.answerSubscriptionAddress(id: sub.id, answer: onDecline) }
            }
            .buttonStyle(.link)
            .font(VGTokens.Typography.caption)
            SakugaButton(accept, variant: .primary, impact: .medium, compact: true,
                         isLoading: vm.refreshingSubscriptionId == sub.id) {
                Task { _ = await vm.answerSubscriptionAddress(id: sub.id, answer: onAccept) }
            }
        }
        .disabled(vm.refreshingSubscriptionId != nil)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(tint.opacity(0.45), lineWidth: 1))
        .accessibilityElement(children: .contain)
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

    // MARK: - Server menu

    @ViewBuilder
    private func serverActions(_ server: ServerProfile) -> some View {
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
            exportServer(server)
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
            Divider().overlay(SakugaTheme.divider)
            Section {
                Button {
                    Task { _ = await vm.setServerRelay(id: server.id, relayServerId: nil) }
                } label: {
                    Label { Text(L("Напрямую (без релея)")) } icon: { SakugaMenuCheck(server.relayServerId == nil) }
                }
                ForEach(candidates) { candidate in
                    Button {
                        Task { _ = await vm.setServerRelay(id: server.id, relayServerId: candidate.id) }
                    } label: {
                        Label { Text(candidate.name) } icon: { SakugaMenuCheck(server.relayServerId == candidate.id) }
                    }
                }
            } header: {
                SakugaMenuHeader(text: L("Входной релей"))
            }
            .disabled(vm.isUpdatingServer || vm.activatingServerId != nil)
            Divider().overlay(SakugaTheme.divider)
        }

        Button {
            copyAddress(server)
        } label: {
            Label(L("Копировать адрес"), systemImage: "doc.on.doc")
        }

        if !server.isActive {
            Divider().overlay(SakugaTheme.divider)
            Button(role: .destructive) {
                serverToDelete = server
                showingDeleteConfirmation = true
            } label: {
                Label(L("Удалить профиль"), systemImage: "trash")
            }
            .accessibilityLabel(L("Удалить сервер %@", server.name))
            .help(L("Удалить профиль сервера"))
        }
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
}

private struct GroupHeightKey: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct AddMenuItemStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        AddMenuItemBody(label: configuration.label, isPressed: configuration.isPressed)
    }
}

private struct AddMenuItemBody<Label: View>: View {
    let label: Label
    let isPressed: Bool
    @State private var hovering = false

    var body: some View {
        label
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isPressed || hovering ? SakugaTheme.surface2 : .clear)
            )
            .onHover { hovering = $0 }
    }
}

// MARK: - Add Server Sheet (any format + advanced Xray JSON)
private struct AddServerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: NukeroViewModel
    let initialInput: String

    init(vm: NukeroViewModel, initialInput: String = "") {
        self.vm = vm
        self.initialInput = initialInput
        self._profileInput = State(initialValue: initialInput)
    }

    enum ImportMode: String, CaseIterable, Identifiable {
        case profile = "Профиль"
        case manual = "Вручную"
        case json = "JSON Xray"

        var id: String { rawValue }

        /// Display name in the chosen language (the raw value is the stable Russian key).
        var title: String { L(rawValue) }
    }

    @State private var mode: ImportMode = .profile
    @State private var profileInput: String
    @State private var profileName: String = ""
    @State private var manualDraft = ManualServerDraft()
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
        guard isNameValid else { return false }
        switch mode {
        case .manual: return manualDraft.link() != nil
        default: return ServerImportFormat.isSubmittable(profileInput)
        }
    }

    /// What «Добавить» sends to `server import`: the pasted text, or the link built from the form.
    private var importText: String {
        mode == .manual ? (manualDraft.link() ?? "") : profileInput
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

            Divider().overlay(SakugaTheme.divider)

            Group {
                if mode == .profile {
                    ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ServerConfigInputField(text: $profileInput, onFileLoaded: suggestName(fromFile:))
                        ServerImportPreview(text: profileInput, onImportHappRouting: { happRoutingInput = $0 })
                        ServerNameField(name: $profileName, placeholder: L("Название (необязательно)"))
                        if ServerImportFormat.detect(profileInput) == .subscription {
                            SakugaCheckbox(isChecked: $sendHwid, label: L("Передавать HWID устройства (для панелей с лимитом устройств)"))
                                .font(VGTokens.Typography.caption)
                            HStack(spacing: 10) {
                                Text(L("User-Agent подписки"))
                                    .font(VGTokens.Typography.captionEmphasis)
                                    .foregroundStyle(SakugaTheme.ink)
                                SakugaDropdown(
                                    options: SubscriptionUserAgent.allCases.map { .init(id: $0, title: $0.title) },
                                    selection: $userAgent,
                                    label: L("User-Agent подписки"),
                                    width: 220
                                )
                            }
                            if let hint = userAgent.hint {
                                Text(hint)
                                    .font(VGTokens.Typography.caption)
                                    .foregroundStyle(VGTokens.Colors.textSecondary)
                            }
                        }
                    }
                    .padding(.trailing, 6)
                    .padding(.bottom, 6)
                    }
                } else if mode == .manual {
                    VStack(alignment: .leading, spacing: 14) {
                        ManualServerForm(draft: $manualDraft)
                        ServerNameField(name: $profileName, placeholder: L("Название (необязательно)"))
                    }
                } else {
                    jsonContent
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)
            .frame(maxHeight: .infinity, alignment: .top)

            Divider().overlay(SakugaTheme.divider)

            HStack {
                SakugaButton(L("Закрыть"), variant: .secondary, impact: .light, compact: true) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if mode != .json {
                    if mode == .profile && ServerImportFormat.detect(profileInput) == .subscription {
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
                        // One hold-to-confirm button: a full charge adds the server and connects to it.
                        SakugaHoldButton(
                            label: L("Подключить"),
                            doneLabel: L("Подключаю…"),
                            hint: L("Удерживайте, чтобы подключить"),
                            compact: true,
                            shortHint: L("Удерживайте"),
                            isBusy: isImporting
                        ) {
                            importAction(activateImmediately: true)
                        }
                        .disabled(!canImport)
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
        // A fixed height: a sheet keeps the size it opened with, so a taller mode (the manual form)
        // would otherwise be centred and clipped, hiding the header and the buttons.
        .frame(width: 580, height: 620)
        .background(SakugaTheme.background)
        .sakugaSheet(isPresented: Binding(get: { happRoutingInput != nil }, set: { if !$0 { happRoutingInput = nil } })) {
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
        guard canImport, !isImporting else { return }
        isImporting = true
        let text = importText
        let name = trimmedName.isEmpty ? nil : trimmedName
        let isSub = mode == .profile && ServerImportFormat.detect(text) == .subscription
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
                manualDraft = ManualServerDraft()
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
    @Bindable var vm: NukeroViewModel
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

            Divider().overlay(SakugaTheme.divider)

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

            Divider().overlay(SakugaTheme.divider)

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
            SakugaField(placeholder, text: $name, isInvalid: isInvalid, monospaced: false)
                .accessibilityLabel(L("Название сервера"))
            if isInvalid {
                Text(NukeroService.invalidNameMessage)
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
    @Bindable var vm: NukeroViewModel
    let server: ServerProfile

    @State private var name: String

    init(vm: NukeroViewModel, server: ServerProfile) {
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

            Divider().overlay(SakugaTheme.divider)

            VStack(alignment: .leading, spacing: 10) {
                ServerNameField(name: $name, placeholder: L("Название"))
                    .onSubmit(save)
                Text(L("Флаг в начале названия (например, 🇩🇪) показывается в списке серверов и в меню."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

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
