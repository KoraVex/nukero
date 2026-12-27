import CoreRuntime
import Foundation
import SystemConfiguration
import IOKit
import IOKit.pwr_mgt
import LifecycleCore
import NetWatchCore
import ServerCore
import StateCore
import SysNetCore
import NukeroSchema

private final class NetWatchDaemon: FailoverHost, PauseWatcherHost, KillSwitchGuardHost {
    static let shared = NetWatchDaemon()

    private let runDirPath = "/var/run/nukero"
    private let dbDirPath = "/var/db/nukero"
    private let desiredStatePath = "/var/db/nukero/desired_state"
    private let pauseTokenPath = "/var/run/nukero/pause_token"
    private let pauseUntilPath = "/var/run/nukero/pause_until"
    private let launchctlPath = "/bin/launchctl"
    private let logPath = "/var/log/nukero-netwatch.log"
    private let logMaxBytes: UInt64 = 4 * 1024 * 1024
    /// 0644 mirror of the active server written by the CLI; its `engine` picks the upstream daemon.
    private let activeServerMetaPath = "/usr/local/etc/nukero/active_server.json"
    /// Owner's autofailover setting (0644, written by `nukero failover on|off`); missing = enabled.
    private let failoverSettingsPath = "/var/db/nukero/failover.json"
    /// Failover state for `nukero status --json` and the app (0644, no secrets).
    private let failoverStatePath = "/var/run/nukero/failover_state.json"
    private let tunnelProbeURLs: [URL] = [
        "https://cp.cloudflare.com/generate_204",
        "https://www.gstatic.com/generate_204"
    ].compactMap(URL.init(string:))
    private let processRunner = BoundedProcess(maxOutputBytes: 65_536)

    private let syncQueue = DispatchQueue(label: "com.nukero.netwatch.sync", qos: .utility)
    private let recoveryQueue = DispatchQueue(label: "com.nukero.netwatch.recovery", qos: .utility)
    /// Failover probes, repairs and server switches run on their own serial queue so they never block
    /// KillSwitchGuard, SCDynamicStore or IOKit wake handling on `syncQueue`.
    private let failoverQueue = DispatchQueue(label: "com.nukero.netwatch.failover", qos: .utility)
    /// Captive-portal pause watcher runs on its own serial queue so a slow probe never blocks `syncQueue`.
    private let pauseQueue = DispatchQueue(label: "com.nukero.netwatch.pause", qos: .utility)
    private var debounceWorkItem: DispatchWorkItem?
    // Accessed ONLY on syncQueue.
    private var scheduler = NetWatchScheduler()
    // Accessed ONLY on failoverQueue.
    private lazy var failover = NetWatchFailover(host: self)
    private var failoverTimer: DispatchSourceTimer?
    private var failoverWatchersReady = false
    private var probeURLIndex = 0
    // Accessed ONLY on pauseQueue.
    private lazy var pauseWatcher = NetWatchPauseWatcher(host: self)
    private var pauseTimer: DispatchSourceTimer?
    // Accessed ONLY on syncQueue.
    private var subscriptionMonitor = SubscriptionRefreshMonitor()
    private lazy var killSwitchGuard = KillSwitchGuard(host: self)
    private var killSwitchTimer: DispatchSourceTimer?
    private var subscriptionTimer: DispatchSourceTimer?
    /// Subscription downloads (up to 15 s each, plus per-server DNS through the bypass worker) run here, never
    /// on `syncQueue`, so failover ticks and wake recovery are not delayed by a slow provider.
    private let subscriptionQueue = DispatchQueue(label: "com.nukero.netwatch.subscriptions", qos: .utility)
    /// Touched only on `syncQueue`: true while a batch runs on `subscriptionQueue`.
    private var subscriptionRefreshInFlight = false
    private var lastWakeAt: Date? = nil
    private enum WatchDirectory { case run, db }
    private var watchers: [WatchDirectory: DispatchSourceFileSystemObject] = [:]
    private var lastDesired: NetWatchDesiredState?
    private var watchersReady = false
    /// Let launchd arm PF before the initial check.
    private let firstFailoverTickDelay: TimeInterval = 15
    /// Grace delay after `off -> on` transition so `LifecycleController.turnOn` finishes arming PF/daemons.
    private let onTransitionGraceDelay: TimeInterval = 7

    private var dynamicStore: SCDynamicStore?
    private var rootPowerPort: io_connect_t = 0
    private var powerNotifyPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0

    func start() {
        setupDynamicStore()
        setupPowerNotifications()
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.installWatch(.run)
            self.installWatch(.db)
            self.reconcileWatches()
            self.startSubscriptionRefreshTimerOnQueue()
        }
        log("nukero-netwatch started (SCDynamicStore + IORegisterForSystemPower + direct core + failover + pause watcher + kill-switch guard)")
        CFRunLoopRun()
    }

    private let logLock = NSLock()
    private let isoLogFormatter = ISO8601DateFormatter()

    func log(_ message: String) {
        logLock.lock()
        defer { logLock.unlock() }
        NetWatchLogRotation.rotateIfNeeded(path: logPath, maxBytes: logMaxBytes)
        let ts = isoLogFormatter.string(from: Date())
        print("[\(ts)] \(message)")
        fflush(stdout)
    }

    private func sanitized(_ text: String) -> String {
        SecretRedactor.redact(String(text.prefix(600))).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - SCDynamicStore (Network Roaming / DNS / IPv4 Changes)
    private func setupDynamicStore() {
        var context = SCDynamicStoreContext(
            version: 0,
            info: UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: SCDynamicStoreCallBack = { _, changedKeys, info in
            guard let info else { return }
            let daemon = Unmanaged<NetWatchDaemon>.fromOpaque(info).takeUnretainedValue()
            let keys = (changedKeys as NSArray?) as? [String] ?? []
            daemon.handleDynamicStoreChange(keys: keys)
        }

        guard let store = SCDynamicStoreCreate(nil, "com.nukero.netwatch" as CFString, callback, &context) else {
            log("Error: failed to create SCDynamicStore")
            return
        }

        let watchedKeys = [
            "State:/Network/Global/IPv4",
            "State:/Network/Global/DNS"
        ] as CFArray

        if !SCDynamicStoreSetNotificationKeys(store, watchedKeys, nil) {
            log("Error: failed to set SCDynamicStore notification keys")
            return
        }

        guard let runLoopSource = SCDynamicStoreCreateRunLoopSource(nil, store, 0) else {
            log("Error: failed to create SCDynamicStore run loop source")
            return
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        self.dynamicStore = store
    }

    private func handleDynamicStoreChange(keys: [String]) {
        syncQueue.async { [weak self] in
            guard let self else { return }
            if self.scheduler.networkChanged(keys: keys, now: Date()) {
                self.armDebounceOnQueue()
            }
            // DNS-only changes include our own dns-sync echo; only a new IPv4 path restarts the
            // outage clock (otherwise the echo would postpone failover forever).
            if keys.contains("State:/Network/Global/IPv4") {
                self.reconcileWatches()
                self.failoverQueue.async { [weak self] in
                    guard let self else { return }
                    let delay = self.failover.networkChanged()
                    self.scheduleFailoverTickOnFailoverQueue(after: self.desiredState.pollDelay(active: delay, watching: self.failoverWatchersReady))
                }
            }
        }
    }

    // MARK: - IOKit System Power (Sleep / Wake)
    private func setupPowerNotifications() {
        let callback: IOServiceInterestCallback = { refcon, _, messageType, messageArgument in
            guard let refcon else { return }
            let daemon = Unmanaged<NetWatchDaemon>.fromOpaque(refcon).takeUnretainedValue()
            daemon.handlePowerMessage(messageType: messageType, messageArgument: messageArgument)
        }

        var notifyPort: IONotificationPortRef?
        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        rootPowerPort = IORegisterForSystemPower(refcon, &notifyPort, callback, &powerNotifier)
        guard rootPowerPort != 0, let notifyPort else {
            log("Error: IORegisterForSystemPower failed")
            return
        }

        self.powerNotifyPort = notifyPort
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue(), .commonModes)
    }

    private func handlePowerMessage(messageType: natural_t, messageArgument: UnsafeMutableRawPointer?) {
        // IOKit power messages (IOMessage.h)
        let kIOMsgCanSystemSleep: natural_t = 0xe0000270
        let kIOMsgSystemWillSleep: natural_t = 0xe0000280
        let kIOMsgSystemHasPoweredOn: natural_t = 0xe0000300

        switch messageType {
        case kIOMsgCanSystemSleep, kIOMsgSystemWillSleep:
            if rootPowerPort != 0, let arg = messageArgument {
                IOAllowPowerChange(rootPowerPort, Int(bitPattern: arg))
            }
        case kIOMsgSystemHasPoweredOn:
            syncQueue.async { [weak self] in
                guard let self else { return }
                self.lastWakeAt = Date()
                self.reconcileDesiredState()
                if self.scheduler.wake() {
                    self.armDebounceOnQueue()
                }
            }
            pauseQueue.async { [weak self] in
                guard let self else { return }
                if self.hasPauseState {
                    self.tickPauseWatcherOnPauseQueue(wokeFromPowerEvent: true)
                }
            }
            failoverQueue.async { [weak self] in
                guard let self else { return }
                // Readiness after wake is checked by fact: the tunnel probe runs right after the
                // recovery, and a dead upstream goes through repair and failover.
                let delay = self.failover.networkChanged()
                self.scheduleFailoverTickOnFailoverQueue(after: self.desiredState.pollDelay(active: delay, watching: self.failoverWatchersReady))
            }
        default:
            break
        }
    }

    // MARK: - Guarded Sync Execution
    /// Must be called on syncQueue. Restarts the debounce; the pending request lives in `scheduler`,
    /// so a later event never drops what an earlier one asked for (a wake keeps its recovery).
    private func armDebounceOnQueue() {
        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let request = self.scheduler.beginRecovery() else { return }
            self.recoveryQueue.async {
                let synced = NetWatchRecovery.run(request, host: self)
                self.syncQueue.async {
                    if self.scheduler.endRecovery(syncedAt: synced ? Date() : nil) {
                        self.armDebounceOnQueue()
                    }
                }
            }
        }
        debounceWorkItem = work
        syncQueue.asyncAfter(deadline: .now() + NetWatchScheduler.debounce, execute: work)
    }

    // MARK: - Failover timer
    /// Must be called on failoverQueue. One timer; re-arming replaces the pending deadline.
    private func scheduleFailoverTickOnFailoverQueue(after delay: TimeInterval) {
        if failoverTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: failoverQueue)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let nextDelay = self.failover.tick()
                let effective = self.desiredState.pollDelay(active: nextDelay, watching: self.failoverWatchersReady)
                self.scheduleFailoverTickOnFailoverQueue(after: effective)
            }
            failoverTimer = timer
            timer.schedule(deadline: .now() + delay, leeway: .seconds(2))
            timer.resume()
            return
        }
        failoverTimer?.schedule(deadline: .now() + delay, leeway: .seconds(2))
    }

    // MARK: - Kill-Switch Guard
    /// Must be called on syncQueue. One repeating check of the PF kill-switch (`KillSwitchGuard`).
    private func scheduleKillSwitchCheck(after delay: TimeInterval) {
        if killSwitchTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: syncQueue)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                // Repair a missed pause event and keep the interval anchored at the start of the PF read.
                if self.hasPauseState {
                    self.pauseQueue.async { self.ensurePauseTimerIfActiveOnPauseQueue() }
                }
                let started = ProcessInfo.processInfo.systemUptime
                let nextDelay = self.killSwitchGuard.tick()
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                let cadence = self.killSwitchGuard.consecutiveFailures == 0 ? max(1, nextDelay - elapsed) : nextDelay
                let effective = self.desiredState.pollDelay(active: cadence, watching: self.watchersReady)
                self.scheduleKillSwitchCheck(after: effective)
            }
            killSwitchTimer = timer
            timer.schedule(deadline: .now() + delay, leeway: .milliseconds(250))
            timer.resume()
            return
        }
        killSwitchTimer?.schedule(deadline: .now() + delay, leeway: .milliseconds(250))
    }

    // MARK: - KillSwitchGuardHost
    func readKillSwitch() -> KillSwitchProbe {
        switch PFControl.killSwitchHealth(runner: processRunner) {
        case .armed: return .armed
        case .disarmed(let missing): return .disarmed(missing.map(\.rawValue).joined(separator: ", "))
        case .unknown(let detail): return .unknown(detail)
        }
    }

    func rearmKillSwitch() -> KillSwitchRearm {
        switch LifecycleController.ensureKillSwitchArmed(runner: processRunner) {
        case .armed: return .armed
        case .rearmed(let missing): return .rearmed(missing.map(\.rawValue).joined(separator: ", "))
        case .notWanted: return .notWanted
        case .unknown(let detail): return .unknown(sanitized(detail))
        case .failed(let detail): return .failed(sanitized(detail))
        }
    }

    /// One registration or one outstanding retry per directory, all confined to syncQueue.
    private func installWatch(_ directory: WatchDirectory, retry: DirectoryWatchRetry = .init()) {
        let path = directory == .run ? runDirPath : dbDirPath
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let fd = open(path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            var backoff = retry
            let delay = backoff.nextDelay()
            log("Warning: cannot watch \(path) (errno=\(errno)), retry in \(delay)s")
            syncQueue.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self, backoff] in
                self?.installWatch(directory, retry: backoff)
                self?.reconcileWatches()
            }
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename, .revoke], queue: syncQueue
        )
        source.setEventHandler { [weak self] in
            guard let self, let current = self.watchers[directory] else { return }
            if !current.data.isDisjoint(with: [.delete, .rename, .revoke]) {
                self.watchers.removeValue(forKey: directory)?.cancel()
                self.installWatch(directory)
                self.reconcileWatches()
            } else if directory == .run {
                self.pauseQueue.async { self.ensurePauseTimerIfActiveOnPauseQueue() }
            } else {
                self.reconcileDesiredState()
            }
        }
        source.setCancelHandler { close(fd) }
        watchers[directory] = source
        source.resume()
    }

    /// Re-read both states after any opening attempt, including while a directory is unavailable.
    private func reconcileWatches() {
        pauseQueue.async { [weak self] in self?.ensurePauseTimerIfActiveOnPauseQueue() }
        reconcileDesiredState()
    }

    private func reconcileDesiredState() {
        let desired = desiredState
        let ready = watchers.count == 2
        let previous = lastDesired
        guard previous != desired || watchersReady != ready else { return }
        lastDesired = desired
        watchersReady = ready
        let delay = previous == nil ? firstFailoverTickDelay : onTransitionGraceDelay
        let next = desired.pollDelay(active: delay, watching: ready)
        // Restoring a watcher during ON must never postpone a pending guard check.
        if previous != desired || desired == .off {
            scheduleKillSwitchCheck(after: next)
        }
        failoverQueue.async { [weak self] in
            guard let self else { return }
            self.failoverWatchersReady = ready
            if previous != desired || desired == .off {
                if previous == .on && desired == .off && self.desiredState == .off {
                    _ = self.failover.tick()
                }
                self.scheduleFailoverTickOnFailoverQueue(after: next)
            }
        }
    }

    private func ensurePauseTimerIfActiveOnPauseQueue() {
        guard hasPauseState else {
            cancelPauseTimerOnPauseQueue()
            return
        }
        if pauseTimer == nil {
            tickPauseWatcherOnPauseQueue(wokeFromPowerEvent: false)
        }
    }

    /// Must be called on pauseQueue.
    private func tickPauseWatcherOnPauseQueue(wokeFromPowerEvent: Bool) {
        if let nextDelay = pauseWatcher.tick(wokeFromPowerEvent: wokeFromPowerEvent) {
            schedulePauseTickOnPauseQueue(after: nextDelay)
        } else {
            cancelPauseTimerOnPauseQueue()
        }
    }

    /// Must be called on pauseQueue.
    private func schedulePauseTickOnPauseQueue(after delay: TimeInterval) {
        if pauseTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: pauseQueue)
            timer.setEventHandler { [weak self] in
                self?.tickPauseWatcherOnPauseQueue(wokeFromPowerEvent: false)
            }
            pauseTimer = timer
            timer.schedule(deadline: .now() + delay, leeway: .milliseconds(250))
            timer.resume()
            return
        }
        pauseTimer?.schedule(deadline: .now() + delay, leeway: .milliseconds(250))
    }

    /// Must be called on pauseQueue.
    private func cancelPauseTimerOnPauseQueue() {
        pauseTimer?.cancel()
        pauseTimer = nil
    }

    // MARK: - PauseWatcherHost
    func readPauseSnapshot() -> PauseSnapshot? {
        guard let rawUntil = try? String(contentsOfFile: pauseUntilPath, encoding: .utf8),
              let untilVal = Int(rawUntil.trimmingCharacters(in: .whitespacesAndNewlines)),
              untilVal > 0,
              let rawToken = try? String(contentsOfFile: pauseTokenPath, encoding: .utf8) else {
            return nil
        }
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }
        return PauseSnapshot(pauseUntil: untilVal, token: token)
    }

    func clockSample() -> PauseClockSample {
        MachSleepClock.sample()
    }

    func probeCaptivePortalSuccess(timeout: TimeInterval) -> Bool {
        CaptivePortalProbe.checkSuccess(timeout: timeout)
    }

    func runRearmOn(expectedToken: String, timeout: TimeInterval) -> Int32 {
        do {
            return try StateLock.withLock {
                // A manual OFF or a replacement pause may have won the lock.
                guard readPauseSnapshot()?.token == expectedToken else { return 3 }
                return dispatchInProcess(["on"], stdin: nil).status
            }
        } catch { return 1 }
    }

    func clearPauseFilesAfterFailure(expectedToken: String) {
        _ = try? StateLock.withLock(timeout: 5.0) {
            guard let current = self.readPauseSnapshot(), current.token == expectedToken else {
                return
            }
            let fm = FileManager.default
            if fm.fileExists(atPath: self.pauseUntilPath) {
                try? fm.removeItem(atPath: self.pauseUntilPath)
            }
            if fm.fileExists(atPath: self.pauseTokenPath) {
                try? fm.removeItem(atPath: self.pauseTokenPath)
            }
        }
    }

    func notify(title: String, message: String) {
        UserNotify.send(title: title, message: message)
    }

    // MARK: - NetWatchHost
    /// Direct in-process calls to `LifecycleCore`/`ServerCore` (ADR 0003) are always available.
    var isCLIExecutable: Bool { true }

    private var desiredState: NetWatchDesiredState {
        NetWatchDesiredState(raw: try? String(contentsOfFile: desiredStatePath, encoding: .utf8))
    }

    var isDesiredStateOn: Bool { desiredState == .on }

    var hasPauseState: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: pauseTokenPath) || fm.fileExists(atPath: pauseUntilPath)
    }

    var isCaptivePauseActive: Bool {
        PauseStateStore.isPauseInEffect()
    }

    var activeServerMetadata: Data? {
        FileManager.default.contents(atPath: activeServerMetaPath)
    }

    func isDaemonRunning(_ label: String) -> Bool {
        let result = runLaunchctl(["print", "system/\(label)"], timeout: 5, logFailures: false)
        guard result.status == 0 else { return false }
        if result.stdout.contains("state = running") { return true }
        if let range = result.stdout.range(of: "pid = ") {
            let rest = result.stdout[range.upperBound...]
            if let first = rest.first, first.isASCII && first.isNumber {
                return true
            }
        }
        return false
    }

    func kickstart(_ label: String) {
        do {
            try StateLock.withLock {
                guard isDesiredStateOn, !hasPauseState,
                      NetWatchRecovery.managedDaemons(activeServerMetadata: activeServerMetadata).contains(label),
                      !isDaemonRunning(label) else { return }
                _ = runLaunchctl(["kickstart", "system/\(label)"], timeout: 10, logFailures: true)
            }
        } catch { log("Skipped kickstart: state lock unavailable") }
    }

    func runCLI(_ args: [String], timeout: TimeInterval) {
        _ = dispatchInProcess(args, stdin: nil)
    }

    // MARK: - FailoverHost
    var now: Date { Date() }

    func sleep(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    var isFailoverEnabled: Bool {
        FailoverSettings.readEnabled(settingsPath: failoverSettingsPath)
    }

    var isFailbackEnabled: Bool {
        FailoverSettings.readFailback(settingsPath: failoverSettingsPath)
    }

    var isLowPowerMode: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    var failoverSettingsGeneration: Int {
        FailoverSettings.readGeneration(settingsPath: failoverSettingsPath)
    }

    var failoverBackupOrder: [String]? {
        FailoverSettings.readOrder(settingsPath: failoverSettingsPath)
    }

    var failoverExcludedServers: [String] {
        FailoverSettings.readExcluded(settingsPath: failoverSettingsPath)
    }

    func failoverSettingsSnapshot() -> FailoverSettings.SettingsSnapshot? {
        FailoverSettings.readSnapshot(settingsPath: failoverSettingsPath)
    }

    func pingSingleServer(_ id: String) -> Bool? {
        guard let store = try? ServerStore.load() else { return false }
        let servers = (store["servers"]?.arrayValue ?? []).compactMap { $0.objectValue }
        let activeId = store["activeId"]?.stringValue ?? ""
        let results = ServerCommands.pingServers(servers: servers, activeId: activeId, targetIDs: [id])
        return results.first?["reachable"]?.boolValue ?? false
    }

    var hasPrimaryNetwork: Bool {
        guard let store = dynamicStore,
              let value = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any] else {
            return false
        }
        return value["PrimaryInterface"] != nil
    }

    private lazy var probeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 6
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 1
        // The engine's own HTTP inbound: tests the upstream itself, not sing-box or the system path.
        config.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: 18089,
            kCFNetworkProxiesHTTPSEnable as String: true,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: 18089
        ]
        return URLSession(configuration: config, delegate: NoRedirectDelegate.shared, delegateQueue: nil)
    }()

    /// One request, alternating between two endpoints so one provider's hiccup is not an outage.
    func probeTunnel() -> TunnelProbeResult {
        guard !tunnelProbeURLs.isEmpty else {
            return TunnelProbeResult(ok: false, latencyMs: nil)
        }
        let url = tunnelProbeURLs[probeURLIndex % tunnelProbeURLs.count]
        probeURLIndex &+= 1
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue("close", forHTTPHeaderField: "Connection")

        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var result = TunnelProbeResult(ok: false, latencyMs: nil)
        let started = Date()
        let task = probeSession.dataTask(with: request) { _, response, _ in
            // generate_204 answers exactly 204; a 200/30x is a portal or a middlebox, not the tunnel.
            if let http = response as? HTTPURLResponse, http.statusCode == 204 {
                let ms = max(1, Int((Date().timeIntervalSince(started) * 1000).rounded()))
                lock.lock(); result = TunnelProbeResult(ok: true, latencyMs: ms); lock.unlock()
            }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + 7) == .timedOut {
            task.cancel()
        }
        lock.lock(); defer { lock.unlock() }
        return result
    }

    func runCLICapturing(_ args: [String], stdin: Data?, timeout: TimeInterval) -> CLIResult {
        dispatchInProcess(args, stdin: stdin)
    }

    /// Atomic replace via shared `FailoverSettings.publishState`.
    func publishFailoverState(_ data: Data) {
        do {
            try FailoverSettings.publishState(data, statePath: failoverStatePath)
        } catch {
            log("Failover: cannot publish state file (\(error))")
        }
    }

    // MARK: - Background Subscription Refresh (ADR 0005 v2)

    private func startSubscriptionRefreshTimerOnQueue() {
        subscriptionTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: syncQueue)
        timer.schedule(
            deadline: .now() + 120,
            repeating: SubscriptionRefreshMonitor.pollIntervalSec,
            leeway: .seconds(60)
        )
        timer.setEventHandler { [weak self] in
            self?.runSubscriptionRefreshTickOnQueue()
        }
        timer.resume()
        subscriptionTimer = timer
    }

    private func runSubscriptionRefreshTickOnQueue() {
        guard !subscriptionRefreshInFlight else { return }
        let now = Date().timeIntervalSince1970
        let inWakeGrace = lastWakeAt.map { Date().timeIntervalSince($0) < 30.0 } ?? false
        guard !inWakeGrace else { return }
        let desiredOn = isDesiredStateOn
        guard desiredOn else { return }
        let captive = isCaptivePauseActive
        guard !captive else { return }
        let hasNetwork = dynamicStore.flatMap {
            SCDynamicStoreCopyValue($0, "State:/Network/Global/IPv4" as CFString)
        } != nil
        guard hasNetwork else { return }

        guard let store = try? ServerStore.load() else { return }
        let subs = (store["subscriptions"]?.arrayValue ?? []).compactMap(\.objectValue)
        let candidates = subs.compactMap { sub -> SubscriptionRefreshCandidate? in
            guard let id = sub["id"]?.stringValue, !id.isEmpty else { return nil }
            return SubscriptionRefreshCandidate(
                id: id,
                updatedAt: Int64(sub["updatedAt"]?.intValue ?? 0),
                updateIntervalHours: sub["updateIntervalHours"]?.intValue ?? SubscriptionParser.defaultUpdateIntervalHours
            )
        }
        let dueIds = subscriptionMonitor.dueSubscriptionIds(
            candidates: candidates,
            now: now,
            captivePauseActive: captive,
            inWakeGrace: inWakeGrace,
            desiredOn: desiredOn,
            hasNetwork: hasNetwork
        )
        guard !dueIds.isEmpty, !subscriptionRefreshInFlight else { return }
        subscriptionRefreshInFlight = true

        subscriptionQueue.async { [weak self] in
            var results: [(id: String, ok: Bool, at: TimeInterval, message: String)] = []
            for subId in dueIds {
                guard let self, self.isDesiredStateOn, !self.hasPauseState else { break }
                var interrupted = false
                let outcome = Self.refreshSubscriptionInBackground(id: subId) {
                    interrupted = !self.isDesiredStateOn || self.hasPauseState
                    return !interrupted
                }
                // Turning protection off or pausing is not a server failure: no log line, no backoff.
                if interrupted { break }
                results.append((subId, outcome.ok, Date().timeIntervalSince1970, outcome.message))
            }
            // Logging and monitor state stay on syncQueue (log rotation is not thread-safe).
            self?.syncQueue.async { [weak self] in
                guard let self else { return }
                for r in results {
                    self.log(self.sanitized(r.message))
                    self.subscriptionMonitor.recordResult(id: r.id, succeeded: r.ok, now: r.at)
                }
                self.subscriptionRefreshInFlight = false
            }
        }
    }

    /// Runs on `subscriptionQueue`. The fetch happens outside `StateLock`; only the `servers.json` write takes it.
    /// Returns the outcome and an unsanitized log line (the caller redacts and logs it on `syncQueue`).
    private static func refreshSubscriptionInBackground(id subId: String, canFetch: () -> Bool) -> (ok: Bool, message: String) {
        guard let encoded = try? JSONValue.object(["id": .string(subId)]).encodeData(pretty: false, sortedKeys: true) else {
            return (false, "Subscription background refresh failed for \(subId): cannot encode request")
        }
        let out = SubscriptionCommands.refreshSubscription(
            rawInput: String(decoding: encoded, as: UTF8.self),
            background: true,
            canFetch: canFetch
        )
        if out.isError {
            let msg = out.payload["message"]?.stringValue ?? "error"
            return (false, "Subscription background refresh failed for \(subId): \(msg)")
        }
        let added = out.payload["addedCount"]?.intValue ?? 0
        let updated = out.payload["updatedCount"]?.intValue ?? 0
        let needsReconnect = out.payload["needsReconnect"]?.boolValue ?? false
        return (true, "Subscription background refresh ok for \(subId): +\(added)/~\(updated) needsReconnect=\(needsReconnect)")
    }

    // MARK: - Direct In-Process Core Dispatch (ADR 0003)

    private func encodeServerOutcome(_ outcome: ServerCommands.CommandOutput, label: String) -> CLIResult {
        let data = (try? outcome.payload.encodeData(pretty: false, sortedKeys: false)) ?? Data()
        if outcome.exitCode != 0 {
            let detail = sanitized(String(decoding: data, as: UTF8.self))
            log("Core operation failed: \(label) exit=\(outcome.exitCode)\(detail.isEmpty ? "" : " detail=\(detail)")")
        }
        return CLIResult(status: outcome.exitCode, stdout: data)
    }

    private func encodeLifecycleOutcome(_ outcome: LifecycleOutput, label: String) -> CLIResult {
        if outcome.exitCode != 0 {
            let detail = sanitized(outcome.stderr.isEmpty ? outcome.stdout : outcome.stderr)
            log("Core operation failed: \(label) exit=\(outcome.exitCode)\(detail.isEmpty ? "" : " detail=\(detail)")")
        }
        return CLIResult(status: outcome.exitCode, stdout: Data(outcome.stdout.utf8))
    }

    /// Executes netwatch core operations directly on worker queues via `LifecycleCore`/`ServerCore`
    /// (acquiring `StateLock` inside the core implementations) without spawning `/usr/local/bin/nukero`.
    private func dispatchInProcess(_ args: [String], stdin: Data?) -> CLIResult {
        let label = args.joined(separator: " ")
        switch args {
        case ["on"]:
            return encodeLifecycleOutcome(LifecycleController.turnOn(force: false), label: label)
        case ["resume-if-expired"]:
            return encodeLifecycleOutcome(LifecycleController.resumeIfExpired(), label: label)
        case ["dns-sync"], ["server", "sync-pf"]:
            // Nested core locks are reentrant on this thread. Release between operations.
            do {
                return try StateLock.withLock {
                    guard isDesiredStateOn, !hasPauseState else { return CLIResult(status: 3, stdout: Data()) }
                    if args == ["dns-sync"] {
                        return encodeLifecycleOutcome(LifecycleController.dnsSync(), label: label)
                    }
                    return encodeServerOutcome(ServerCommands.syncPF(), label: label)
                }
            } catch { return CLIResult(status: 1, stdout: Data()) }
        case ["server", "ping", "--json"]:
            guard let store = try? ServerStore.load() else { return CLIResult(status: 1, stdout: Data()) }
            let servers = (store["servers"]?.arrayValue ?? []).compactMap { $0.objectValue }
            let activeId = store["activeId"]?.stringValue ?? ""
            let results = ServerCommands.pingServers(servers: servers, activeId: activeId)
            let data = (try? JSONValue.array(results).encodeData(pretty: false, sortedKeys: false)) ?? Data("[]".utf8)
            return CLIResult(status: 0, stdout: data)
        case ["server", "activate", "--stdin"]:
            let rawInput = stdin.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let outcome = ServerCommands.activateServer(rawInput: rawInput, fromStdin: true)
            return encodeServerOutcome(outcome, label: label)
        default:
            log("Error: unsupported in-process netwatch command '\(label)'")
            return CLIResult(status: 2, stdout: Data())
        }
    }

    /// Runs `/bin/launchctl` via `BoundedProcess` (SETPGROUP + bounded timeout, zero Foundation.Process).
    private func runLaunchctl(_ args: [String], timeout: TimeInterval, logFailures: Bool) -> CommandOutput {
        let result = processRunner.run(launchctlPath, args, timeout: timeout)
        let label = "launchctl " + args.joined(separator: " ")
        if result.timedOut {
            log("Timed out running \(label) after \(Int(timeout))s")
        } else if result.status != 0 && logFailures {
            let detail = sanitized(result.stderr)
            log("Command failed: \(label) exit=\(result.status)\(detail.isEmpty ? "" : " stderr=\(detail)")")
        }
        return result
    }
}

signal(SIGPIPE, SIG_IGN)

// `nukero-netwatch sysnet …`: one-shot system DNS / PF egress tool; install.sh probes it before replacing the daemon.
let cliArguments = Array(CommandLine.arguments.dropFirst())
if cliArguments.first == "sysnet" {
    let result = SysNetCLI.main(Array(cliArguments.dropFirst()))
    print(result.output)
    exit(result.code)
}

NetWatchDaemon.shared.start()
