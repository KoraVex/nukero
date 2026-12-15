import SwiftUI

public struct DashboardView: View {
    @Bindable var vm: VPNGuardViewModel
    private let releaseUpdater = GitHubReleaseUpdater.shared
    private let feedback = FeedbackService.shared
    /// Hides the rating card for this session after "Later" without waiting for a re-render of the policy.
    @State private var ratingPromptHandled: Bool = false
    /// Observed so turning warnings off in the menu bar hides the banner at once.
    @AppStorage(SubscriptionAlertNotifier.enabledKey) private var warnAboutSubscriptionExpiry: Bool = true

    public var body: some View {
        VStack(spacing: 0) {
            VGPageHeader(
                title: L("Обзор"),
                subtitle: L("Состояние изоляции трафика, демонов и проверка утечек")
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

                    heroStatusCard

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

                    VStack(alignment: .leading, spacing: 12) {
                        VGSectionHeader(L("Компоненты безопасности"))

                        Grid(horizontalSpacing: 14, verticalSpacing: 14) {
                            GridRow {
                                upstreamDaemonCard

                                daemonCard(
                                    title: "vpnguard-singbox",
                                    subtitle: "TUN gVisor • GID 890",
                                    isRunning: vm.status.singboxRunning.running,
                                    icon: "network.badge.shield.half.filled",
                                    iconTint: VGTokens.Colors.accentPrimary,
                                    details: [
                                        ("PID", VGFormatters.formatPID(vm.status.singboxRunning.pid)),
                                        (L("Интерфейс"), vm.status.utunInterface ?? "utun99"),
                                        (L("IP-адресация"), "172.19.0.1/30"),
                                        (L("Стек"), "gVisor (Hijack-DNS)")
                                    ]
                                )
                            }

                            GridRow {
                                daemonCard(
                                    title: "PF Kill-Switch",
                                    subtitle: "XNU Packet Filter Fail-Closed",
                                    isRunning: vm.status.pfEnabled && !vm.isPauseActive,
                                    icon: "lock.shield",
                                    iconTint: vm.isPauseActive
                                        ? VGTokens.Colors.statusWarning
                                        : (vm.status.pfEnabled ? VGTokens.Colors.statusProtected : VGTokens.Colors.statusDanger),
                                    details: [
                                        (L("Статус PF"), vm.isPauseActive ? L("Пауза (Captive)") : (vm.status.pfEnabled ? L("Включён") : L("Отключён"))),
                                        (L("Правил в анкоре"), "\(vm.status.pfRulesCount)"),
                                        (L("Заблокировано"), L("%@ пак.", "\(vm.status.pfBlockedPackets)")),
                                        (L("Изоляция"), "Dual-GID 889 / 890"),
                                        ("NetWatch", vm.status.netwatchActive == true ? L("Активен") : (vm.status.netwatchActive == false ? L("Остановлен") : "—"))
                                    ]
                                )

                                daemonCard(
                                    title: L("Выходной туннель"),
                                    subtitle: "Egress & DNS Posture",
                                    isRunning: vm.isProtectionActive && vm.status.exitIp != nil,
                                    icon: "globe.americas.fill",
                                    iconTint: VGTokens.Colors.statusProtected,
                                    details: [
                                        (L("Выходной IP"), vm.status.exitIp ?? "—"),
                                        (L("Локация"), vm.status.exitLocation ?? "—"),
                                        (L("Утечка РФ"), vm.isProtectionActive ? L("Исключена") : L("Не защищено")),
                                        (L("DNS-резолв"), "1.1.1.1 Remote DoH")
                                    ]
                                )
                            }
                        }
                    }

                    auditSection
                }
                .padding(VGTokens.Spacing.pagePadding)
            }
        }
    }

    // MARK: - Hero Status Card
    private var heroStatusCard: some View {
        let isPaused = vm.isPauseActive
        let statusTint = vm.isProtectionActive
            ? VGTokens.Colors.statusProtected
            : ((isPaused || vm.isTunnelRecovering) ? VGTokens.Colors.statusWarning : VGTokens.Colors.statusDanger)
        let heroIcon = vm.isProtectionActive
            ? "checkmark.shield.fill"
            : (isPaused ? "pause.circle.fill" : (vm.isTunnelRecovering ? "exclamationmark.shield.fill" : "shield.slash.fill"))
        let heroTitle = vm.isProtectionActive
            ? L("Защита VPNGuard активна")
            : (isPaused ? L("Пауза для Wi-Fi (Captive Portal)") : (vm.isTunnelRecovering ? L("PF Kill-Switch активен") : L("Защита VPNGuard отключена")))
        let heroSubtitle = vm.isProtectionActive
            ? L("Весь трафик и DNS идут через защищённый туннель")
            : (isPaused
                ? L("Временный режим авторизации Wi-Fi. Песочница GID 888 заблокирована; защита восстановится автоматически.")
                : (vm.isTunnelRecovering
                    ? L("PF Kill-Switch активен — туннель восстанавливается. Прямые утечки заблокированы.")
                    : L("Сетевой фильтр деактивирован. Прямой доступ разрешён (режим Captive Portal).")))

        return VGCard(
            padding: VGTokens.Spacing.cardPadding,
            accentBorder: statusTint.opacity(0.28)
        ) {
            VStack(spacing: VGPrimitives.Space.s14) {
                HStack(spacing: VGTokens.Spacing.cardPadding) {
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
                            } else {
                                VGStatusBadge(
                                    vm.isProtectionActive ? L("Активен") : (isPaused ? L("Пауза") : (vm.isTunnelRecovering ? L("Восстановление") : L("Отключён"))),
                                    tone: vm.isProtectionActive ? .protected : ((isPaused || vm.isTunnelRecovering) ? .warning : .danger),
                                    showDot: true
                                )
                                .help(L("Технические детали: Dual-GID изоляция (888 / 889 / 890) и PF Kill-Switch"))
                            }
                        }

                        Text(heroSubtitle)
                            .font(VGTokens.Typography.body)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                    }

                    Spacer()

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

                Divider().opacity(0.5)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: VGTokens.Spacing.sectionGap) {
                        summaryMetric(
                            label: L("Сервер"),
                            value: vm.activeServer?.name ?? vm.status.activeServerName ?? "—"
                        )

                        Divider().frame(height: 22).opacity(0.5)

                        HStack(spacing: VGPrimitives.Space.s6) {
                            summaryMetric(
                                label: L("Выходной IP"),
                                value: vm.status.exitIp ?? "—",
                                monospaced: true
                            )
                            if let ip = vm.status.exitIp, !ip.isEmpty {
                                VGCopyButton(ip, helpText: L("Скопировать выходной IP"))
                            }
                        }

                        Spacer()
                    }

                    VStack(alignment: .leading, spacing: VGTokens.Spacing.inlineGap) {
                        summaryMetric(
                            label: L("Сервер"),
                            value: vm.activeServer?.name ?? vm.status.activeServerName ?? "—"
                        )
                        HStack(spacing: VGPrimitives.Space.s6) {
                            summaryMetric(
                                label: L("Выходной IP"),
                                value: vm.status.exitIp ?? "—",
                                monospaced: true
                            )
                            if let ip = vm.status.exitIp, !ip.isEmpty {
                                VGCopyButton(ip, helpText: L("Скопировать выходной IP"))
                            }
                        }
                    }
                }
            }
        }
    }

    private func summaryMetric(label: String, value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: VGPrimitives.Space.s2) {
            Text(label)
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)
            Text(value)
                .font(monospaced ? VGTokens.Typography.monoBody.weight(.semibold) : VGTokens.Typography.cardTitle)
                .monospacedDigit()
                .foregroundStyle(VGTokens.Colors.textPrimary)
                .lineLimit(1)
        }
    }

    // MARK: - Daemon Card
    /// The upstream engine behind 127.0.0.1:18088/18089 (Xray or AmneziaWG, GID 889).
    private var upstreamDaemonCard: some View {
        let engine = vm.status.upstreamEngine
        let process = vm.status.upstreamProcess
        var details: [(String, String)] = [
            ("PID", VGFormatters.formatPID(process.pid)),
            (L("Пользователь"), process.user ?? "_vpnguard_proxy"),
            (L("Локальные порты"), "127.0.0.1:18088 / 18089"),
            (L("Сервер"), vm.activeServer?.name ?? vm.status.activeServerName ?? "—"),
            (L("Входной релей"), vm.status.relayIp ?? "—")
        ]
        if let handshake = vm.status.upstream?.handshakeDescription {
            details.append((L("Сессия"), handshake))
        }
        return daemonCard(
            title: engine == .amneziaWG ? "vpnguard-awg" : "vpnguard-xray",
            subtitle: "\(vm.activeServer?.protocolDisplay ?? engine.title) • GID 889",
            isRunning: process.running,
            icon: "bolt.shield",
            iconTint: VGTokens.Colors.accentPrimary,
            details: details
        )
    }

    private func daemonCard(
        title: String,
        subtitle: String,
        isRunning: Bool,
        icon: String,
        iconTint: Color,
        details: [(String, String)]
    ) -> some View {
        VGCard(padding: VGTokens.Spacing.cardPadding) {
            VStack(alignment: .leading, spacing: VGTokens.Spacing.gridGap) {
                HStack(spacing: VGPrimitives.Space.s10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                            .fill(iconTint.opacity(VGComponentTokens.Badge.fillOpacity))
                            .frame(width: 32, height: 32)
                        Image(systemName: icon)
                            .font(VGTokens.Typography.cardTitle)
                            .foregroundStyle(iconTint)
                    }
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: VGPrimitives.Space.s2) {
                        Text(title)
                            .font(VGTokens.Typography.cardTitle)
                            .foregroundStyle(VGTokens.Colors.textPrimary)
                        Text(subtitle)
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: VGTokens.Spacing.inlineGap)

                    VGStatusBadge(
                        isRunning ? L("Активен") : L("Отключён"),
                        tone: isRunning ? .protected : .danger,
                        showDot: true
                    )
                }

                Divider().opacity(0.45)

                VStack(spacing: VGPrimitives.Space.s6) {
                    ForEach(details, id: \.0) { label, val in
                        VGKeyValueRow(label, value: val)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxHeight: .infinity)
    }

    // MARK: - Audit Section Shortcut
    private var auditSection: some View {
        VGCard(padding: VGTokens.Spacing.cardPadding) {
            HStack(spacing: VGPrimitives.Space.s14) {
                ZStack {
                    RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                        .fill(VGTokens.Colors.accentPrimary.opacity(VGComponentTokens.Badge.fillOpacity))
                        .frame(width: 36, height: 36)
                    Image(systemName: "stethoscope")
                        .font(VGTokens.Typography.sectionTitle)
                        .foregroundStyle(VGTokens.Colors.accentPrimary)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: VGPrimitives.Space.s2) {
                    Text(L("Аудит утечек и системные логи"))
                        .font(VGTokens.Typography.cardTitle)
                    if let report = vm.auditReport {
                        Text(report.passed
                             ? L("Последняя проверка: все %@ тестов пройдены", "\(report.total)")
                             : L("Последняя проверка: пройдено %@ из %@ тестов", "\(report.passedCount)", "\(report.total)"))
                            .font(VGTokens.Typography.body)
                            .monospacedDigit()
                            .foregroundStyle(report.passed ? VGTokens.Colors.statusProtected : VGTokens.Colors.statusWarning)
                    } else {
                        Text(L("16-точечная проверка PF, GID 888/889/890, DNS, utun99 и просмотр логов"))
                            .font(VGTokens.Typography.body)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                    }
                }

                Spacer()

                SakugaButton(L("Открыть логи"), variant: .secondary, impact: .medium, compact: true) {
                    vm.requestedNavigationSection = .diagnostics
                }

                SakugaButton(
                    vm.isRunningAudit ? L("Аудит…") : L("Проверить утечки"),
                    systemImage: "play.fill",
                    variant: .primary,
                    impact: .high,
                    compact: true,
                    isLoading: vm.isRunningAudit
                ) {
                    vm.requestedNavigationSection = .diagnostics
                    Task { await vm.runSecurityAudit() }
                }
                .disabled(vm.isRunningAudit)
            }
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
