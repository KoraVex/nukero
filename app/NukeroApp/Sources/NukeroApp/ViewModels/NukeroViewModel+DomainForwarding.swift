import Foundation

/// Forwarded state and actions of the domain controllers (pause, LAN allowlist, rules, servers, diagnostics),
/// kept on the view model so views keep a single entry point.
extension NukeroViewModel {
    // Forwarded Domain State (kept as computed properties for View compatibility)
    public var isApplyingRules: Bool { rulesStore.isApplyingRules }
    public var rules: UserRules {
        get { rulesStore.rules }
        set { rulesStore.rules = newValue }
    }
    public var hasUnappliedChanges: Bool {
        get { rulesStore.hasUnappliedChanges }
        set { rulesStore.hasUnappliedChanges = newValue }
    }
    public var lastAppliedRules: UserRules { rulesStore.lastAppliedRules }

    public var isRunningAudit: Bool { diagnosticsController.isRunningAudit }
    public var auditReport: AuditReport? { diagnosticsController.auditReport }
    public var lastAudit: AuditSummary? { diagnosticsController.lastAudit }
    public var diagnosticsSnapshot: DiagnosticsLogsSnapshot? { diagnosticsController.diagnosticsSnapshot }
    public var isLoadingDiagnostics: Bool { diagnosticsController.isLoadingDiagnostics }
    public var diagnosticsLoadError: String? { diagnosticsController.diagnosticsLoadError }

    public var pauseEndDate: Date? { pauseController.pauseEndDate }
    public var isTogglingPause: Bool { pauseController.isTogglingPause }
    public var isPauseActive: Bool { pauseController.isPauseActive }
    public var menuBarPauseText: String? { pauseController.menuBarPauseText }

    public var servers: [ServerProfile] {
        get { serverFailoverController.servers }
        set { serverFailoverController.servers = newValue }
    }
    public var subscriptions: [SubscriptionInfo] {
        serverFailoverController.subscriptions
    }
    public var activeSubscriptionAlert: (subscription: SubscriptionInfo, state: SubscriptionAlertState)? {
        serverFailoverController.activeSubscriptionAlert
    }
    public var refreshingSubscriptionId: String? {
        serverFailoverController.refreshingSubscriptionId
    }
    public func importSubscription(url: String, name: String? = nil, sendHwid: Bool = false, userAgent: SubscriptionUserAgent = .default) async -> Bool {
        await serverFailoverController.importSubscription(url: url, name: name, sendHwid: sendHwid, userAgent: userAgent)
    }
    public func refreshSubscription(id: String, sendHwid: Bool? = nil, userAgent: SubscriptionUserAgent? = nil) async -> Bool {
        await serverFailoverController.refreshSubscription(id: id, sendHwid: sendHwid, userAgent: userAgent)
    }
    public func answerSubscriptionAddress(id: String, answer: NukeroService.SubscriptionAddressAnswer) async -> Bool {
        await serverFailoverController.answerSubscriptionAddress(id: id, answer: answer)
    }
    public func exportServer(id: String) async -> NukeroService.ExportedServer? {
        await serverFailoverController.exportServer(id: id)
    }
    public func deleteSubscription(id: String) async -> Bool {
        await serverFailoverController.deleteSubscription(id: id)
    }
    public var isLoadingServers: Bool { serverFailoverController.isLoadingServers }
    public var activatingServerId: String? { serverFailoverController.activatingServerId }
    public var isUpdatingServer: Bool { serverFailoverController.isUpdatingServer }
    public var activeServer: ServerProfile? { serverFailoverController.activeServer }
    public var serverLatencies: [String: ServerPingResult] { serverFailoverController.serverLatencies }
    public var isPingingServers: Bool { serverFailoverController.isPingingServers }
    public var isSelectingFastest: Bool { serverFailoverController.isSelectingFastest }
    public var sortMode: ServerSortMode {
        get { serverFailoverController.sortMode }
        set { serverFailoverController.sortMode = newValue }
    }
    public var collapsedSubscriptionIds: Set<String> { serverFailoverController.collapsedSubscriptionIds }
    public func setGroupsCollapsed(_ ids: [String], collapsed: Bool) {
        serverFailoverController.setGroupsCollapsed(ids, collapsed: collapsed)
    }
    public func toggleSubscriptionCollapsed(_ id: String) {
        serverFailoverController.toggleSubscriptionCollapsed(id)
    }
    public func selectFastestServer() {
        serverFailoverController.selectFastestServer()
    }
    public func cancelSelectFastest() {
        serverFailoverController.cancelSelectFastest()
    }
    public var tunnelHealthOk: Bool? { serverFailoverController.tunnelHealthOk }
    public var tunnelLatencyMs: Int? { serverFailoverController.tunnelLatencyMs }
    public var lastHealthCheckAt: Date? { serverFailoverController.lastHealthCheckAt }
    public var autoFailoverEnabled: Bool { serverFailoverController.autoFailoverEnabled }
    public var isFailoverAvailable: Bool { serverFailoverController.isFailoverAvailable }
    public var isSavingFailoverSetting: Bool { serverFailoverController.isSavingFailoverSetting }
    public var autoFailbackEnabled: Bool { serverFailoverController.autoFailbackEnabled }
    public var isFailbackSettingAvailable: Bool { serverFailoverController.isFailbackSettingAvailable }
    public var preferredServerWhileOnFallback: ServerProfile? { serverFailoverController.preferredServerWhileOnFallback }
    public var backendFailover: FailoverStatus? { serverFailoverController.backendFailover }
    public var failoverCooldownUntil: Date? { serverFailoverController.failoverCooldownUntil }
    public var isRunningFailover: Bool { serverFailoverController.isRunningFailover }

    public var lanAllowStatus: LanAllowStatus { lanAllowController.status }
    public var isApplyingLanAllow: Bool { lanAllowController.isApplying }
    public var discoveredLanDevices: [LanDiscoveredDevice] { lanAllowController.discoveredDevices }
    public var discoveredLanSubnet: String? { lanAllowController.discoveredSubnet }
    public var isDiscoveringLanDevices: Bool { lanAllowController.isDiscovering }
    public var hasDiscoveredLanDevices: Bool { lanAllowController.hasDiscoveredOnce }

    // MARK: - Wi-Fi Captive Portal Pause (Delegated)
    public func pauseForWifi(seconds: Int = 300) async {
        await pauseController.pauseForWifi(seconds: seconds)
    }

    public func resumeFromPauseNow() async {
        await pauseController.resumeFromPauseNow()
    }

    // MARK: - GID 888 LAN Allowlist (Delegated)
    public func loadLanAllowStatus() async {
        await lanAllowController.loadStatus()
    }

    public func setLanAllowEnabled(_ enabled: Bool) async {
        await lanAllowController.setEnabled(enabled)
    }

    @discardableResult
    public func addLanAllowHost(ip: String, label: String) async -> Bool {
        await lanAllowController.addHost(ip: ip, label: label)
    }

    public func removeLanAllowHost(ip: String) async {
        await lanAllowController.removeHost(ip: ip)
    }

    public func addDefaultGatewayToLanAllow() async {
        await lanAllowController.addDefaultGateway()
    }

    public func discoverLanDevices() async {
        await lanAllowController.discoverDevices()
    }

    public func clearDiscoveredLanDevices() {
        lanAllowController.clearDiscoveredDevices()
    }

    // MARK: - Rules Management (Delegated)
    public func loadRules() async {
        await rulesStore.loadRules()
    }

    public func applyChanges() async {
        await rulesStore.applyChanges()
    }

    public func discardChanges() {
        rulesStore.discardChanges()
    }

    /// Adds an app rule and applies it at once (the Apps tab has no «Применить» bar).
    public func addApp(name: String, bundlePath: String, action: RuleAction = .proxy) {
        guard !rules.apps.contains(where: { $0.bundlePath == bundlePath }) else {
            showToast(L("Приложение уже добавлено"), isError: true)
            return
        }
        let next = rules.apps + [AppRule(name: name, bundlePath: bundlePath, action: action, enabled: true)]
        Task { _ = await rulesStore.commitApps(next) }
    }

    @discardableResult
    public func commitApps(_ apps: [AppRule]) async -> Bool {
        await rulesStore.commitApps(apps)
    }

    public var isApplyingApps: Bool { rulesStore.isApplyingApps }
    public var isApplyingSites: Bool { rulesStore.isApplyingSites }

    /// Applies the given sections of `next` at once (sites/presets/DNS/IP, apps, or both).
    @discardableResult
    public func commitRules(_ next: UserRules, sections: Set<RulesSection>) async -> Bool {
        await rulesStore.commit(next, sections: sections)
    }

    public func removeApp(at indexSet: IndexSet) {
        rulesStore.removeApp(at: indexSet)
    }

    public func removeApp(id: String) {
        rulesStore.removeApp(id: id)
    }

    public func addDomain(input: String, action: RuleAction = .proxy) {
        rulesStore.addDomain(input: input, action: action)
    }

    public func removeDomain(id: String) {
        rulesStore.removeDomain(id: id)
    }

    public func removeDomain(at indexSet: IndexSet) {
        rulesStore.removeDomain(at: indexSet)
    }

    public func sanitizeDomain(_ input: String) -> String {
        rulesStore.sanitizeDomain(input)
    }

    nonisolated public static func canonicalProcessTarget(from processPath: String) -> (name: String, path: String) {
        RulesStore.canonicalProcessTarget(from: processPath)
    }

    nonisolated public static func isValidDomainHost(_ host: String) -> Bool {
        RulesStore.isValidDomainHost(host)
    }

    nonisolated public static func rootDomain(from host: String) -> String? {
        RulesStore.rootDomain(from: host)
    }

    public func upsertDomainRule(domain input: String, action: RuleAction, applyImmediately: Bool = true) async {
        await rulesStore.upsertDomainRule(domain: input, action: action, applyImmediately: applyImmediately)
    }

    public func upsertAppRule(processPath: String, action: RuleAction, applyImmediately: Bool = true) async {
        await rulesStore.upsertAppRule(processPath: processPath, action: action, applyImmediately: applyImmediately)
    }

    // MARK: - Server Profiles & Failover (Delegated)
    public func updateServerConfig(jsonText: String) async -> Bool {
        await serverFailoverController.updateServerConfig(jsonText: jsonText)
    }

    public func loadServers(force: Bool = false) async {
        await serverFailoverController.loadServers(force: force)
    }

    public func importVless(uri: String, activateImmediately: Bool) async -> Bool {
        await serverFailoverController.importVless(uri: uri, activateImmediately: activateImmediately)
    }

    public func importServer(text: String, name: String? = nil, activateImmediately: Bool) async -> Bool {
        await serverFailoverController.importServer(text: text, name: name, activateImmediately: activateImmediately)
    }

    public func renameServer(id: String, name: String) async -> Bool {
        await serverFailoverController.renameServer(id: id, name: name)
    }

    public func replaceServerConfig(id: String, text: String) async -> Bool {
        await serverFailoverController.replaceServerConfig(id: id, text: text)
    }

    public func relayCandidates(for server: ServerProfile) -> [ServerProfile] {
        serverFailoverController.relayCandidates(for: server)
    }

    public func setServerRelay(id: String, relayServerId: String?) async -> Bool {
        await serverFailoverController.setServerRelay(id: id, relayServerId: relayServerId)
    }

    public func setServerAntiDPI(
        id: String,
        tlsFragment: AntiDPIChange<TLSFragmentSettings>,
        udpNoise: AntiDPIChange<UDPNoiseSettings>,
        skipConnectivityCheck: Bool = false
    ) async -> AntiDPIApplyOutcome {
        await serverFailoverController.setServerAntiDPI(
            id: id,
            tlsFragment: tlsFragment,
            udpNoise: udpNoise,
            skipConnectivityCheck: skipConnectivityCheck
        )
    }

    public func activateServer(id: String) async -> Bool {
        await serverFailoverController.activateServer(id: id)
    }

    public func deleteServer(id: String) async -> Bool {
        await serverFailoverController.deleteServer(id: id)
    }

    public func pingAllServers(silent: Bool = false) async {
        await serverFailoverController.pingAllServers(silent: silent)
    }

    public func sortServersByPing() {
        serverFailoverController.sortServersByPing()
    }

    public func setAutoFailback(_ enabled: Bool) async {
        await serverFailoverController.setAutoFailback(enabled)
    }

    public func returnToPreferredServer() async {
        await serverFailoverController.returnToPreferredServer()
    }

    public func setAutoFailover(_ enabled: Bool) async {
        await serverFailoverController.setAutoFailover(enabled)
    }

    /// Owner's backup order (`nil` = automatic) and never-picked servers, as the backend reports them.
    public var failoverBackupOrder: [String]? { backendFailover?.order }
    public var failoverExcluded: Set<String> { Set(backendFailover?.excluded ?? []) }

    @discardableResult
    public func setFailoverBackups(order: [String]?, excluded: [String]) async -> Bool {
        await serverFailoverController.setFailoverBackups(order: order, excluded: excluded)
    }

    public func refreshTunnelHealth() async {
        await serverFailoverController.refreshTunnelHealth()
    }

    // MARK: - Audit & Diagnostics (Delegated)
    public func runSecurityAudit() async {
        await diagnosticsController.runSecurityAudit()
    }

    public var isAcquiringReference: Bool { diagnosticsController.isAcquiringReference }

    public func acquireReferenceIP() async {
        await diagnosticsController.acquireReferenceIP()
    }

    public func loadDiagnosticsLogs(silent: Bool = false) async {
        await diagnosticsController.loadDiagnosticsLogs(silent: silent)
    }

    public func prepareSupportReport() async -> String {
        await diagnosticsController.prepareSupportReport()
    }

    public func saveSupportReportToFile(_ markdown: String) {
        diagnosticsController.saveSupportReportToFile(markdown)
    }
}
