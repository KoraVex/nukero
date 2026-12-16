import SwiftUI

public struct DashboardView: View {
    @Bindable var vm: NukeroViewModel
    let showDiagnostics: (DiagnosticsView.SubTab) -> Void
    private let releaseUpdater = GitHubReleaseUpdater.shared
    private let feedback = FeedbackService.shared
    /// Hides the rating card for this session after "Later" without waiting for a re-render of the policy.
    @State private var ratingPromptHandled: Bool = false
    /// Observed so turning warnings off in the menu bar hides the banner at once.
    @AppStorage(SubscriptionAlertNotifier.enabledKey) private var warnAboutSubscriptionExpiry: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingServerPicker: Bool = false
    @State private var isHoveringServer: Bool = false
    @State private var showingTechDetails: Bool = false
    @State private var showingBackups: Bool = false
    /// Width of the page content; drives the two-column layout from the mockup.
    @State private var contentWidth: CGFloat = 0
    private static let sideBySideMinWidth: CGFloat = 700
    private static let factsRowMinWidth: CGFloat = 560
    private let monitor = TrafficMonitorService.shared

    public var body: some View {
        VStack(spacing: 0) {
            VGPageHeader(
                title: L("Обзор"),
                subtitle: L("Подключение и защита")
            ) {
                Button {
                    Task { await vm.refreshStatus(fast: false) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(VGTokens.Typography.iconMedium)
                }
                .buttonStyle(VGIconButtonStyle())
                .help(L("Обновить статус и внешний IP"))
                .accessibilityLabel(L("Обновить статус и внешний IP"))
            }

            ScrollView {
                VStack(alignment: .leading, spacing: VGTokens.Spacing.sectionGap) {
                    BackendSetupCard(vm: vm)

                    heroCard

                    if let conflictMsg = vm.status.conflictSummary {
                        VGErrorBanner(
                            message: vm.isKillSwitchArmed
                                ? L("Обнаружен конфликт маршрутизации во время работы (%@). Отключите Happ или другой VPN, чтобы избежать потери сети.", "\(conflictMsg)")
                                : L("Обнаружен конфликт (%@). Отключите Happ / другой VPN или его системный прокси перед включением.", "\(conflictMsg)"),
                            retryTitle: vm.isKillSwitchArmed ? L("Обновить") : L("Включить принудительно")
                        ) {
                            Task {
                                if vm.isKillSwitchArmed {
                                    await vm.refreshStatus(fast: true)
                                } else {
                                    await vm.toggleProtection(force: true)
                                }
                            }
                        }
                    }

                    if warnAboutSubscriptionExpiry, let alert = vm.activeSubscriptionAlert {
                        VGErrorBanner(
                            message: L("Подписка «%@»: %@", alert.subscription.name, SubscriptionAlertText.message(for: alert.state).joined(separator: " · ")),
                            retryTitle: L("К подпискам"),
                            tone: alert.state.isCritical ? .danger : .warning
                        ) {
                            vm.requestedNavigationSection = .server
                        }
                    }

                    if !feedback.pendingCrashes.isEmpty && !feedback.autoReportsEnabled {
                        FeedbackCrashBanner(
                            crashes: feedback.pendingCrashes,
                            isConfigured: feedback.isConfigured,
                            onSend: { Task { await sendCrashes() } },
                            onAlwaysSend: {
                                feedback.autoReportsEnabled = true
                                Task { await sendCrashes() }
                            },
                            onDismiss: { feedback.dismissPendingCrashes() }
                        )
                    }

                    if !ratingPromptHandled && feedback.shouldPromptForRating(isProtectionActive: vm.isProtectionActive) {
                        FeedbackRatingPromptCard(
                            onRate: {
                                ratingPromptHandled = true
                                vm.showingFeedbackSheet = true
                            },
                            onLater: {
                                ratingPromptHandled = true
                                feedback.postponePrompt()
                            },
                            onNever: {
                                ratingPromptHandled = true
                                feedback.neverAskAgain()
                            }
                        )
                    }

                    ForEach(vm.status.advisoryWarnings, id: \.self) { warning in
                        VGErrorBanner(message: warning, tone: .warning)
                    }

                    if let statusErr = vm.statusError, releaseUpdater.backendInstalled {
                        VGErrorBanner(
                            message: L("Ошибка опроса CLI: %@. Если ошибка повторяется, переустановите системные компоненты в окне «Обновление».", "\(statusErr)"),
                            retryTitle: L("Повторить")
                        ) {
                            Task { await vm.refreshStatus(fast: false) }
                        }
                    }

                    if contentWidth == 0 || contentWidth >= Self.sideBySideMinWidth {
                        HStack(alignment: .top, spacing: VGTokens.Spacing.sectionGap) {
                            internetCard.frame(maxWidth: .infinity, maxHeight: .infinity)
                            securityCard.frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        VStack(spacing: VGTokens.Spacing.sectionGap) {
                            internetCard
                            securityCard
                        }
                    }
                }
                .background(
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { contentWidth = geo.size.width }
                            .onChange(of: geo.size.width) { _, width in contentWidth = width }
                    }
                )
                .padding(VGTokens.Spacing.pagePadding)
            }
        }
        .sheet(isPresented: $showingBackups) {
            BackupServersSheet(vm: vm)
        }
    }

    // MARK: - Hero

    private var statusTint: Color {
        vm.isProtectionActive ? VGTokens.Colors.statusProtected
            : ((vm.isPauseActive || vm.isTunnelRecovering) ? VGTokens.Colors.statusWarning : VGTokens.Colors.statusDanger)
    }

    private var heroCard: some View {
        let isPaused = vm.isPauseActive
        let heroIcon = vm.isProtectionActive
            ? "checkmark.shield.fill"
            : (isPaused ? "pause.circle.fill" : (vm.isTunnelRecovering ? "exclamationmark.shield.fill" : "shield.slash.fill"))
        let heroTitle = vm.isProtectionActive
            ? L("Защита Nukero активна")
            : (isPaused ? L("Пауза для Wi-Fi (Captive Portal)") : (vm.isTunnelRecovering ? L("PF Kill-Switch активен") : L("Защита Nukero отключена")))
        let heroSubtitle = vm.isProtectionActive
            ? L("Туннель работает. Трафик идёт по вашим правилам.")
            : (isPaused
                ? L("Временный режим авторизации Wi-Fi. Песочница GID 888 заблокирована; защита восстановится автоматически.")
                : (vm.isTunnelRecovering
                    ? L("PF Kill-Switch активен — туннель восстанавливается. Прямые утечки заблокированы.")
                    : L("Трафик идёт напрямую. Сетевой фильтр отключён.")))

        return VGCard(padding: VGTokens.Spacing.cardPadding, accentBorder: statusTint) {
            VStack(alignment: .leading, spacing: VGPrimitives.Space.s14) {
                HStack(spacing: VGPrimitives.Space.s14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: VGTokens.Radius.card, style: .continuous)
                            .fill(statusTint.opacity(VGComponentTokens.Badge.fillOpacity))
                            .frame(width: 48, height: 48)
                        Image(systemName: heroIcon)
                            .font(VGTokens.Typography.iconLarge)
                            .foregroundStyle(statusTint)
                    }
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: VGTokens.Spacing.microGap) {
                        HStack(spacing: VGTokens.Spacing.inlineGap) {
                            Text(heroTitle)
                                .font(VGTokens.Typography.sectionTitle)
                                .foregroundStyle(VGTokens.Colors.textPrimary)
                            if let pauseEnd = vm.pauseEndDate, isPaused {
                                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                                    let countdown = VGFormatters.formatCountdown(until: pauseEnd, now: context.date) ?? "00:00"
                                    VGStatusBadge(L("Пауза %@", "\(countdown)"), tone: .warning, showDot: true)
                                }
                            }
                        }
                        Text(heroSubtitle)
                            .font(VGTokens.Typography.body)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: VGPrimitives.Space.s8)

                    if isPaused {
                        SakugaButton(L("Вернуть защиту"), variant: .protected, impact: .high, compact: true) {
                            Task { await vm.resumeFromPauseNow() }
                        }
                        .disabled(vm.isTogglingPause || vm.isTogglingPower)
                    }

                    SakugaToggle(
                        isOn: Binding(
                            get: { vm.isKillSwitchArmed },
                            set: { _ in Task { await vm.toggleProtection() } }
                        ),
                        label: vm.isKillSwitchArmed ? L("Отключить защиту") : L("Включить защиту"),
                        fireImpactBurst: true,
                        scale: 0.85
                    )
                    .disabled(vm.isTogglingPower || vm.isTogglingPause)
                }

                if vm.isTogglingPower {
                    SakugaProgress(label: vm.protectionState == .turningOff ? L("Деактивация туннеля…") : L("Запуск туннеля…"))
                }

                Rectangle().fill(SakugaTheme.divider).frame(height: 1).accessibilityHidden(true)

                if contentWidth == 0 || contentWidth >= Self.factsRowMinWidth {
                    HStack(alignment: .center, spacing: VGPrimitives.Space.s12) {
                        serverPicker
                            .frame(maxWidth: .infinity, alignment: .leading)
                        factDivider
                        exitIpFact
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(minWidth: 200, alignment: .leading)
                        factDivider
                        sessionFact
                            .fixedSize()
                    }
                } else {
                    VStack(alignment: .leading, spacing: VGPrimitives.Space.s10) {
                        serverPicker
                        HStack(spacing: VGPrimitives.Space.s16) {
                            exitIpFact
                            sessionFact
                        }
                    }
                }
            }
        }
    }

    private var factDivider: some View {
        Rectangle().fill(SakugaTheme.divider).frame(width: 1, height: 34).accessibilityHidden(true)
    }

    private func factLabel(_ text: String) -> some View {
        Text(text)
            .font(VGTokens.Typography.caption)
            .foregroundStyle(VGTokens.Colors.textSecondary)
            .lineLimit(1)
    }

    private var serverPicker: some View {
        Button {
            showingServerPicker.toggle()
            if showingServerPicker && !vm.isPingingServers && vm.serverLatencies.isEmpty {
                Task { await vm.pingAllServers(silent: true) }
            }
        } label: {
            HStack(spacing: VGPrimitives.Space.s8) {
                VStack(alignment: .leading, spacing: 2) {
                    factLabel(L("Сервер"))
                    if let server = vm.activeServer {
                        HStack(spacing: VGPrimitives.Space.s6) {
                            Text(server.name)
                                .font(VGTokens.Typography.cardTitle)
                                .foregroundStyle(VGTokens.Colors.textPrimary)
                                .lineLimit(1)
                            Text(server.protocolDisplay)
                                .font(VGTokens.Typography.caption)
                                .foregroundStyle(VGTokens.Colors.textSecondary)
                                .lineLimit(1)
                        }
                    } else {
                        Text(vm.status.activeServerName ?? L("Выбрать сервер"))
                            .font(VGTokens.Typography.cardTitle)
                            .foregroundStyle(VGTokens.Colors.textPrimary)
                            .lineLimit(1)
                    }
                }
                Image(systemName: "chevron.down")
                    .font(VGTokens.Typography.iconSmall)
                    .foregroundStyle(SakugaTheme.accentText)
                    .rotationEffect(.degrees(showingServerPicker ? 180 : 0))
                    .accessibilityHidden(true)
            }
            .padding(.vertical, VGPrimitives.Space.s4)
            .padding(.horizontal, VGPrimitives.Space.s6)
            .background(
                RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous)
                    .fill(isHoveringServer ? SakugaTheme.surface2 : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHoveringServer = $0 }
        .accessibilityLabel(L("Сервер: %@. Сменить", vm.activeServer?.name ?? "—"))
        .popover(isPresented: $showingServerPicker, arrowEdge: .bottom) {
            serverPickerList
        }
    }

    private var serverPickerList: some View {
        VStack(alignment: .leading, spacing: 2) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(vm.servers) { server in
                        let isActive = server.id == vm.activeServer?.id
                        Button {
                            showingServerPicker = false
                            guard !isActive else { return }
                            Task { _ = await vm.activateServer(id: server.id) }
                        } label: {
                            HStack(spacing: VGPrimitives.Space.s10) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(server.name)
                                        .font(VGTokens.Typography.bodyEmphasis)
                                        .foregroundStyle(SakugaTheme.ink)
                                        .lineLimit(1)
                                    Text(server.protocolDisplay)
                                        .font(VGTokens.Typography.caption)
                                        .foregroundStyle(SakugaTheme.dim)
                                }
                                Spacer(minLength: VGPrimitives.Space.s12)
                                pingLabel(for: server.id)
                                if isActive {
                                    Image(systemName: "checkmark")
                                        .font(VGTokens.Typography.captionEmphasis)
                                        .foregroundStyle(SakugaTheme.accentText)
                                        .accessibilityLabel(L("Активный"))
                                }
                            }
                            .padding(.horizontal, VGPrimitives.Space.s10)
                            .frame(height: 42)
                            .background(
                                RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous)
                                    .fill(isActive ? SakugaTheme.surface2 : .clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(vm.activatingServerId != nil)
                    }
                }
            }
            .frame(maxHeight: 320)

            Rectangle().fill(SakugaTheme.divider).frame(height: 1)
            Button {
                showingServerPicker = false
                vm.requestedNavigationSection = .server
            } label: {
                Text(L("Все серверы и подписки →"))
                    .font(VGTokens.Typography.captionEmphasis)
                    .foregroundStyle(SakugaTheme.accentText)
                    .padding(.horizontal, VGPrimitives.Space.s10)
                    .padding(.vertical, VGPrimitives.Space.s6)
            }
            .buttonStyle(.plain)
        }
        .padding(VGPrimitives.Space.s6)
        .frame(width: 360)
        .background(SakugaTheme.card)
    }

    @ViewBuilder
    private func pingLabel(for id: String) -> some View {
        if let ping = vm.serverLatencies[id] {
            let tint = !ping.reachable ? VGTokens.Colors.statusDanger
                : ((ping.latencyMs ?? 999) < 80 ? VGTokens.Colors.statusProtected : VGTokens.Colors.statusWarning)
            HStack(spacing: 5) {
                Text(ping.reachable ? (ping.latencyMs.map { L("%@ мс", "\($0)") } ?? "—") : L("нет ответа"))
                    .font(VGTokens.Typography.monoCaption)
                    .foregroundStyle(SakugaTheme.dim)
                Circle().fill(tint).frame(width: 7, height: 7).accessibilityHidden(true)
            }
        } else if vm.isPingingServers {
            SakugaCompactSpinner()
        }
    }

    private var exitIpFact: some View {
        HStack(spacing: VGPrimitives.Space.s6) {
            VStack(alignment: .leading, spacing: 2) {
                factLabel(exitCity.map { L("Выходной IP · %@", $0) } ?? L("Выходной IP"))
                Text(vm.status.exitIp ?? "—")
                    .font(VGTokens.Typography.monoBody.weight(.semibold))
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .lineLimit(1)
            }
            if let ip = vm.status.exitIp, !ip.isEmpty {
                VGCopyButton(ip, helpText: L("Скопировать выходной IP"))
            }
        }
    }

    /// "Frankfurt am Main, DE (AS… Ltd.)" → "Frankfurt am Main": the row keeps only the city.
    private var exitCity: String? {
        guard let location = vm.status.exitLocation?.trimmingCharacters(in: .whitespaces), !location.isEmpty else { return nil }
        let city = location.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? location
        return city.isEmpty ? location : city
    }

    private var sessionFact: some View {
        VStack(alignment: .leading, spacing: 2) {
            factLabel(L("Сессия"))
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                Text(vm.protectionSessionStart.map { VGFormatters.formatElapsed(since: $0, now: context.date) } ?? "—")
                    .font(VGTokens.Typography.monoBody.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(VGTokens.Colors.textPrimary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Internet

    private static let shareColors: [Color] = [
        SakugaTheme.primary, SakugaTheme.accent, VGTokens.Colors.statusProtected,
    ]

    private var internetCard: some View {
        let ledger = monitor.ledger
        let top = ledger.topApps(3)
        let total = max(1, ledger.sessionTotal)
        return VGCard(padding: VGTokens.Spacing.cardPadding) {
            VStack(alignment: .leading, spacing: VGPrimitives.Space.s12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(L("Интернет"))
                        .font(VGTokens.Typography.sectionTitle)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                    Spacer()
                    Text(L("скорость сейчас"))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }

                if vm.isProtectionActive {
                    HStack(spacing: VGPrimitives.Space.s10) {
                        speedTile(L("↓ Загрузка"), speed: monitor.downloadSpeed, history: ledger.downloadHistory, tint: SakugaTheme.primary)
                        speedTile(L("↑ Отдача"), speed: monitor.uploadSpeed, history: ledger.uploadHistory, tint: SakugaTheme.accent)
                    }

                    Rectangle().fill(SakugaTheme.divider).frame(height: 1).accessibilityHidden(true)

                    HStack(alignment: .firstTextBaseline) {
                        Text(L("За сессию %@", VGFormatters.formatBytes(ledger.sessionTotal)))
                            .font(VGTokens.Typography.bodyEmphasis)
                            .foregroundStyle(VGTokens.Colors.textPrimary)
                        Spacer(minLength: VGPrimitives.Space.s8)
                        Text(L("напрямую по правилам: %@", VGFormatters.formatBytes(ledger.directBytes)))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .lineLimit(1)
                    }

                    GeometryReader { geo in
                        HStack(spacing: 2) {
                            ForEach(Array(top.apps.enumerated()), id: \.element.id) { index, app in
                                Rectangle()
                                    .fill(Self.shareColors[index % Self.shareColors.count])
                                    .frame(width: max(3, geo.size.width * CGFloat(app.bytes) / CGFloat(total)))
                            }
                            Rectangle().fill(SakugaTheme.softShadow)
                        }
                    }
                    .frame(height: 10)
                    .clipShape(Capsule(style: .continuous))
                    .accessibilityHidden(true)

                    VStack(spacing: VGPrimitives.Space.s4) {
                        ForEach(Array(top.apps.enumerated()), id: \.element.id) { index, app in
                            shareRow(app.name, bytes: app.bytes, color: Self.shareColors[index % Self.shareColors.count])
                        }
                        shareRow(top.apps.isEmpty ? L("Весь трафик") : L("Остальные"), bytes: top.rest, color: SakugaTheme.softShadow)
                    }
                    .help(L("Приложения считаются, пока окно Nukero открыто; остальное попадает в «Остальные»."))

                    Button {
                        vm.requestedNavigationSection = .traffic
                    } label: {
                        Text(L("Все приложения и соединения →"))
                            .font(VGTokens.Typography.captionEmphasis)
                            .foregroundStyle(SakugaTheme.accentText)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(L("Включите защиту, чтобы видеть скорость и трафик по приложениям."))
                        .font(VGTokens.Typography.body)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    private func speedTile(_ title: String, speed: Int64, history: [Int64], tint: Color) -> some View {
        let samples = Array(repeating: Int64(0), count: max(0, TrafficSessionLedger.historyLength - history.count)) + history
        let peak = max(samples.max() ?? 0, 64 * 1024)
        return VStack(alignment: .leading, spacing: VGPrimitives.Space.s6) {
            Text(title)
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(VGFormatters.formatMbps(speed))
                    .font(.system(.title2, design: .monospaced, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .contentTransition(.numericText())
                Text(L("Мбит/с"))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(Array(samples.enumerated()), id: \.offset) { index, value in
                    Capsule(style: .continuous)
                        .fill(index == samples.count - 1 ? tint : tint.opacity(0.4))
                        .frame(height: max(3, 26 * CGFloat(value) / CGFloat(peak)))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 26, alignment: .bottom)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: history)
            .accessibilityHidden(true)
        }
        .padding(VGPrimitives.Space.s10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous).fill(SakugaTheme.surface2))
        .accessibilityElement(children: .combine)
    }

    private func shareRow(_ name: String, bytes: Int64, color: Color) -> some View {
        HStack(spacing: VGPrimitives.Space.s8) {
            RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(color).frame(width: 9, height: 9)
                .accessibilityHidden(true)
            Text(name)
                .font(VGTokens.Typography.body)
                .foregroundStyle(VGTokens.Colors.textPrimary)
                .lineLimit(1)
            Spacer(minLength: VGPrimitives.Space.s8)
            Text(VGFormatters.formatBytes(bytes))
                .font(VGTokens.Typography.monoCaption)
                .foregroundStyle(VGTokens.Colors.textSecondary)
        }
    }

    // MARK: - Security

    private var securityCard: some View {
        VGCard(padding: VGTokens.Spacing.cardPadding) {
            VStack(alignment: .leading, spacing: VGPrimitives.Space.s12) {
                Text(L("Безопасность"))
                    .font(VGTokens.Typography.sectionTitle)
                    .foregroundStyle(VGTokens.Colors.textPrimary)

                auditRow

                Rectangle().fill(SakugaTheme.divider).frame(height: 1).accessibilityHidden(true)

                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                          alignment: .leading, spacing: VGPrimitives.Space.s8) {
                    componentDot(L("Движок %@", vm.status.upstreamEngine.title), ok: vm.status.upstreamProcess.running)
                    componentDot(L("Туннель"), ok: vm.status.singboxRunning.running)
                    componentDot(L("Kill-switch"), ok: vm.status.pfEnabled && !vm.isPauseActive)
                    componentDot(L("Сетевой сторож"), ok: vm.status.netwatchActive == true)
                }

                DisclosureGroup(isExpanded: $showingTechDetails) {
                    VStack(spacing: VGPrimitives.Space.s4) {
                        ForEach(techRows, id: \.0) { label, value in
                            VGKeyValueRow(label, value: value)
                        }
                    }
                    .padding(.top, VGPrimitives.Space.s6)
                } label: {
                    Text(L("Технические детали"))
                        .font(VGTokens.Typography.captionEmphasis)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
                .disclosureGroupStyle(SakugaDisclosureStyle())

                Rectangle().fill(SakugaTheme.divider).frame(height: 1).accessibilityHidden(true)

                failoverRow

                Spacer(minLength: 0)

                SakugaButton(
                    vm.failoverBackupOrder == nil ? L("Запасные серверы") : L("Запасные серверы · ваш порядок"),
                    systemImage: "list.number",
                    variant: .secondary,
                    impact: .medium,
                    fullWidth: true,
                    compact: true
                ) {
                    showingBackups = true
                }
                .disabled(!vm.isFailoverAvailable || vm.servers.count < 2)
                .help(L("Выбрать, на какие серверы и в каком порядке переключаться при сбое"))
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    private var auditRow: some View {
        HStack(spacing: VGPrimitives.Space.s12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L("Проверка утечек"))
                    .font(VGTokens.Typography.bodyEmphasis)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(auditCaption(now: context.date))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(auditTint)
                }
            }
            Spacer(minLength: VGPrimitives.Space.s8)
            if let report = vm.auditReport, report.passed, !vm.isRunningAudit {
                Text(L("ЧИСТО"))
                    .font(.system(.caption, design: .rounded, weight: .black))
                    .foregroundStyle(VGTokens.Colors.statusProtected)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(VGTokens.Colors.statusProtected, lineWidth: 2))
                    .rotationEffect(.degrees(-8))
                    .transition(reduceMotion ? .opacity : .scale(scale: 2.2).combined(with: .opacity))
            } else if let report = vm.auditReport, !report.passed, !vm.isRunningAudit {
                Button(L("Подробнее")) { showDiagnostics(.audit) }
                    .buttonStyle(.plain)
                    .font(VGTokens.Typography.captionEmphasis)
                    .foregroundStyle(SakugaTheme.accentText)
            }
            SakugaButton(
                vm.isRunningAudit ? L("Проверяю…") : L("Проверить"),
                variant: .primary,
                impact: .high,
                compact: true,
                isLoading: vm.isRunningAudit
            ) {
                Task { await vm.runSecurityAudit() }
            }
            .disabled(vm.isRunningAudit)
        }
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.55), value: vm.auditReport?.passed)
    }

    private var auditTint: Color {
        guard let last = vm.lastAudit, !vm.isRunningAudit else { return VGTokens.Colors.textSecondary }
        return last.passed ? VGTokens.Colors.textSecondary : VGTokens.Colors.statusWarning
    }

    private func auditCaption(now: Date) -> String {
        if vm.isRunningAudit { return L("Проверяю туннель, DNS и фильтр…") }
        guard let last = vm.lastAudit else { return L("Ещё не проверяли · 16 проверок туннеля, DNS и фильтра") }
        let ago = VGFormatters.formatAgeAgo(seconds: Int(now.timeIntervalSince(last.date)))
        return L("%@ · пройдено %@ из %@", ago, "\(last.passedCount)", "\(last.total)")
    }

    private func componentDot(_ name: String, ok: Bool) -> some View {
        HStack(spacing: VGPrimitives.Space.s6) {
            Circle()
                .fill(ok ? VGTokens.Colors.statusProtected : VGTokens.Colors.statusDanger)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(name)
                .font(VGTokens.Typography.body)
                .foregroundStyle(VGTokens.Colors.textPrimary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(ok ? L("работает") : L("не работает"))
    }

    private var techRows: [(String, String)] {
        let engine = vm.status.upstreamEngine
        let upstream = vm.status.upstreamProcess
        var rows: [(String, String)] = [
            (engine == .amneziaWG ? "nukero-awg" : "nukero-xray",
             "PID \(VGFormatters.formatPID(upstream.pid)) · GID 889"),
            ("sing-box", "\(vm.status.utunInterface ?? "utun99") · PID \(VGFormatters.formatPID(vm.status.singboxRunning.pid)) · GID 890"),
            ("PF", L("%@ правил · %@ блок.", "\(vm.status.pfRulesCount)", "\(vm.status.pfBlockedPackets)")),
            (L("Прокси"), "127.0.0.1:18088 / 18089"),
            (L("Входной релей"), vm.status.relayIp ?? "—"),
            (L("Прямые исключения"), DirectExceptions.summary(for: vm.rules).text),
        ]
        if let handshake = vm.status.upstream?.handshakeDescription {
            rows.append((L("Сессия"), handshake))
        }
        return rows
    }

    private var nextBackup: ServerProfile? {
        FailoverPreview.next(
            servers: vm.servers,
            activeId: vm.activeServer?.id,
            latencies: vm.serverLatencies,
            order: vm.failoverBackupOrder,
            excluded: vm.failoverExcluded
        )
    }

    private var failoverCaption: String {
        guard vm.isFailoverAvailable else { return L("Статус автопереключения недоступен") }
        guard vm.autoFailoverEnabled else { return L("Выключено: при сбое сервера интернет пропадёт") }
        if let preferred = vm.preferredServerWhileOnFallback {
            return L("Сейчас на запасном; вернёмся на %@", preferred.name)
        }
        if let backup = nextBackup {
            return vm.failoverBackupOrder == nil
                ? L("При сбое — на %@ (выбран автоматически)", backup.name)
                : L("При сбое — на %@ (ваш порядок)", backup.name)
        }
        return L("При сбое Nukero сам выберет рабочий сервер")
    }

    private var failoverRow: some View {
        HStack(spacing: VGPrimitives.Space.s12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L("Автопереключение"))
                    .font(VGTokens.Typography.bodyEmphasis)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                Text(failoverCaption)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: VGPrimitives.Space.s8)
            if vm.preferredServerWhileOnFallback != nil {
                Button(L("Вернуться")) { Task { await vm.returnToPreferredServer() } }
                    .buttonStyle(.plain)
                    .font(VGTokens.Typography.captionEmphasis)
                    .foregroundStyle(SakugaTheme.accentText)
            }
            SakugaCompactToggle(
                isOn: Binding(get: { vm.autoFailoverEnabled }, set: { on in Task { await vm.setAutoFailover(on) } }),
                label: L("Автопереключение")
            )
            .disabled(!vm.isFailoverAvailable || vm.isSavingFailoverSetting)
        }
    }

    private func sendCrashes() async {
        let count = feedback.pendingCrashes.count
        await feedback.sendPendingCrashes()
        if feedback.pendingCrashes.isEmpty {
            vm.showToast(L("Отчёт о сбое отправлен (%@). Спасибо!", "\(count)"), isError: false)
        } else {
            vm.showToast(L("Не удалось отправить отчёт о сбое, повторю позже."), isError: false)
        }
    }
}
