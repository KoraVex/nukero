import Foundation
import Observation

@MainActor
@Observable
public final class ServerFailoverController {
    public var servers: [ServerProfile] = []
    public var subscriptions: [SubscriptionInfo] = []
    public var refreshingSubscriptionId: String? = nil
    public var isLoadingServers: Bool = false
    @ObservationIgnored private var loadServersTask: Task<Void, Never>? = nil
    @ObservationIgnored private var needsReloadAfterCurrent: Bool = false
    @ObservationIgnored private var didAutoRefreshStaleSubscriptions: Bool = false
    @ObservationIgnored private let alertNotifier = SubscriptionAlertNotifier()
    public var activatingServerId: String? = nil
    public var isUpdatingServer: Bool = false

    public var serverLatencies: [String: ServerPingResult] = [:]
    public var lastPingCompletedAt: Date? = nil
    public var isPingingServers: Bool = false
    public var isSelectingFastest: Bool = false
    @ObservationIgnored private var selectFastestTask: Task<Void, Never>? = nil

    static let sortModeDefaultsKey = "serverListSortMode"
    static let collapsedSubsDefaultsKey = "collapsedSubscriptionIds"

    public var sortMode: ServerSortMode = {
        let raw = UserDefaults.standard.string(forKey: "serverListSortMode") ?? ""
        return ServerSortMode(rawValue: raw) ?? .manual
    }() {
        didSet {
            UserDefaults.standard.set(sortMode.rawValue, forKey: Self.sortModeDefaultsKey)
        }
    }

    public var collapsedSubscriptionIds: Set<String> = {
        let arr = UserDefaults.standard.stringArray(forKey: "collapsedSubscriptionIds") ?? []
        return Set(arr)
    }() {
        didSet {
            UserDefaults.standard.set(Array(collapsedSubscriptionIds).sorted(), forKey: Self.collapsedSubsDefaultsKey)
        }
    }

    /// Collapses (or expands) every listed group at once; other stored ids are kept.
    public func setGroupsCollapsed(_ ids: [String], collapsed: Bool) {
        if collapsed {
            collapsedSubscriptionIds.formUnion(ids)
        } else {
            collapsedSubscriptionIds.subtract(ids)
        }
    }

    public func toggleSubscriptionCollapsed(_ id: String) {
        if collapsedSubscriptionIds.contains(id) {
            collapsedSubscriptionIds.remove(id)
        } else {
            collapsedSubscriptionIds.insert(id)
        }
    }
    public var tunnelHealthOk: Bool? = nil
    public var tunnelLatencyMs: Int? = nil
    public var lastHealthCheckAt: Date? = nil
    /// Failover as nukero-netwatch reports it; `nil` until the first status or on old backends.
    public private(set) var backendFailover: FailoverStatus? = nil
    public private(set) var isSavingFailoverSetting: Bool = false

    /// The owner's setting, stored by the backend (`nukero failover on|off`) so netwatch can act
    /// without the app and before login.
    public var autoFailoverEnabled: Bool { backendFailover?.enabled ?? false }
    /// The backend has netwatch failover (3.4.0+).
    public var isFailoverAvailable: Bool { backendFailover != nil }
    public var failoverCooldownUntil: Date? { backendFailover?.cooldownEnd() }
    public var isRunningFailover: Bool { backendFailover?.isActing ?? false }
    /// Automatic return to the preferred server; backends without the setting always fail back.
    public var autoFailbackEnabled: Bool { backendFailover?.failback ?? true }
    /// The backend stores the failback setting (needs the updated components).
    public var isFailbackSettingAvailable: Bool { backendFailover?.failback != nil }
    /// The owner's pick while netwatch runs a fallback server, `nil` otherwise.
    public var preferredServerWhileOnFallback: ServerProfile? {
        guard let failover = backendFailover, failover.isOnFallback,
              let preferredId = failover.state?.preferredServerId else { return nil }
        return servers.first(where: { $0.id == preferredId })
    }

    public var activeServer: ServerProfile? {
        servers.first(where: { $0.isActive })
    }

    /// The active server's subscription when it has a warning to show (and warnings are enabled).
    public var activeSubscriptionAlert: (subscription: SubscriptionInfo, state: SubscriptionAlertState)? {
        guard SubscriptionAlertNotifier.isEnabled(),
              let subId = activeServer?.subscriptionId,
              let sub = subscriptions.first(where: { $0.id == subId }) else { return nil }
        let state = SubscriptionAlertEvaluator.evaluate(sub.userInfo, now: Date())
        return state.isEmpty ? nil : (sub, state)
    }

    /// Pre-3.4 apps kept the switch in UserDefaults; it is handed to the backend once.
    static let legacyAutoFailoverKey = "autoFailoverEnabled"
    /// Unix time of the newest netwatch switch already announced to the user.
    static let announcedSwitchKey = "failoverAnnouncedSwitchAt"
    /// Switches older than this when first seen are history, not news.
    nonisolated static let switchAnnouncementMaxAge: TimeInterval = 3600

    public struct EnvSnapshot {
        public let isProtectionActive: Bool
        public let isTogglingPower: Bool
        public let isTogglingPause: Bool
        public let isUpdatingApp: Bool
        public let wakeGraceUntil: Date?
    }

    @ObservationIgnored private var isCheckingHealth: Bool = false
    @ObservationIgnored private var isMigratingLegacySetting: Bool = false

    private let service: NukeroService
    private let onToast: (String, Bool) -> Void
    private let onAdvanceEpoch: () -> UInt64
    private let onCurrentEpoch: () -> UInt64
    private let onRefreshStatus: (Bool, UInt64?) async -> Void
    private let onReloadRules: () async -> Void
    private let onNeedEnvSnapshot: () -> EnvSnapshot

    public init(
        service: NukeroService = .shared,
        onToast: @escaping (String, Bool) -> Void,
        onAdvanceEpoch: @escaping () -> UInt64,
        onCurrentEpoch: @escaping () -> UInt64,
        onRefreshStatus: @escaping (Bool, UInt64?) async -> Void,
        onReloadRules: @escaping () async -> Void,
        onNeedEnvSnapshot: @escaping () -> EnvSnapshot
    ) {
        self.service = service
        self.onToast = onToast
        self.onAdvanceEpoch = onAdvanceEpoch
        self.onCurrentEpoch = onCurrentEpoch
        self.onRefreshStatus = onRefreshStatus
        self.onReloadRules = onReloadRules
        self.onNeedEnvSnapshot = onNeedEnvSnapshot
    }

    // MARK: - Netwatch failover (setting, state, announcements)

    /// Takes the `failover` block of a fresh status.
    public func applyBackendFailover(_ failover: FailoverStatus?) {
        backendFailover = failover
        guard let failover else { return }
        migrateLegacySettingIfNeeded(backend: failover)
        announceNewSwitchIfNeeded(failover.state?.lastSwitch)
    }

    public func setAutoFailover(_ enabled: Bool) async {
        guard !isSavingFailoverSetting else { return }
        isSavingFailoverSetting = true
        defer { isSavingFailoverSetting = false }
        do {
            try await service.setAutoFailover(enabled: enabled)
            await onRefreshStatus(true, nil)
        } catch {
            onToast(L("Не удалось изменить автопереключение: %@", "\(error.localizedDescription)"), true)
        }
    }

    public func setAutoFailback(_ enabled: Bool) async {
        guard !isSavingFailoverSetting else { return }
        isSavingFailoverSetting = true
        defer { isSavingFailoverSetting = false }
        do {
            try await service.setAutoFailback(enabled: enabled)
            await onRefreshStatus(true, nil)
        } catch {
            onToast(L("Не удалось изменить автовозврат: %@", "\(error.localizedDescription)"), true)
        }
    }

    /// Saves the owner's backup server order (`nil` = automatic) and exclusions, then refreshes
    /// `backendFailover` from a fresh status. Returns `true` when the backend accepted them.
    @discardableResult
    public func setFailoverBackups(order: [String]?, excluded: [String]) async -> Bool {
        guard !isSavingFailoverSetting else { return false }
        isSavingFailoverSetting = true
        defer { isSavingFailoverSetting = false }
        do {
            try await service.setFailoverBackups(order: order, excluded: excluded)
            await onRefreshStatus(true, nil)
            return true
        } catch {
            onToast(L("Не удалось сохранить запасные серверы: %@", "\(error.localizedDescription)"), true)
            return false
        }
    }

    /// The owner's manual return from a fallback server (an ordinary activation by the user).
    public func returnToPreferredServer() async {
        guard let preferred = preferredServerWhileOnFallback else { return }
        _ = await activateServer(id: preferred.id)
    }

    private func migrateLegacySettingIfNeeded(backend: FailoverStatus) {
        let defaults = UserDefaults.standard
        guard !isMigratingLegacySetting, defaults.object(forKey: Self.legacyAutoFailoverKey) != nil else { return }
        let legacy = defaults.bool(forKey: Self.legacyAutoFailoverKey)
        guard legacy != backend.enabled else {
            defaults.removeObject(forKey: Self.legacyAutoFailoverKey)
            return
        }
        isMigratingLegacySetting = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isMigratingLegacySetting = false }
            do {
                try await self.service.setAutoFailover(enabled: legacy)
                defaults.removeObject(forKey: Self.legacyAutoFailoverKey)
                await self.onRefreshStatus(true, nil)
            } catch {
                // Kept for the next status; the backend default stays in force meanwhile.
            }
        }
    }

    /// Whether a switch seen in the status is news: newer than the last one announced and, when
    /// nothing was announced before, recent enough to matter.
    nonisolated static func shouldAnnounce(_ switchEvent: FailoverStatus.Switch?, lastAnnouncedAt: TimeInterval?,
                                           now: Date = Date()) -> Bool {
        guard let switchEvent else { return false }
        if let lastAnnouncedAt {
            return switchEvent.at > lastAnnouncedAt
        }
        return now.timeIntervalSince(switchEvent.date) < switchAnnouncementMaxAge
    }

    private func announceNewSwitchIfNeeded(_ switchEvent: FailoverStatus.Switch?) {
        let defaults = UserDefaults.standard
        let last = defaults.object(forKey: Self.announcedSwitchKey) as? TimeInterval
        guard let switchEvent else { return }
        guard Self.shouldAnnounce(switchEvent, lastAnnouncedAt: last) else {
            if last == nil { defaults.set(switchEvent.at, forKey: Self.announcedSwitchKey) }
            return
        }
        defaults.set(switchEvent.at, forKey: Self.announcedSwitchKey)
        let message = Self.switchMessage(switchEvent, servers: servers)
        onToast(message, false)
        if NotificationPreferences.isEnabled(NotificationPreferences.failoverSwitchesKey, defaults: defaults) {
            let notice = Self.switchNotification(switchEvent)
            service.sendUserNotification(title: notice.title, message: notice.message)
        }
    }

    // Keep profile names inside the app, including when lock-screen previews are enabled.
    nonisolated static func switchNotification(_ event: FailoverStatus.Switch) -> (title: String, message: String) {
        if event.isFailback {
            return (L("VPN снова на основном сервере"), L("Соединение с ним восстановлено."))
        }
        return (L("VPN перешёл на резервный сервер"), L("Предыдущий сервер не отвечал."))
    }

    nonisolated static func switchMessage(_ switchEvent: FailoverStatus.Switch, servers: [ServerProfile]) -> String {
        func name(_ id: String?) -> String {
            guard let id, let server = servers.first(where: { $0.id == id }) else { return L("другой сервер") }
            return "«\(server.name)»"
        }
        if switchEvent.isFailback {
            return L("Основной сервер %@ снова отвечает — защита вернулась на него", "\(name(switchEvent.toServerId))")
        }
        return L("Сервер %@ не отвечал — защита переключена на %@", "\(name(switchEvent.fromServerId))", "\(name(switchEvent.toServerId))")
    }

    public func updateServerConfig(jsonText: String) async -> Bool {
        guard !isUpdatingServer else { return false }
        isUpdatingServer = true
        defer { isUpdatingServer = false }

        do {
            _ = try await service.updateServer(xrayConfigText: jsonText)
            onToast(L("Сервер обновлен и проверен"), false)
            await onRefreshStatus(false, nil)
            await onReloadRules()
            await loadServers(force: true)
            return true
        } catch {
            onToast(error.localizedDescription, true)
            return false
        }
    }

    public func loadServers(force: Bool = false) async {
        if let existing = loadServersTask {
            if force {
                needsReloadAfterCurrent = true
            }
            await existing.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isLoadingServers = true
            defer {
                self.isLoadingServers = false
                self.loadServersTask = nil
            }
            repeat {
                self.needsReloadAfterCurrent = false
                async let listResult: Result<[ServerProfile], Error> = {
                    do { return .success(try await self.service.listServers()) }
                    catch { return .failure(error) }
                }()
                async let subsResult: [SubscriptionInfo]? = try? await self.service.listSubscriptions()

                let (listRes, subs) = await (listResult, subsResult)
                switch listRes {
                case .success(let list):
                    self.servers = list
                case .failure(let error):
                    print("[ServerFailoverController] Failed to load servers: \(error)")
                }
                if let subs {
                    self.subscriptions = subs
                    self.alertNotifier.process(subscriptions: subs) { [service = self.service] title, message in
                        service.sendUserNotification(title: title, message: message)
                    }
                    if !self.didAutoRefreshStaleSubscriptions {
                        self.didAutoRefreshStaleSubscriptions = true
                        Task { [weak self] in
                            await self?.refreshStaleSubscriptionsIfNeeded()
                        }
                    }
                }
            } while self.needsReloadAfterCurrent
        }
        loadServersTask = task
        await task.value
    }

    public func importSubscription(url: String, name: String? = nil, sendHwid: Bool = false, userAgent: SubscriptionUserAgent = .default) async -> Bool {
        do {
            let count = try await service.importSubscription(url: url, name: name, sendHwid: sendHwid, userAgent: userAgent)
            onToast(L("Подписка добавлена: %@ серверов", "\(count)"), false)
            await loadServers(force: true)
            return true
        } catch {
            onToast(L("Ошибка подписки: %@", "\(error.localizedDescription)"), true)
            return false
        }
    }

    public func refreshSubscription(id: String, sendHwid: Bool? = nil, userAgent: SubscriptionUserAgent? = nil, silent: Bool = false) async -> Bool {
        guard refreshingSubscriptionId == nil else { return false }
        refreshingSubscriptionId = id
        defer { refreshingSubscriptionId = nil }
        do {
            let stats = try await service.refreshSubscription(id: id, sendHwid: sendHwid, userAgent: userAgent)
            await loadServers(force: true)
            if !silent {
                onToast(L("Подписка обновлена (+%@ / ~%@ / -%@)", "\(stats.added)", "\(stats.updated)", "\(stats.removed)"), false)
            }
            return true
        } catch {
            if !silent {
                onToast(L("Ошибка обновления подписки: %@", "\(error.localizedDescription)"), true)
            }
            return false
        }
    }

    public func answerSubscriptionAddress(id: String, answer: NukeroService.SubscriptionAddressAnswer) async -> Bool {
        guard refreshingSubscriptionId == nil else { return false }
        refreshingSubscriptionId = id
        defer { refreshingSubscriptionId = nil }
        do {
            try await service.answerSubscriptionAddress(id: id, answer: answer)
            await loadServers(force: true)
            switch answer {
            case .acceptNewAddress: onToast(L("Подписка переехала на новый адрес"), false)
            case .acceptFallback: onToast(L("Запасной адрес подписки сохранён"), false)
            case .declineNewAddress, .declineFallback: break
            }
            return true
        } catch {
            onToast(L("Ошибка подписки: %@", "\(error.localizedDescription)"), true)
            return false
        }
    }

    public func exportServer(id: String) async -> NukeroService.ExportedServer? {
        do {
            return try await service.exportServer(id: id)
        } catch {
            onToast(error.localizedDescription, true)
            return nil
        }
    }

    public func deleteSubscription(id: String) async -> Bool {
        do {
            try await service.deleteSubscription(id: id)
            onToast(L("Подписка удалена"), false)
            await loadServers(force: true)
            return true
        } catch {
            onToast(L("Ошибка удаления подписки: %@", "\(error.localizedDescription)"), true)
            return false
        }
    }

    /// Auto-refreshes subscriptions past their `updateIntervalHours` once per app session (ADR 0005).
    private func refreshStaleSubscriptionsIfNeeded() async {
        let now = Int64(Date().timeIntervalSince1970)
        for sub in subscriptions {
            let intervalSec = Int64(max(1, sub.updateIntervalHours)) * 3600
            if sub.updatedAt > 0 && (now - sub.updatedAt) >= intervalSec {
                _ = await refreshSubscription(id: sub.id, silent: true)
            }
        }
    }

    /// Imports any supported format (`vless://`, `trojan://`, `vmess://`, `ss://`, `vpn://`, WireGuard/AmneziaWG `.conf`, Xray JSON).
    public func importServer(text: String, name: String? = nil, activateImmediately: Bool) async -> Bool {
        do {
            let response = try await service.importServer(text: text, name: name)
            guard let created = response.server else { return false }
            var message = L("Сервер «%@» добавлен (%@)", "\(created.name)", "\(created.protocolDisplay)")
            if let skipped = response.skippedContainers, !skipped.isEmpty {
                message += L(". В ключе есть другие протоколы — они пропущены")
            }
            onToast(message, false)
            if activateImmediately {
                _ = await activateServer(id: created.id)
            } else {
                await loadServers(force: true)
            }
            return true
        } catch {
            onToast(L("Ошибка импорта: %@", "\(error.localizedDescription)"), true)
            return false
        }
    }

    public func importVless(uri: String, activateImmediately: Bool) async -> Bool {
        await importServer(text: uri, activateImmediately: activateImmediately)
    }

    /// Replaces a profile's config in place; for the active server the backend re-activates it
    /// with rollback, so state and rules are refreshed like after an activation.
    public func replaceServerConfig(id: String, text: String) async -> Bool {
        guard !isUpdatingServer else { return false }
        isUpdatingServer = true
        defer { isUpdatingServer = false }

        let opEpoch = onAdvanceEpoch()
        do {
            let response = try await service.replaceServerConfig(id: id, text: text)
            guard opEpoch == onCurrentEpoch() else { return false }
            onToast(response.activated == true ? L("Конфигурация заменена и применена") : L("Конфигурация сервера заменена"), false)
            await loadServers(force: true)
            if response.activated == true {
                await onRefreshStatus(false, opEpoch)
                await onReloadRules()
            }
            return true
        } catch {
            guard opEpoch == onCurrentEpoch() else { return false }
            onToast(L("Ошибка замены: %@", "\(error.localizedDescription)"), true)
            await loadServers(force: true)
            return false
        }
    }

    /// Eligible entry relays for `server`: other Xray profiles that are not themselves chained.
    /// Returns empty when `server` is AmneziaWG or is already used as a relay by another profile.
    public func relayCandidates(for server: ServerProfile) -> [ServerProfile] {
        guard !server.isAmneziaWG else { return [] }
        let isUsedAsRelay = servers.contains(where: { $0.relayServerId == server.id })
        guard !isUsedAsRelay else { return [] }
        return servers.filter { candidate in
            candidate.id != server.id && !candidate.isAmneziaWG && candidate.relayServerId == nil
        }
    }

    /// Attaches or clears an Xray entry relay on profile `id`; refreshes status and rules when active.
    public func setServerRelay(id: String, relayServerId: String?) async -> Bool {
        guard !isUpdatingServer else { return false }
        isUpdatingServer = true
        defer { isUpdatingServer = false }

        let opEpoch = onAdvanceEpoch()
        do {
            let response = try await service.setServerRelay(id: id, relayServerId: relayServerId)
            guard opEpoch == onCurrentEpoch() else { return false }
            if let relayName = response.relayServerName, !relayName.isEmpty {
                onToast(
                    response.activated == true
                        ? L("Релей «%@» подключён и применён", relayName)
                        : L("Выбран входной релей «%@»", relayName),
                    false
                )
            } else {
                onToast(
                    response.activated == true
                        ? L("Прямое подключение применено")
                        : L("Входной релей отключён"),
                    false
                )
            }
            await loadServers(force: true)
            if response.activated == true {
                await onRefreshStatus(false, opEpoch)
                await onReloadRules()
            }
            return true
        } catch {
            guard opEpoch == onCurrentEpoch() else { return false }
            onToast(L("Ошибка настройки релея: %@", "\(error.localizedDescription)"), true)
            await loadServers(force: true)
            return false
        }
    }

    public func setServerAntiDPI(
        id: String,
        tlsFragment: AntiDPIChange<TLSFragmentSettings>,
        udpNoise: AntiDPIChange<UDPNoiseSettings>,
        skipConnectivityCheck: Bool = false
    ) async -> AntiDPIApplyOutcome {
        guard !isUpdatingServer else { return .failed }
        isUpdatingServer = true
        defer { isUpdatingServer = false }

        let opEpoch = onAdvanceEpoch()
        do {
            let response = try await service.setServerAntiDPI(
                id: id,
                tlsFragment: tlsFragment,
                udpNoise: udpNoise,
                skipConnectivityCheck: skipConnectivityCheck
            )
            guard opEpoch == onCurrentEpoch() else { return .failed }
            if response.isUnverified {
                return .unverified(reason: response.reason ?? "")
            }
            onToast(
                response.activated == true
                    ? L("Защита от DPI изменена и применена")
                    : L("Защита от DPI изменена"),
                false
            )
            await loadServers(force: true)
            if response.activated == true {
                await onRefreshStatus(false, opEpoch)
            }
            return .applied
        } catch {
            guard opEpoch == onCurrentEpoch() else { return .failed }
            onToast(L("Ошибка настройки защиты от DPI: %@", "\(error.localizedDescription)"), true)
            await loadServers(force: true)
            return .failed
        }
    }

    /// Renames a profile. No reconnect happens; the status is refreshed so the active
    /// server's new name shows everywhere at once.
    public func renameServer(id: String, name: String) async -> Bool {
        guard !isUpdatingServer else { return false }
        isUpdatingServer = true
        defer { isUpdatingServer = false }

        let opEpoch = onAdvanceEpoch()
        do {
            let response = try await service.renameServer(id: id, name: name)
            guard opEpoch == onCurrentEpoch() else { return false }
            onToast(L("Сервер переименован: «%@»", "\(response.name ?? name)"), false)
            await loadServers(force: true)
            await onRefreshStatus(false, opEpoch)
            return true
        } catch {
            guard opEpoch == onCurrentEpoch() else { return false }
            onToast(L("Ошибка переименования: %@", "\(error.localizedDescription)"), true)
            return false
        }
    }

    public func activateServer(id: String) async -> Bool {
        guard activatingServerId == nil else { return false }
        activatingServerId = id
        defer { activatingServerId = nil }

        let opEpoch = onAdvanceEpoch()

        do {
            try await service.activateServer(id: id)
            guard opEpoch == onCurrentEpoch() else { return false }
            onToast(L("Сервер переключен успешно"), false)
            await loadServers(force: true)
            await onRefreshStatus(false, opEpoch)
            await onReloadRules()
            return true
        } catch {
            guard opEpoch == onCurrentEpoch() else { return false }
            onToast(L("Ошибка активации: %@", "\(error.localizedDescription)"), true)
            await loadServers(force: true)
            await onRefreshStatus(true, opEpoch)
            return false
        }
    }

    public func deleteServer(id: String) async -> Bool {
        do {
            try await service.deleteServer(id: id)
            onToast(L("Профиль сервера удален"), false)
            await loadServers(force: true)
            return true
        } catch {
            onToast(L("Ошибка удаления: %@", "\(error.localizedDescription)"), true)
            return false
        }
    }

    public func pingAllServers(silent: Bool = false) async {
        guard !isPingingServers else { return }
        isPingingServers = true
        defer { isPingingServers = false }

        do {
            let results = try await service.pingServers(serverCount: servers.count)
            var map: [String: ServerPingResult] = [:]
            for item in results {
                map[item.id] = item
            }
            self.serverLatencies = map
            self.lastPingCompletedAt = Date()
            if !silent {
                let reachableCount = results.filter(\.reachable).count
                onToast(L("Пинг завершён: доступно %@ из %@", "\(reachableCount)", "\(results.count)"), false)
            }
        } catch {
            if !silent {
                onToast(L("Ошибка пинга серверов: %@", "\(error.localizedDescription)"), true)
            }
        }
    }

    public func selectFastestServer() {
        guard !isSelectingFastest, !servers.isEmpty else { return }
        isSelectingFastest = true
        let startEpoch = onCurrentEpoch()
        selectFastestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isSelectingFastest = false
                self.selectFastestTask = nil
            }
            let isStale: Bool
            if let last = self.lastPingCompletedAt {
                isStale = Date().timeIntervalSince(last) > 60.0 || self.serverLatencies.isEmpty
            } else {
                isStale = true
            }
            if isStale {
                await self.pingAllServers(silent: true)
            }
            guard !Task.isCancelled, self.onCurrentEpoch() == startEpoch else { return }
            guard let fastest = ServerListSorting.fastestServer(in: self.servers, latencies: self.serverLatencies) else {
                self.onToast(L("Нет доступных серверов для переключения"), true)
                return
            }
            if fastest.isActive {
                let ms = self.serverLatencies[fastest.id]?.latencyMs ?? 0
                self.onToast(L("Самый быстрый сервер «%@» (%@ мс) уже активен", fastest.name, "\(ms)"), false)
                return
            }
            _ = await self.activateServer(id: fastest.id)
        }
    }

    public func cancelSelectFastest() {
        selectFastestTask?.cancel()
        selectFastestTask = nil
        isSelectingFastest = false
    }

    public func sortServersByPing() {
        servers = ServerListSorting.sort(servers, mode: .latencyAsc, latencies: serverLatencies)
    }

    public func resetHealthIndicators() {
        tunnelHealthOk = nil
        tunnelLatencyMs = nil
    }

    /// UI-only probe of the tunnel through `127.0.0.1:18089`; switching is nukero-netwatch's job.
    public func refreshTunnelHealth() async {
        let env = onNeedEnvSnapshot()
        guard env.isProtectionActive, !env.isTogglingPower, !env.isTogglingPause, !env.isUpdatingApp else {
            if !env.isProtectionActive {
                resetHealthIndicators()
            }
            return
        }
        if let wakeGrace = env.wakeGraceUntil, wakeGrace.timeIntervalSinceNow > 0 {
            return
        }
        guard !isCheckingHealth else { return }
        isCheckingHealth = true
        defer { isCheckingHealth = false }

        let probe = await service.measureTunnelHealth()
        lastHealthCheckAt = Date()
        tunnelHealthOk = probe.ok
        tunnelLatencyMs = probe.ok ? probe.latencyMs : nil
    }
}
