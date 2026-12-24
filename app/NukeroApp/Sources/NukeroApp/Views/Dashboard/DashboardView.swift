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
    @Environment(\.isWindowVisuallyVisible) private var isWindowVisuallyVisible
    @State private var showingServerPicker: Bool = false
    @State private var isHoveringServer: Bool = false
    @State private var showingTechDetails: Bool = false
    @State private var showingBackups: Bool = false
    /// Width of the page content; drives the two-column layout from the mockup.
    @State private var contentWidth: CGFloat = 0
    private static let sideBySideMinWidth: CGFloat = 700
    private static let factsRowMinWidth: CGFloat = 560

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

                    if feedback.isConfigured && feedback.usageConsent == nil {
                        UsageConsentCard(preview: { feedback.usagePreview() }) { granted in
                            feedback.setUsageConsent(granted)
                            Task { await feedback.sendUsageIfDue() }
                        }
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

                    DashboardSummaryCards(vm: vm)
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
        .sakugaSheet(isPresented: $showingBackups) {
            BackupServersSheet(vm: vm)
        }
    }

    // MARK: - Hero

    private var statusTint: Color {
        vm.isProtectionActive ? VGTokens.Colors.statusProtected
            : ((vm.presentation.unconfirmed || vm.isPauseActive || vm.isTunnelRecovering) ? VGTokens.Colors.statusWarning : VGTokens.Colors.statusDanger)
    }

    private var heroCard: some View {
        let isPaused = vm.presentation == .paused
        let heroIcon = vm.presentation.unconfirmed ? "questionmark.circle.fill" : vm.isProtectionActive
            ? "checkmark.shield.fill"
            : (isPaused ? "pause.circle.fill" : (vm.isTunnelRecovering ? "exclamationmark.shield.fill" : "shield.slash.fill"))
        let heroTitle = vm.presentation.title
        let heroSubtitle = vm.protectionDetail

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
                                if isWindowVisuallyVisible {
                                    TimelineView(.periodic(from: .now, by: 1.0)) { context in
                                        let countdown = VGFormatters.formatCountdown(until: pauseEnd, now: context.date) ?? "00:00"
                                        VGStatusBadge(L("Пауза %@", "\(countdown)"), tone: .warning, showDot: true)
                                    }
                                } else {
                                    let countdown = VGFormatters.formatCountdown(until: pauseEnd, now: Date()) ?? "00:00"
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
                    .disabled(vm.presentation.unconfirmed || vm.isTogglingPause)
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
        .sakugaPopover(isPresented: $showingServerPicker, arrowEdge: .bottom) {
            serverPickerList
        }
    }

    private var serverPickerList: some View {
        VStack(alignment: .leading, spacing: 2) {
            ScrollView {
                LazyVStack(spacing: 2) {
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
            if let start = vm.protectionSessionStart {
                if isWindowVisuallyVisible {
                    TimelineView(.periodic(from: .now, by: 1.0)) { context in
                        Text(VGFormatters.formatElapsed(since: start, now: context.date))
                            .font(VGTokens.Typography.monoBody.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(VGTokens.Colors.textPrimary)
                    }
                } else {
                    Text(VGFormatters.formatElapsed(since: start, now: Date()))
                        .font(VGTokens.Typography.monoBody.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                }
            } else {
                Text("—")
                    .font(VGTokens.Typography.monoBody.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(VGTokens.Colors.textPrimary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Internet

    private var internetCard: some View {
        DashboardInternetCard(
            isProtectionActive: vm.isProtectionActive,
            reduceMotion: reduceMotion
        ) {
            vm.requestedNavigationSection = .traffic
        }
    }

    // MARK: - Security

    private var securityCard: some View {
        VGCard(padding: VGTokens.Spacing.cardPadding) {
            VStack(alignment: .leading, spacing: VGPrimitives.Space.s12) {
                Text(L("Безопасность"))
                    .font(VGTokens.Typography.sectionTitle)
                    .foregroundStyle(VGTokens.Colors.textPrimary)

                auditVerdictRow

                if let groups = vm.lastAudit?.groups, !vm.isRunningAudit {
                    VStack(spacing: VGPrimitives.Space.s4) {
                        ForEach(groups, id: \.group) { auditGroupRow($0) }
                    }
                    .padding(.vertical, VGPrimitives.Space.s4)
                }

                if !downComponents.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: VGPrimitives.Space.s6) {
                        Circle().fill(VGTokens.Colors.statusDanger).frame(width: 8, height: 8).accessibilityHidden(true)
                        Text(L("Сейчас не работает: %@", downComponents.joined(separator: ", ")))
                            .font(VGTokens.Typography.captionStrong)
                            .foregroundStyle(VGTokens.Colors.statusDanger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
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

                HStack(spacing: VGPrimitives.Space.s10) {
                    SakugaButton(
                        vm.failoverBackupOrder == nil ? L("Запасные серверы") : L("Запасные серверы · ваш порядок"),
                        systemImage: "list.number",
                        variant: .secondary,
                        impact: .medium,
                        fullWidth: true,
                        compact: true,
                        opensSheet: true
                    ) {
                        showingBackups = true
                    }
                    .disabled(!vm.isFailoverAvailable || vm.servers.count < 2)
                    .help(L("Выбрать, на какие серверы и в каком порядке переключаться при сбое"))

                    SakugaButton(
                        L("Все проверки"),
                        systemImage: "checklist",
                        variant: .secondary,
                        impact: .medium,
                        fullWidth: true,
                        compact: true
                    ) {
                        showDiagnostics(.audit)
                    }
                    .help(L("Открыть все 16 проверок защиты в «Диагностике»"))
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    /// Components that should run while protection is on but don't (live, unlike the audit).
    private var downComponents: [String] {
        guard vm.isProtectionActive else { return [] }
        var names: [String] = []
        if !vm.status.upstreamProcess.running { names.append(L("движок %@", vm.status.upstreamEngine.title)) }
        if !vm.status.singboxRunning.running { names.append(L("туннель")) }
        if !vm.status.pfEnabled { names.append(L("блокировка без VPN")) }
        if vm.status.netwatchActive == false { names.append(L("сетевой сторож")) }
        return names
    }

    private var auditVerdictRow: some View {
        let verdict = auditVerdict
        return HStack(spacing: VGPrimitives.Space.s12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verdict.title)
                    .font(.system(.title3, design: .rounded, weight: .heavy))
                    .foregroundStyle(verdict.color)
                if vm.lastAudit != nil && isWindowVisuallyVisible {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text(auditCaption(now: context.date))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text(auditCaption(now: Date()))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: VGPrimitives.Space.s8)
            if vm.lastAudit?.verdict == .clean, !vm.isRunningAudit {
                Text(L("ЧИСТО"))
                    .font(.system(.caption, design: .rounded, weight: .black))
                    .foregroundStyle(VGTokens.Colors.statusProtected)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(VGTokens.Colors.statusProtected, lineWidth: 2))
                    .rotationEffect(.degrees(-8))
                    .transition(reduceMotion ? .opacity : .scale(scale: 2.2).combined(with: .opacity))
                    .accessibilityHidden(true)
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
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.55), value: vm.lastAudit?.verdict)
    }

    private var auditVerdict: (title: String, color: Color) {
        if vm.isRunningAudit { return (L("Проверяем защиту…"), VGTokens.Colors.textPrimary) }
        guard let last = vm.lastAudit else { return (L("Проверьте, нет ли утечек"), VGTokens.Colors.textPrimary) }
        switch last.verdict {
        case .clean: return (L("Утечек нет"), VGTokens.Colors.textPrimary)
        case .warnings: return (L("Есть замечания"), VGTokens.Colors.statusWarning)
        case .incomplete: return (L("Проверка не завершена"), VGTokens.Colors.statusWarning)
        case .problem: return (L("Найдена проблема"), VGTokens.Colors.statusDanger)
        case nil: return (L("Проверка утечек"), VGTokens.Colors.textPrimary)
        }
    }

    private func auditCaption(now: Date) -> String {
        if vm.isRunningAudit { return L("16 проверок занимают до 20 секунд. Интернет при этом работает.") }
        guard let last = vm.lastAudit else { return L("16 проверок: kill-switch, DNS, изоляция программ и выход в интернет.") }
        let ago = VGFormatters.formatAgeAgo(seconds: Int(now.timeIntervalSince(last.date)))
        guard let groups = last.groups else {
            return L("Проверено %@ · запустите снова, чтобы увидеть результат по группам", ago)
        }
        let waiting = groups.reduce(0) { $0 + $1.waiting }
        return waiting > 0
            ? L("Проверено %@ · %@ ждут сравнения с вашим IP", ago, "\(waiting)")
            : L("Проверено %@", ago)
    }

    private func auditGroupRow(_ digest: AuditGroupDigest) -> some View {
        let color: Color
        let note: String
        switch digest.status {
        case .passed:
            color = VGTokens.Colors.statusProtected
            note = L("%@ из %@", "\(digest.passed)", "\(digest.applicable)")
        case .waiting:
            color = SakugaTheme.effectLine
            note = L("%@ из %@ · ждёт сравнения", "\(digest.passed)", "\(digest.applicable)")
        case .warning:
            color = VGTokens.Colors.statusWarning
            note = L("%@ из %@ · есть замечания", "\(digest.passed)", "\(digest.applicable)")
        case .failed:
            color = VGTokens.Colors.statusDanger
            note = L("%@ из %@ · проблема", "\(digest.passed)", "\(digest.applicable)")
        }
        return HStack(spacing: VGPrimitives.Space.s8) {
            Group {
                if digest.status == .waiting {
                    Circle().strokeBorder(color, lineWidth: 2)
                } else {
                    Circle().fill(color)
                }
            }
            .frame(width: 9, height: 9)
            .accessibilityHidden(true)
            Text(digest.group.subtitle)
                .font(VGTokens.Typography.body)
                .foregroundStyle(VGTokens.Colors.textPrimary)
                .lineLimit(1)
            Spacer(minLength: VGPrimitives.Space.s8)
            Text(note)
                .font(VGTokens.Typography.caption)
                .foregroundStyle(digest.status == .passed ? VGTokens.Colors.textSecondary : color)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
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

    private var failoverRow: some View {
        HStack(spacing: VGPrimitives.Space.s12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L("Автопереключение"))
                    .font(VGTokens.Typography.bodyEmphasis)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                Text(vm.failoverSummaryText)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: VGPrimitives.Space.s8)
            if vm.preferredServerWhileOnFallback != nil {
                SakugaButton(L("Вернуться"), variant: .secondary, impact: .medium, compact: true) {
                    Task { await vm.returnToPreferredServer() }
                }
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

/// Isolated leaf view for the Overview's «Интернет» card so 1–2 Hz speed and ledger ticks
/// never force a re-render of `DashboardView`. Speed tiles and session spend are further split
/// into separate subviews so 1 Hz speed ticks don't re-diff the session app breakdown.
private struct DashboardInternetCard: View {
    let isProtectionActive: Bool
    let reduceMotion: Bool
    let onOpenTraffic: () -> Void

    var body: some View {
        VGCard(padding: VGTokens.Spacing.cardPadding) {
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

                if isProtectionActive {
                    DashboardSpeedTilesRow()

                    Rectangle().fill(SakugaTheme.divider).frame(height: 1).accessibilityHidden(true)

                    DashboardSessionSpendSection()

                    Spacer(minLength: 0)

                    SakugaButton(
                        L("Все программы и соединения"),
                        systemImage: "chart.bar.xaxis",
                        variant: .secondary,
                        impact: .medium,
                        fullWidth: true,
                        compact: true,
                        action: onOpenTraffic
                    )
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
}

private struct DashboardSpeedTilesRow: View {
    private let monitor = TrafficMonitorService.shared

    var body: some View {
        HStack(spacing: VGPrimitives.Space.s10) {
            speedTile(L("↓ Загрузка"), speed: monitor.downloadSpeed, history: monitor.downloadSpeedHistory, tint: SakugaTheme.primary)
            speedTile(L("↑ Отдача"), speed: monitor.uploadSpeed, history: monitor.uploadSpeedHistory, tint: SakugaTheme.accent)
        }
    }

    private func speedTile(_ title: String, speed: Int64, history: [Int64], tint: Color) -> some View {
        VStack(alignment: .leading, spacing: VGPrimitives.Space.s6) {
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
            Canvas { context, size in
                let totalBars = TrafficSessionLedger.historyLength
                guard totalBars > 0, size.width > 0, size.height > 0 else { return }
                let padCount = max(0, totalBars - history.count)
                let peak = max(history.max() ?? 0, 64 * 1024)
                let spacing: CGFloat = 2
                let barWidth = max(1, (size.width - spacing * CGFloat(totalBars - 1)) / CGFloat(totalBars))
                for index in 0..<totalBars {
                    let value: Int64 = index < padCount ? 0 : history[index - padCount]
                    let h = max(3, size.height * CGFloat(value) / CGFloat(peak))
                    let x = CGFloat(index) * (barWidth + spacing)
                    let rect = CGRect(x: x, y: size.height - h, width: barWidth, height: h)
                    let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)
                    context.fill(path, with: .color(index == totalBars - 1 ? tint : tint.opacity(0.4)))
                }
            }
            .frame(height: 26)
            .accessibilityHidden(true)
        }
        .padding(VGPrimitives.Space.s10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous).fill(SakugaTheme.surface2))
        .accessibilityElement(children: .combine)
    }
}

private struct DashboardSessionSpendSection: View {
    private let monitor = TrafficMonitorService.shared

    private static let shareColors: [Color] = [
        SakugaTheme.primary, SakugaTheme.accent, VGTokens.Colors.statusProtected,
    ]

    var body: some View {
        let ledger = monitor.ledger
        let top = ledger.topApps(3)
        let total = max(1, ledger.sessionTotal)
        VStack(alignment: .leading, spacing: VGPrimitives.Space.s12) {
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
        }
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
}
