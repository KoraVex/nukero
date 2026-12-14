import SwiftUI
import AppKit

public struct TrafficMonitorView: View {
    @Bindable var vm: VPNGuardViewModel
    private let monitor = TrafficMonitorService.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var searchText: String = ""
    @State private var selectedFilter: TrafficFilterRoute = .all
    @State private var groupByProcessAndHost: Bool = true
    @State private var connectionToClose: ClashConnection? = nil
    @State private var inspectedConnection: ClashConnection? = nil
    @State private var showCloseAllAlert: Bool = false
    @State private var isHoveringList: Bool = false
    @State private var frozenConnections: [ClashConnection] = []
    @State private var cachedFilteredConnections: [ClashConnection] = []
    @State private var cachedGroupedEntries: [GroupedTrafficEntry] = []
    @State private var aggregationTask: Task<Void, Never>? = nil

    public init(vm: VPNGuardViewModel) {
        self.vm = vm
    }

    private func recomputeConnectionLists() {
        let source = isHoveringList ? frozenConnections : monitor.connections
        let filter = selectedFilter
        let query = searchText
        aggregationTask?.cancel()
        aggregationTask = Task {
            let result = await TrafficAggregator.aggregateAsync(
                connections: source,
                filter: filter,
                searchQuery: query
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                cachedFilteredConnections = result.filtered
                cachedGroupedEntries = result.grouped
            }
        }
    }

    private var headerSubtitle: String {
        if monitor.isConnected {
            return L("Clash API подключён (127.0.0.1:9090)")
        } else if let error = monitor.lastError {
            return L("Ошибка подключения: %@", "\(error)")
        }
        return L("Ожидание запуска sing-box…")
    }

    public var body: some View {
        VStack(spacing: 0) {
            VGPageHeader(
                title: L("Монитор трафика"),
                subtitle: headerSubtitle
            ) {
                HStack(spacing: 8) {
                    VGStatusBadge(
                        monitor.isConnected ? L("Подключено") : L("Ожидание"),
                        tone: monitor.isConnected ? .protected : .warning,
                        showDot: true
                    )

                    SakugaButton(
                        monitor.isMonitoring ? L("Пауза") : L("Возобновить"),
                        systemImage: monitor.isMonitoring ? "pause.fill" : "play.fill",
                        variant: .secondary,
                        impact: .medium,
                        compact: true
                    ) {
                        if monitor.isMonitoring {
                            monitor.stopMonitoring()
                        } else {
                            monitor.startMonitoring()
                        }
                    }

                    SakugaButton(
                        L("Разорвать все"),
                        systemImage: "xmark.circle",
                        variant: .danger,
                        impact: .medium,
                        compact: true
                    ) {
                        showCloseAllAlert = true
                    }
                    .disabled(monitor.connections.isEmpty)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: VGTokens.Spacing.sectionGap) {
                    metricsGrid

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            VGSearchField(L("Поиск по процессу, домену или IP…"), text: $searchText)
                                .frame(minWidth: 180)

                            SakugaTabs(
                                items: TrafficFilterRoute.allCases.map { SakugaTabItem(id: $0, title: $0.title) },
                                selection: $selectedFilter,
                                compact: true
                            )
                            .fixedSize()

                            groupToggleButton
                                .fixedSize()
                        }

                        VStack(alignment: .leading, spacing: VGTokens.Spacing.inlineGap) {
                            VGSearchField(L("Поиск по процессу, домену или IP…"), text: $searchText)

                            HStack(spacing: VGTokens.Spacing.inlineGap) {
                                SakugaTabs(
                                    items: TrafficFilterRoute.allCases.map { SakugaTabItem(id: $0, title: $0.title) },
                                    selection: $selectedFilter,
                                    compact: true
                                )
                                .fixedSize()

                                Spacer(minLength: VGTokens.Spacing.inlineGap)

                                groupToggleButton
                                    .fixedSize()
                            }
                        }
                    }

                    connectionsSection
                }
                .padding(VGTokens.Spacing.pagePadding)
            }
        }
        .onAppear {
            if let url = vm.status.clashApiUrl, let secret = vm.status.clashApiSecret {
                monitor.configure(url: url, secret: secret)
            }
            monitor.startMonitoring()
            recomputeConnectionLists()
        }
        .onDisappear {
            aggregationTask?.cancel()
            aggregationTask = nil
            monitor.stopMonitoring()
        }
        .onChange(of: monitor.connectionsVersion) { _, _ in
            if !isHoveringList {
                recomputeConnectionLists()
            }
        }
        .onChange(of: searchText) { _, _ in
            recomputeConnectionLists()
        }
        .onChange(of: selectedFilter) { _, _ in
            recomputeConnectionLists()
        }
        .onChange(of: isHoveringList) { _, _ in
            recomputeConnectionLists()
        }
        .alert(L("Закрыть соединение?"), isPresented: Binding(
            get: { connectionToClose != nil },
            set: { if !$0 { connectionToClose = nil } }
        )) {
            Button(L("Отмена"), role: .cancel) {
                connectionToClose = nil
            }
            Button(L("Закрыть"), role: .destructive) {
                if let conn = connectionToClose {
                    let targetId = conn.id
                    Task {
                        if await monitor.closeConnection(id: targetId) {
                            frozenConnections.removeAll { $0.id == targetId }
                            recomputeConnectionLists()
                        }
                    }
                }
                connectionToClose = nil
            }
        } message: {
            if let conn = connectionToClose {
                Text(L("Разорвать соединение процесса %@ с %@?", "\(conn.processName)", "\(conn.destinationDisplay)"))
            }
        }
        .alert(L("Закрыть все соединения?"), isPresented: $showCloseAllAlert) {
            Button(L("Отмена"), role: .cancel) {}
            Button(L("Закрыть все"), role: .destructive) {
                Task {
                    if await monitor.closeAllConnections() {
                        frozenConnections.removeAll()
                        recomputeConnectionLists()
                    }
                }
            }
        } message: {
            Text(L("Это действие принудительно разорвёт все текущие сетевые сессии, проходящие через sing-box."))
        }
        .sheet(item: $inspectedConnection) { snapshot in
            TrafficConnectionInspectorSheet(
                monitor: monitor,
                snapshot: snapshot,
                engine: vm.status.upstreamEngine,
                onDismiss: { inspectedConnection = nil }
            )
        }
    }

    private var groupToggleButton: some View {
        Button {
            withAnimation(VGTokens.Motion.snappy(reduceMotion: reduceMotion)) {
                groupByProcessAndHost.toggle()
            }
        } label: {
            HStack(spacing: VGPrimitives.Space.s6) {
                Image(systemName: "square.stack.3d.up")
                    .font(VGTokens.Typography.caption)
                    .accessibilityHidden(true)
                Text(L("Группировать"))
                    .font(VGTokens.Typography.captionEmphasis)
            }
            .foregroundStyle(groupByProcessAndHost ? VGTokens.Colors.textPrimary : VGTokens.Colors.textSecondary)
            .padding(.horizontal, VGPrimitives.Space.s10)
            .padding(.vertical, VGPrimitives.Space.s6)
        }
        .buttonStyle(VGSurfaceButtonStyle(isHighlighted: groupByProcessAndHost, highlightTint: VGTokens.Colors.accentPrimary))
        .help(L("Группировать повторяющиеся потоки по приложению и домену"))
    }

    private var metricsGrid: some View {
        Grid(horizontalSpacing: 14, verticalSpacing: 14) {
            GridRow {
                metricCard(
                    title: L("Загрузка"),
                    icon: "arrow.down.circle.fill",
                    tint: VGTokens.Colors.accentPrimary,
                    value: VGFormatters.formatSpeed(monitor.downloadSpeed),
                    subtitle: L("Всего: %@", "\(VGFormatters.formatBytes(monitor.downloadTotal))")
                )

                metricCard(
                    title: L("Отдача"),
                    icon: "arrow.up.circle.fill",
                    tint: VGTokens.Colors.accentSecondary,
                    value: VGFormatters.formatSpeed(monitor.uploadSpeed),
                    subtitle: L("Всего: %@", "\(VGFormatters.formatBytes(monitor.uploadTotal))")
                )

                metricCard(
                    title: L("Соединения"),
                    icon: "network",
                    tint: VGTokens.Colors.statusProtected,
                    value: "\(monitor.connections.count)",
                    subtitle: L("Отфильтровано: %@", "\(cachedFilteredConnections.count)")
                )
            }
        }
    }

    private func metricCard(title: String, icon: String, tint: Color, value: String, subtitle: String) -> some View {
        VGCard(padding: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(VGTokens.Typography.iconMedium)
                        .foregroundStyle(tint)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(VGTokens.Typography.captionEmphasis)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                    Spacer()
                }

                Text(value)
                    .font(VGTokens.Typography.metricCompact)
                    .monospacedDigit()
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .lineLimit(1)

                Text(subtitle)
                    .font(VGTokens.Typography.caption)
                    .monospacedDigit()
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var connectionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VGSectionHeader(
                groupByProcessAndHost
                    ? L("Группы соединений (%@ из %@)", "\(cachedGroupedEntries.count)", "\(cachedFilteredConnections.count)")
                    : L("Активные сессии (%@)", "\(cachedFilteredConnections.count)")
            ) {
                if isHoveringList {
                    VGStatusBadge(L("Пауза при наведении"), tone: .warning, showDot: true)
                } else {
                    Text(L("Правый клик или переключатель Туннель/Напрямую — правило в 1 клик"))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
            }

            if !monitor.isConnected && monitor.connections.isEmpty && monitor.lastError == nil {
                VGCard(padding: VGTokens.Spacing.cardPadding) {
                    VGLoadingStateView(
                        L("Подключение к Clash API (sing-box)…"),
                        paused: !vm.isProtectionActive || !monitor.isMonitoring
                    )
                }
            } else if let err = monitor.lastError, monitor.connections.isEmpty {
                VGErrorBanner(
                    message: L("Ошибка подключения к Clash API: %@", "\(err)"),
                    retryTitle: L("Повторить")
                ) {
                    monitor.startMonitoring()
                }
            } else if cachedFilteredConnections.isEmpty {
                VGCard(padding: VGTokens.Spacing.cardPadding) {
                    VGEmptyStateView(
                        icon: "network.slash",
                        title: searchText.isEmpty ? L("Нет активных соединений") : L("Ничего не найдено"),
                        message: searchText.isEmpty
                            ? L("Все сетевые сессии завершены или sing-box находится в режиме ожидания.")
                            : L("Попробуйте изменить поисковый запрос или фильтр маршрутизации.")
                    )
                }
            } else {
                VGCard(padding: 0) {
                    LazyVStack(spacing: 0) {
                        if groupByProcessAndHost {
                            ForEach(Array(cachedGroupedEntries.enumerated()), id: \.element.id) { index, entry in
                                TrafficGroupedConnectionRow(
                                    vm: vm,
                                    entry: entry,
                                    onInspect: { inspectedConnection = $0 },
                                    onCloseGroup: { ids in closeGroupConnections(ids) }
                                )
                                if index < cachedGroupedEntries.count - 1 {
                                    Divider().opacity(0.45)
                                }
                            }
                        } else {
                            ForEach(Array(cachedFilteredConnections.enumerated()), id: \.element.id) { index, conn in
                                TrafficSingleConnectionRow(
                                    vm: vm,
                                    conn: conn,
                                    onInspect: { inspectedConnection = $0 },
                                    onClose: { connectionToClose = $0 }
                                )
                                if index < cachedFilteredConnections.count - 1 {
                                    Divider().opacity(0.45)
                                }
                            }
                        }
                    }
                }
                .onHover { hovering in
                    if hovering {
                        frozenConnections = monitor.connections
                    }
                    isHoveringList = hovering
                }
            }
        }
    }

    private func closeGroupConnections(_ ids: [String]) {
        let service = monitor
        Task {
            let closedIds = await withTaskGroup(of: String?.self, returning: Set<String>.self) { group in
                for id in ids {
                    group.addTask {
                        let ok = await service.closeConnection(id: id)
                        return ok ? id : nil
                    }
                }
                var result: Set<String> = []
                for await closedId in group {
                    if let closedId {
                        result.insert(closedId)
                    }
                }
                return result
            }
            if !closedIds.isEmpty {
                frozenConnections.removeAll { closedIds.contains($0.id) }
                recomputeConnectionLists()
            }
        }
    }
}
