import SwiftUI
import AppKit
import NukeroSchema

/// Keep only the newest queued filter while a snapshot is being aggregated.
@MainActor
final class TrafficAggregationQueue {
    private var running = false
    private var pending: (() async -> Void)?
    private var revision: UInt64 = 0

    func submit<Result: Sendable>(_ work: @escaping @Sendable () -> Result,
                                  apply: @escaping @MainActor (Result) -> Void) {
        revision &+= 1
        let request = revision
        pending = { [weak self] in
            let result = await Task.detached(priority: .userInitiated, operation: work).value
            guard self?.revision == request else { return }
            apply(result)
        }
        guard !running else { return }
        running = true
        Task {
            while let next = pending {
                pending = nil
                await next()
            }
            running = false
        }
    }

    func cancel() {
        revision &+= 1
        pending = nil
    }
}

/// Which programs use the network right now and which way they go.
/// One row per program, unfolding to its sites; the route is shown as a badge and changed through the ⋯ menu.
public struct TrafficMonitorView: View {
    @Bindable var vm: NukeroViewModel
    var onOpenApps: () -> Void = {}
    private let monitor = TrafficMonitorService.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.sakugaFX) private var fx
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false
    @AppStorage("trafficShowIPs") private var showIPs: Bool = false
    @AppStorage("trafficHideSystem") private var hideSystem: Bool = false

    static let pageSpace = "trafficPage"
    private static let menuWidth: CGFloat = 320

    @State private var searchText: String = ""
    @State private var selectedFilter: TrafficFilterRoute = .all
    @State private var isHoveringList: Bool = false
    /// Freezes the list for reading; the stream keeps running for the Overview's session ledger.
    @State private var isPaused: Bool = false
    @State private var frozenConnections: [ClashConnection] = []
    @State private var filteredCount: Int = 0
    @State private var hasConnections: Bool = false
    @State private var groups: [AppTrafficGroup] = []
    @State private var aggregation = TrafficAggregationQueue()
    @State private var rates = TrafficRateTracker()
    @State private var expanded: Set<String> = []
    @State private var explained: Set<String> = []
    @State private var showCloseAllAlert: Bool = false
    @State private var undo: UndoOffer? = nil

    @State private var menu: MenuTarget? = nil
    @State private var menuAnchor: TrafficMenuAnchor? = nil
    @State private var menuReveal: CGFloat = 0
    @State private var pageSize: CGSize = .zero
    @State private var headerMoreAnchor = TrafficMenuAnchor(page: .zero, stage: .zero)
    @State private var isWindowVisible: Bool = true
    @State private var isViewAppeared: Bool = false

    public init(vm: NukeroViewModel, onOpenApps: @escaping () -> Void = {}) {
        self.vm = vm
        self.onOpenApps = onOpenApps
    }

    private var calm: Bool { quietMode || reduceMotion }
    private var isFrozen: Bool { isHoveringList || isPaused || menu != nil }

    private enum MenuTarget: Equatable {
        case header
        case app(String)
        case site(app: String, site: String)
    }

    private struct UndoOffer: Equatable {
        let id = UUID()
        let text: String
        let previous: UserRules
        let sections: Set<RulesSection>
    }

    // MARK: - Data

    private func recompute(recordRates: Bool = false) {
        guard isViewAppeared, isWindowVisible else { return }
        let frozen = isFrozen
        let source = frozen ? frozenConnections : monitor.connections
        let sampleTime = Date()
        let filter = selectedFilter
        let query = searchText
        hasConnections = !source.isEmpty
        aggregation.submit {
            let totals = recordRates ? TrafficAppGrouping.totals(of: source) : nil
            let aggregated = TrafficAggregator.aggregate(connections: source, filter: filter, searchQuery: query)
            return (aggregated.filtered.count, TrafficAppGrouping.groups(from: aggregated.grouped), totals)
        } apply: { result in
            if let totals = result.2, !isFrozen {
                rates.record(totals, at: sampleTime)
            }
            filteredCount = result.0
            groups = result.1
        }
    }

    private var visibleGroups: [AppTrafficGroup] {
        hideSystem ? groups.filter { !$0.isSystem } : groups
    }

    private var userDomains: [String] {
        vm.rules.domains.filter(\.enabled).map(\.domain)
    }

    // MARK: - Body

    public var body: some View {
        VStack(spacing: 0) {
            VGPageHeader(
                title: L("Монитор трафика"),
                subtitle: headerSubtitle
            ) {
                HStack(spacing: 8) {
                    VGStatusBadge(liveText, tone: liveTone, showDot: true)

                    SakugaButton(
                        isPaused ? L("Продолжить") : L("Пауза"),
                        systemImage: isPaused ? "play.fill" : "pause.fill",
                        variant: .secondary,
                        impact: .medium,
                        compact: true
                    ) {
                        isPaused.toggle()
                    }

                    SakugaButton(
                        L("Ещё"),
                        systemImage: "ellipsis",
                        variant: .secondary,
                        impact: .light,
                        compact: true,
                        iconOnly: true
                    ) {
                        toggleMenu(.header, anchor: headerMoreAnchor)
                    }
                    .background(
                        GeometryReader { geo in
                            Color.clear
                                .onAppear { headerMoreAnchor = anchor(of: geo) }
                                .onChange(of: geo.frame(in: .named(Self.pageSpace))) { _, _ in
                                    headerMoreAnchor = anchor(of: geo)
                                }
                        }
                    )
                }
            }
            .zIndex(1)

            ScrollView {
                VStack(alignment: .leading, spacing: VGTokens.Spacing.sectionGap) {
                    metricsGrid

                    TrafficHistoryCard(
                        history: TrafficHistoryRecorder.shared.history,
                        servers: vm.servers,
                        revision: TrafficHistoryRecorder.shared.historyRevision
                    )

                    HStack(spacing: 10) {
                        VGSearchField(L("Найти программу или сайт"), text: $searchText)
                            .frame(minWidth: 180)
                        SakugaTabs(
                            items: TrafficFilterRoute.allCases.map { SakugaTabItem(id: $0, title: $0.title) },
                            selection: $selectedFilter,
                            compact: true
                        )
                        .fixedSize()
                    }

                    listSection
                }
                .padding(VGTokens.Spacing.pagePadding)
                .padding(.bottom, undo == nil ? 0 : 56)
            }
            .overlay {
                if menu != nil {
                    // A click anywhere outside the open menu closes it.
                    Color.black.opacity(0.001)
                        .contentShape(Rectangle())
                        .onTapGesture { closeMenu() }
                        .accessibilityHidden(true)
                }
            }
        }
        .coordinateSpace(name: Self.pageSpace)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { pageSize = geo.size }
                    .onChange(of: geo.size) { _, size in pageSize = size }
            }
        )
        .background(SakugaWindowVisibilityProbe(isWindowVisible: $isWindowVisible))
        .overlay(alignment: .topLeading) { menuLayer }
        .overlay(alignment: .bottom) { undoToast }
        .onChange(of: isWindowVisible) { _, visible in
            guard isViewAppeared else { return }
            if visible {
                if let url = vm.status.clashApiUrl, let secret = vm.status.clashApiSecret {
                    monitor.configure(url: url, secret: secret)
                }
                monitor.startMonitoring(owner: "traffic")
                recompute(recordRates: true)
            } else {
                aggregation.cancel()
                monitor.stopMonitoring(owner: "traffic")
            }
        }
        .onAppear {
            isViewAppeared = true
            if isWindowVisible {
                if let url = vm.status.clashApiUrl, let secret = vm.status.clashApiSecret {
                    monitor.configure(url: url, secret: secret)
                }
                monitor.startMonitoring(owner: "traffic")
            }
            recompute(recordRates: true)
        }
        .onDisappear {
            isViewAppeared = false
            aggregation.cancel()
            monitor.stopMonitoring(owner: "traffic")
        }
        .onChange(of: monitor.connectionsVersion) { _, _ in
            guard !isFrozen else { return }
            recompute(recordRates: true)
        }
        .onChange(of: isFrozen) { _, frozen in
            if frozen {
                frozenConnections = monitor.connections
            } else {
                recompute()
            }
        }
        .onChange(of: searchText) { _, _ in recompute() }
        .onChange(of: selectedFilter) { _, _ in recompute() }
        .alert(L("Закрыть все соединения?"), isPresented: $showCloseAllAlert) {
            Button(L("Отмена"), role: .cancel) {}
            Button(L("Разорвать все"), role: .destructive) {
                Task {
                    if await monitor.closeAllConnections() {
                        frozenConnections.removeAll()
                        recompute()
                    }
                }
            }
        } message: {
            Text(L("Все программы переподключатся заново. Открытые загрузки и звонки прервутся."))
        }
    }

    private var headerSubtitle: String {
        if let error = monitor.lastError, !monitor.isConnected {
            return L("Ошибка подключения: %@", "\(error)")
        }
        return L("Какие программы сейчас пользуются интернетом и каким путём")
    }

    private var liveText: String {
        if isPaused { return L("На паузе") }
        return monitor.isConnected ? L("Обновляется вживую") : L("Ожидание")
    }

    private var liveTone: VGStatusBadge.Tone {
        if isPaused || !monitor.isConnected { return .warning }
        return .protected
    }

    // MARK: - Tiles (kept as they were)

    private var metricsGrid: some View {
        TrafficMetricsGrid(filteredCount: filteredCount)
    }

    // MARK: - List

    private var listSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("Нажмите на программу, чтобы увидеть её сайты. ⋯ — изменить путь."))
                Spacer(minLength: 12)
                if isPaused {
                    Label(L("На паузе"), systemImage: "pause.fill")
                } else if isHoveringList {
                    Label(L("Замерло, пока курсор на списке"), systemImage: "pause.fill")
                } else {
                    Text(L("Список замирает, пока курсор на нём"))
                }
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(SakugaTheme.dim)
            .lineLimit(1)

            if !monitor.isConnected && !hasConnections && monitor.lastError == nil {
                VGCard(padding: VGTokens.Spacing.cardPadding) {
                    VGLoadingStateView(
                        L("Подключаемся к туннелю…"),
                        paused: !vm.isProtectionActive || isPaused
                    )
                }
            } else if let err = monitor.lastError, !hasConnections {
                VGErrorBanner(
                    message: L("Не удалось получить список соединений: %@", "\(err)"),
                    retryTitle: L("Повторить")
                ) {
                    monitor.startMonitoring()
                }
            } else if visibleGroups.isEmpty {
                VGCard(padding: VGTokens.Spacing.cardPadding) {
                    VGEmptyStateView(
                        icon: "network.slash",
                        title: searchText.isEmpty ? L("Нет активных соединений") : L("Ничего не найдено"),
                        message: searchText.isEmpty
                            ? L("Сейчас ни одна программа не пользуется интернетом.")
                            : L("Попробуйте другой запрос или фильтр.")
                    )
                }
            } else {
                VGCard(padding: 0) {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(visibleGroups.enumerated()), id: \.element.id) { index, group in
                            if index > 0 {
                                Rectangle().fill(SakugaTheme.divider).frame(height: 1)
                            }
                            TrafficAppRow(
                                group: group,
                                rate: rates.rates[group.id],
                                history: rates.history[group.id] ?? [],
                                isExpanded: expanded.contains(group.id),
                                onToggle: { toggleExpanded(group.id) },
                                onMenu: { toggleMenu(.app(group.id), anchor: $0) }
                            )
                            if expanded.contains(group.id) {
                                sites(of: group)
                            }
                        }
                    }
                }
                .onHover { isHoveringList = $0 }
            }
        }
    }

    private func sites(of group: AppTrafficGroup) -> some View {
        let domains = userDomains
        return LazyVStack(spacing: 0) {
            ForEach(group.sites) { site in
                Rectangle().fill(SakugaTheme.divider.opacity(0.6)).frame(height: 1).padding(.leading, 62)
                TrafficSiteRow(
                    group: group,
                    site: site,
                    reason: reason(for: site, userDomains: domains),
                    showIPs: showIPs,
                    isExplained: explained.contains(site.id),
                    serverName: vm.status.activeServerName,
                    onMenu: { toggleMenu(.site(app: group.id, site: site.id), anchor: $0) }
                )
            }
        }
        .background(SakugaTheme.background.opacity(0.35))
    }

    private func reason(for site: GroupedTrafficEntry, userDomains: [String]) -> TrafficRouteReason {
        TrafficRouteReason.explain(
            rule: site.sampleConnection.rule,
            host: site.destinationHost,
            isProxy: site.isProxy,
            userDomains: userDomains
        )
    }

    private func toggleExpanded(_ id: String) {
        withAnimation(calm ? nil : .snappy(duration: 0.22)) {
            if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
        }
    }

    // MARK: - Menu

    private struct MenuLine: Identifiable {
        enum Kind {
            case header(String)
            case divider
            case item(title: String, leading: SakugaMenuItem.Leading, isCurrent: Bool, isDestructive: Bool, action: () -> Void)
        }
        let id: Int
        let kind: Kind

        var height: CGFloat {
            switch kind {
            case .header: return 26
            case .divider: return 11
            case .item: return 30
            }
        }
    }

    private func anchor(of geo: GeometryProxy) -> TrafficMenuAnchor {
        TrafficMenuAnchor(page: geo.frame(in: .named(Self.pageSpace)), stage: geo.frame(in: .named("sakugaStage")))
    }

    @ViewBuilder
    private var menuLayer: some View {
        if let menu, let anchor = menuAnchor {
            let lines = menuLines(for: menu)
            let height = lines.reduce(CGFloat(12)) { $0 + $1.height }
            let width = Self.menuWidth
            let x = min(max(8, anchor.page.maxX + 4 - width), max(8, pageSize.width - width - 8))
            let below = anchor.page.maxY + 8
            let opensDown = below + height < pageSize.height - 8 || anchor.page.minY - 8 - height < 0
            let y = opensDown ? below : anchor.page.minY - 8 - height
            VStack(alignment: .leading, spacing: 0) {
                ForEach(lines) { line in
                    switch line.kind {
                    case .header(let text):
                        SakugaMenuHeader(text: text)
                    case .divider:
                        SakugaMenuDivider()
                    case .item(let title, let leading, let isCurrent, let isDestructive, let action):
                        SakugaMenuItem(title: title, leading: leading, isCurrent: isCurrent, isDestructive: isDestructive, action: action)
                    }
                }
                Button("") { closeMenu() }
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
            .sakugaMenuCard(width: width, notchTrailing: opensDown ? max(12, x + width - anchor.page.midX - 5.5) : nil)
            .modifier(SakugaScrollUnfurl(progress: menuReveal))
            .offset(x: x, y: y)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L("Действия"))
        }
    }

    private func menuLines(for target: MenuTarget) -> [MenuLine] {
        var lines: [MenuLine.Kind] = []
        switch target {
        case .header:
            lines.append(.item(title: L("Показывать IP-адреса"), leading: showIPs ? .icon("checkmark") : .none, isCurrent: false, isDestructive: false) {
                showIPs.toggle()
                closeMenu()
            })
            lines.append(.item(title: L("Скрывать системные службы"), leading: hideSystem ? .icon("checkmark") : .none, isCurrent: false, isDestructive: false) {
                hideSystem.toggle()
                closeMenu()
            })
            lines.append(.divider)
            lines.append(.item(title: L("Разорвать все соединения…"), leading: .icon("xmark.circle"), isCurrent: false, isDestructive: true) {
                closeMenu { showCloseAllAlert = true }
            })

        case .app(let id):
            guard let group = groups.first(where: { $0.id == id }) else { break }
            if let path = group.processPath, !path.isEmpty {
                let target = RulesStore.canonicalProcessTarget(from: path)
                let current = vm.rules.apps.first { $0.bundlePath == target.path && $0.enabled }?.action
                lines.append(.header(L("%@ — всегда", group.name)))
                for action in [RuleAction.proxy, .direct, .block] {
                    lines.append(.item(title: Self.alwaysTitle(action, site: false), leading: .dot(RuleModeSwitch.tint(action)),
                                       isCurrent: current == action, isDestructive: false) {
                        closeMenu { setAppRule(path: path, action: action, appName: group.name) }
                    })
                }
                lines.append(.divider)
            } else {
                lines.append(.header(group.name))
            }
            lines.append(.item(title: L("Разорвать соединения программы"), leading: .icon("xmark.circle"), isCurrent: false, isDestructive: false) {
                closeMenu { closeConnections(group.connectionIds) }
            })
            if group.processPath?.isEmpty == false {
                lines.append(.item(title: L("Открыть в «Приложениях»"), leading: .icon("arrow.right"), isCurrent: false, isDestructive: false) {
                    closeMenu { onOpenApps() }
                })
            }

        case .site(let appId, let siteId):
            guard let group = groups.first(where: { $0.id == appId }),
                  let site = group.sites.first(where: { $0.id == siteId }) else { break }
            let host = site.destinationHost.lowercased()
            let domain = RulesStore.rootDomain(from: host) ?? host
            if RulesStore.isValidDomainHost(domain) {
                let current = vm.rules.domains.first { $0.domain.caseInsensitiveCompare(domain) == .orderedSame && $0.enabled }?.action
                lines.append(.header(L("%@ — всегда", domain)))
                for action in [RuleAction.proxy, .direct, .block] {
                    lines.append(.item(title: Self.alwaysTitle(action, site: true), leading: .dot(RuleModeSwitch.tint(action)),
                                       isCurrent: current == action, isDestructive: false) {
                        closeMenu { setSiteRule(domain: domain, action: action) }
                    })
                }
                lines.append(.divider)
            } else {
                lines.append(.header(site.destinationHost))
            }
            lines.append(.item(title: L("Почему этим путём?"), leading: .icon("questionmark.circle"), isCurrent: false, isDestructive: false) {
                closeMenu {
                    withAnimation(calm ? nil : .snappy(duration: 0.22)) {
                        if explained.contains(siteId) { explained.remove(siteId) } else { explained.insert(siteId) }
                    }
                }
            })
            lines.append(.item(title: L("Скопировать адрес"), leading: .icon("doc.on.doc"), isCurrent: false, isDestructive: false) {
                closeMenu {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(site.destinationHost, forType: .string)
                    vm.showToast(L("Адрес скопирован"), isError: false)
                }
            })
            lines.append(.item(title: L("Разорвать соединение"), leading: .icon("xmark.circle"), isCurrent: false, isDestructive: false) {
                closeMenu { closeConnections(site.connectionIds) }
            })
        }
        return lines.enumerated().map { MenuLine(id: $0.offset, kind: $0.element) }
    }

    private static func alwaysTitle(_ action: RuleAction, site: Bool) -> String {
        switch action {
        case .proxy: return L("Через туннель")
        case .direct: return L("Напрямую")
        case .block: return site ? L("Заблокировать сайт") : L("Заблокировать программу")
        }
    }

    private func toggleMenu(_ target: MenuTarget, anchor: TrafficMenuAnchor) {
        if menu == target {
            closeMenu()
            return
        }
        menuAnchor = anchor
        menu = target
        guard !calm else {
            menuReveal = 1
            return
        }
        menuReveal = 0
        let t = anchor.stage
        fx?.puff(x: Double(t.midX), y: Double(t.maxY) + 6, n: 3, size: 9, vx: 0, vy: 30, life: 0.2)
        fx?.sfx(.pon, x: Double(t.minX) - 22, y: Double(t.minY) - 4, size: 34, rot: -0.1, life: 0.4)
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { menuReveal = 1 }
        }
    }

    /// Rolls the menu up, then runs `then` (a sheet, alert or rule change waits for the card to leave).
    private func closeMenu(then: (() -> Void)? = nil) {
        guard menu != nil else {
            then?()
            return
        }
        guard !calm else {
            menu = nil
            menuReveal = 0
            then?()
            return
        }
        withAnimation(.easeIn(duration: 0.18)) {
            menuReveal = 0
        } completion: {
            menu = nil
            then?()
        }
    }

    // MARK: - Changes (applied at once, with undo)

    private func setAppRule(path: String, action: RuleAction, appName: String) {
        let previous = vm.rules
        var next = previous
        let target = RulesStore.canonicalProcessTarget(from: path)
        if let index = next.apps.firstIndex(where: { $0.bundlePath == target.path }) {
            next.apps[index].action = action
            next.apps[index].enabled = true
        } else {
            next.apps.append(AppRule(name: target.name, bundlePath: target.path, action: action, enabled: true))
        }
        commit(next, previous: previous, sections: [.apps], text: "\(appName) → \(action.displayName)")
    }

    private func setSiteRule(domain: String, action: RuleAction) {
        let previous = vm.rules
        var next = previous
        if let index = next.domains.firstIndex(where: { $0.domain.caseInsensitiveCompare(domain) == .orderedSame }) {
            next.domains[index].action = action
            next.domains[index].enabled = true
        } else {
            next.domains.append(DomainRule(domain: domain, action: action, enabled: true))
        }
        commit(next, previous: previous, sections: [.sites], text: "\(domain) → \(action.displayName)")
    }

    private func commit(_ next: UserRules, previous: UserRules, sections: Set<RulesSection>, text: String) {
        Task {
            guard await vm.commitRules(next, sections: sections) else { return }
            let offer = UndoOffer(text: text, previous: previous, sections: sections)
            withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { undo = offer }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                withAnimation(.easeOut(duration: 0.2)) {
                    if undo?.id == offer.id { undo = nil }
                }
            }
        }
    }

    @ViewBuilder
    private var undoToast: some View {
        if let undo {
            RuleUndoToast(text: undo.text) {
                let offer = undo
                withAnimation(.easeOut(duration: 0.15)) { self.undo = nil }
                Task { _ = await vm.commitRules(offer.previous, sections: offer.sections) }
            }
        }
    }

    private func closeConnections(_ ids: [String]) {
        let service = monitor
        Task {
            let closed = await withTaskGroup(of: String?.self, returning: Set<String>.self) { group in
                for id in ids {
                    group.addTask { await service.closeConnection(id: id) ? id : nil }
                }
                var result: Set<String> = []
                for await id in group {
                    if let id { result.insert(id) }
                }
                return result
            }
            if !closed.isEmpty {
                frozenConnections.removeAll { closed.contains($0.id) }
                recompute()
            }
        }
    }
}

/// Isolated leaf view for the live speed/totals bar so 1 Hz `/traffic` updates do not
/// trigger a full `TrafficMonitorView` body re-evaluation.
private struct TrafficMetricsGrid: View {
    let filteredCount: Int
    private let monitor = TrafficMonitorService.shared

    var body: some View {
        VGCard(padding: VGTokens.Spacing.cardPaddingCompact) {
            HStack(spacing: 12) {
                metricCard(
                    title: L("Загрузка"),
                    icon: "arrow.down.circle.fill",
                    tint: VGTokens.Colors.accentPrimary,
                    value: VGFormatters.formatSpeed(monitor.downloadSpeed),
                    subtitle: L("Всего: %@", "\(VGFormatters.formatBytes(monitor.downloadTotal))")
                )
                Divider().overlay(SakugaTheme.divider)
                metricCard(
                    title: L("Отдача"),
                    icon: "arrow.up.circle.fill",
                    tint: VGTokens.Colors.accentSecondary,
                    value: VGFormatters.formatSpeed(monitor.uploadSpeed),
                    subtitle: L("Всего: %@", "\(VGFormatters.formatBytes(monitor.uploadTotal))")
                )
                Divider().overlay(SakugaTheme.divider)
                metricCard(
                    title: L("Соединения"),
                    icon: "network",
                    tint: VGTokens.Colors.statusProtected,
                    value: "\(monitor.connections.count)",
                    subtitle: L("Отфильтровано: %@", "\(filteredCount)")
                )
            }
        }
    }

    private func metricCard(title: String, icon: String, tint: Color, value: String, subtitle: String) -> some View {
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
