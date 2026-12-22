import Foundation
import Combine
import Network

/// Visibility-aware status polling, utun99 reconciliation, NWPathMonitor and `nukero status` refresh.
extension NukeroViewModel {
    // MARK: - Hybrid Status Polling (Visibility-Aware, Zero Background Spam)
    public func setControlCenterVisible(_ visible: Bool) {
        let wasVisible = isAnyUIVisible
        isControlCenterVisible = visible
        handleUIVisibilityTransition(wasVisible: wasVisible, isNowVisible: isAnyUIVisible)
    }

    public func setPopoverVisible(_ visible: Bool) {
        let wasVisible = isAnyUIVisible
        isPopoverVisible = visible
        handleUIVisibilityTransition(wasVisible: wasVisible, isNowVisible: isAnyUIVisible)
    }

    private func handleUIVisibilityTransition(wasVisible: Bool, isNowVisible: Bool) {
        syncTimersForActivity()
        guard !wasVisible && isNowVisible else { return }
        guard !isTogglingPower, !isTogglingPause else { return }
        // Opening a window is a fresh chance for an exit IP that failed to resolve earlier.
        exitIPRetryCount = 0
        if Date().timeIntervalSince(lastPeriodicSyncAt) >= 10.0 {
            if !isStatusRefreshInFlight {
                scheduleStatusRefresh(fast: true)
            }
        } else {
            ensureExitIPResolution()
        }
    }

    private func reconcileUtunPresence(_ utunUp: Bool) {
        if !utunUp && isProtectionActive && !isTogglingPower && !isTogglingPause {
            stateEpoch &+= 1
            exitIpTask?.cancel()
            statusError = L("Проверяем защиту…")
            serverFailoverController.resetHealthIndicators()
            scheduleStatusRefresh(fast: true)
        } else if utunUp && !isProtectionActive && !isTogglingPower && !isTogglingPause {
            scheduleStatusRefresh(fast: true)
        }
    }

    public func startTimers() {
        timersStarted = true
        syncTimersForActivity()
    }

    func syncTimersForActivity() {
        guard timersStarted else { return }
        let needsNativeProbe = isAnyUIVisible || isTunnelRecovering
        let needsPeriodicSync = isAnyUIVisible || isKillSwitchArmed || isPauseActive
        let needsHealthProbe = isAnyUIVisible

        if needsNativeProbe {
            if nativeProbeCancellable == nil {
                // NWPathMonitor handles immediate utun99/interface transitions; keep only a low-rate fallback check
                nativeProbeCancellable = Timer.publish(every: 15.0, tolerance: 3.0, on: .main, in: .common)
                    .autoconnect()
                    .sink { [weak self] _ in
                        guard let self else { return }
                        guard self.isAnyUIVisible || self.isTunnelRecovering else { return }
                        let utunUp = self.service.isUtunInterfaceUp(name: "utun99")
                        self.reconcileUtunPresence(utunUp)
                    }
            }
        } else {
            nativeProbeCancellable?.cancel()
            nativeProbeCancellable = nil
        }

        if needsPeriodicSync {
            let desiredInterval: TimeInterval = isAnyUIVisible ? 45.0 : 180.0
            let desiredTolerance: TimeInterval = isAnyUIVisible ? 5.0 : 20.0
            if periodicSyncCancellable == nil || periodicSyncInterval != desiredInterval {
                periodicSyncCancellable?.cancel()
                periodicSyncInterval = desiredInterval
                periodicSyncCancellable = Timer.publish(every: desiredInterval, tolerance: desiredTolerance, on: .main, in: .common)
                    .autoconnect()
                    .sink { [weak self] now in
                        guard let self, !self.isTogglingPower, !self.isTogglingPause else { return }
                        let minInterval: TimeInterval = self.isAnyUIVisible ? 44.0 : 175.0
                        guard now.timeIntervalSince(self.lastPeriodicSyncAt) >= minInterval else { return }
                        if !self.isAnyUIVisible && !self.isKillSwitchArmed && !self.isPauseActive {
                            return
                        }
                        self.scheduleStatusRefresh(fast: true)
                    }
            }
        } else {
            periodicSyncCancellable?.cancel()
            periodicSyncCancellable = nil
            periodicSyncInterval = 0
        }

        if needsHealthProbe {
            if healthProbeCancellable == nil {
                healthProbeCancellable = Timer.publish(every: 30.0, tolerance: 4.0, on: .main, in: .common)
                    .autoconnect()
                    .sink { [weak self] now in
                        guard let self else { return }
                        // The probe only feeds the UI; nukero-netwatch watches the tunnel in the background.
                        guard self.isAnyUIVisible else { return }
                        self.lastHealthPollAt = now
                        Task { [weak self] in
                            await self?.refreshTunnelHealth()
                        }
                    }
            }
        } else {
            healthProbeCancellable?.cancel()
            healthProbeCancellable = nil
        }
    }

    // MARK: - NWPathMonitor for UI Network-Switch & utun99 State Refresh
    func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        self.pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let utun99Present = path.availableInterfaces.contains { $0.name == "utun99" }
            let interfaces = path.availableInterfaces
                .filter { !$0.name.hasPrefix("utun") }
                .map { "\($0.name):\($0.type)" }
                .sorted()
                .joined(separator: ",")
            let gateways = path.gateways.map(\.debugDescription).sorted().joined(separator: ",")
            let signature = "\(path.status)|\(interfaces)|\(gateways)|utun99=\(utun99Present)"
            let satisfied = (path.status == .satisfied)

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isNetworkSatisfied = satisfied
                if self.lastPathSignature == nil {
                    self.lastPathSignature = signature
                    return
                }
                guard signature != self.lastPathSignature else { return }
                self.lastPathSignature = signature

                // React immediately to utun99 drop or recovery without polling getifaddrs every 2.5s
                self.reconcileUtunPresence(utun99Present || self.service.isUtunInterfaceUp(name: "utun99"))

                guard satisfied else { return }
                self.networkChangeTask?.cancel()
                self.networkChangeTask = Task { @MainActor [weak self] in
                    let graceDelay = max(0.0, self?.wakeGraceUntil?.timeIntervalSinceNow ?? 0.0)
                    let totalNs = UInt64(max(3.5, graceDelay) * 1_000_000_000.0)
                    try? await Task.sleep(nanoseconds: totalNs)
                    guard let self, !Task.isCancelled, self.isNetworkSatisfied else { return }
                    if self.isProtectionActive || self.service.isUtunInterfaceUp(name: "utun99") {
                        await self.refreshStatus(fast: false)
                        await self.refreshTunnelHealth()
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
    }

    private func scheduleStatusRefresh(fast: Bool) {
        statusTask?.cancel()
        statusTask = Task { @MainActor [weak self] in
            await self?.refreshStatus(fast: fast)
        }
    }

    /// The running server's name as the backend reports it. The loaded list can lag behind a
    /// switch netwatch made (it is re-read with a throttle), so it is looked up by the status's id.
    var displayedActiveServerName: String? {
        if let id = status.activeServerId, !id.isEmpty,
           let listed = servers.first(where: { $0.id == id }) {
            return listed.name
        }
        if let name = status.activeServerName, !name.isEmpty {
            return name
        }
        return activeServer?.name
    }

    /// "City, CC (AS… Org)" → ("City, CC", "AS… Org") for a compact row with the org in a tooltip.
    nonisolated static func splitExitLocation(_ raw: String?) -> (place: String, org: String?)? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        guard trimmed.hasSuffix(")"), let open = trimmed.range(of: " (", options: .backwards) else {
            return (trimmed, nil)
        }
        let place = String(trimmed[..<open.lowerBound]).trimmingCharacters(in: .whitespaces)
        let org = String(trimmed[open.upperBound..<trimmed.index(before: trimmed.endIndex)])
        guard !place.isEmpty else { return (trimmed, nil) }
        return (place, org.isEmpty ? nil : org)
    }

    /// Delays of the exit-IP attempts for one server: the first runs at once, the rest back off.
    nonisolated static let exitIPRetryDelays: [TimeInterval] = [0, 5, 15, 30]

    func scheduleBackgroundExitIPResolution(after delay: TimeInterval = 0) {
        exitIpTask?.cancel()
        let epoch = stateEpoch
        exitIPResolutionGeneration &+= 1
        let generation = exitIPResolutionGeneration
        isExitIPResolutionPending = true
        exitIpTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.exitIPResolutionGeneration == generation {
                    self.isExitIPResolutionPending = false
                }
            }
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard let self, !Task.isCancelled else { return }
            await self.refreshStatus(fast: false, expectedEpoch: epoch)
            guard !Task.isCancelled, self.exitIPResolutionGeneration == generation else { return }
            self.isExitIPResolutionPending = false
            self.ensureExitIPResolution()
        }
    }

    /// Keeps the exit IP of the running server known while a window shows it: a fast status never
    /// looks it up, and a full one can time out on a slow uplink, so a missing IP is looked up
    /// again with backoff (`exitIPRetryDelays`) instead of leaving the row blank until the next
    /// periodic sync.
    func ensureExitIPResolution() {
        guard isProtectionActive, (status.exitIp ?? "").isEmpty else {
            if isProtectionActive { exitIPRetryCount = 0 }
            return
        }
        guard isAnyUIVisible, !isExitIPResolutionPending, !isTogglingPower, !isTogglingPause else { return }
        if exitIPRetryServerId != status.activeServerId {
            exitIPRetryServerId = status.activeServerId
            exitIPRetryCount = 0
        }
        let delays = Self.exitIPRetryDelays
        guard exitIPRetryCount < delays.count else { return }
        let delay = delays[exitIPRetryCount]
        exitIPRetryCount += 1
        scheduleBackgroundExitIPResolution(after: delay)
    }

    /// Whether a status without an exit IP should keep the remembered one: protection stays on
    /// and the same server runs. A fast status never looks the IP up, and a full one may simply
    /// have timed out; neither means the exit changed.
    nonisolated static func shouldKeepExitIP(previous: SystemStatus, new: SystemStatus) -> Bool {
        guard (new.exitIp ?? "").isEmpty, new.isProtectionOn, previous.isProtectionOn,
              let prevIp = previous.exitIp, !prevIp.isEmpty else { return false }
        return new.activeServerId != nil && new.activeServerId == previous.activeServerId
            && new.captivePauseActive != true && previous.captivePauseActive != true
    }

    public func refreshStatus(fast: Bool = true, expectedEpoch: UInt64? = nil) async {
        let epoch = expectedEpoch ?? stateEpoch
        guard epoch == stateEpoch else { return }
        statusRequest &+= 1
        let request = statusRequest
        isStatusRefreshInFlight = true
        defer {
            if request == statusRequest {
                isStatusRefreshInFlight = false
            }
        }
        do {
            let newStatus = try await service.fetchStatus(fast: fast)
            guard epoch == stateEpoch, request == statusRequest, !Task.isCancelled else { return }

            // The active server can change outside the app (CLI, netwatch, another window):
            // a remembered exit IP then belongs to the previous server and must not be kept.
            if statusError == nil, newStatus.tunnelConfirmed, status.tunnelConfirmed,
               Self.shouldKeepExitIP(previous: status, new: newStatus) {
                status = newStatus.retainingExit(from: status)
            } else {
                status = newStatus
            }
            statusError = nil
            lastSuccessfulStatusAt = Date()

            let activePauseEnd: Date?
            if newStatus.tunnelConfirmed {
                activePauseEnd = nil
            } else if let ts = newStatus.pauseUntil, ts > Date().timeIntervalSince1970 {
                activePauseEnd = Date(timeIntervalSince1970: ts)
            } else if newStatus.captivePauseActive != false, let localEnd = service.readLocalPauseUntil() {
                activePauseEnd = localEnd
            } else {
                activePauseEnd = nil
            }

            let isCaptivePaused = !newStatus.tunnelConfirmed
                && (activePauseEnd != nil || newStatus.captivePauseActive == true)

            if newStatus.tunnelConfirmed {
                if let resolvedIp = self.status.exitIp, !resolvedIp.isEmpty {
                    self.protectionState = .on(exitIP: .resolved(resolvedIp))
                } else if fast {
                    self.protectionState = .on(exitIP: .loading)
                } else {
                    self.protectionState = .on(exitIP: .failed)
                }
            } else if isCaptivePaused {
                self.protectionState = .off
            } else if newStatus.pfEnabled && newStatus.pfActive == true {
                self.protectionState = .tunnelRecovering
            } else {
                self.protectionState = .off
            }

            FeedbackService.shared.recordProtection(
                active: protectionState.isProtectionActive,
                recovering: protectionState.isTunnelRecovering
            )
            self.lastPeriodicSyncAt = Date()
            reloadServersIfActiveChanged(statusActiveId: newStatus.activeServerId, fast: fast)
            serverFailoverController?.applyBackendFailover(newStatus.failover)
            pauseController.setPauseEndDate(activePauseEnd)
            TrafficMonitorService.shared.configure(url: newStatus.clashApiUrl, secret: newStatus.clashApiSecret)
            TrafficMonitorService.shared.updateSession(
                pid: protectionState.isProtectionActive ? newStatus.singboxRunning.pid : nil,
                serverID: protectionState.isProtectionActive ? newStatus.activeServerId : nil
            )
            TrafficHistoryRecorder.shared.statusDidChange(
                protectionActive: protectionState.isProtectionActive,
                singboxPid: newStatus.singboxRunning.pid,
                serverId: newStatus.activeServerId
            )
            ensureExitIPResolution()
        } catch {
            guard epoch == stateEpoch, request == statusRequest, !Task.isCancelled else { return }
            // Preserve previous protectionState on transient CLI/lock errors instead of falsely showing .off.
            self.statusError = error.localizedDescription
        }
    }

    /// Minimum gap between re-reads for the same reported server, should the list stay out of step.
    static let serverListResyncInterval: TimeInterval = 30

    /// True when the backend reports a different active server than the loaded list marks.
    /// An older backend without `activeServerId` never forces a reload.
    nonisolated static func isServerListStale(statusActiveId: String?, listedActiveId: String?) -> Bool {
        guard let statusActiveId, !statusActiveId.isEmpty else { return false }
        return statusActiveId != listedActiveId
    }

    /// Re-reads the server list when the active server was switched outside the app, so the
    /// cards, the «Активен» badge and the exit card name the server that actually runs.
    private func reloadServersIfActiveChanged(statusActiveId: String?, fast: Bool) {
        guard let controller = serverFailoverController,
              Self.isServerListStale(statusActiveId: statusActiveId, listedActiveId: controller.activeServer?.id),
              let statusActiveId,
              !controller.isLoadingServers, !controller.isUpdatingServer, controller.activatingServerId == nil
        else { return }
        if let last = lastServerListResync, last.activeId == statusActiveId,
           Date().timeIntervalSince(last.at) < Self.serverListResyncInterval {
            return
        }
        lastServerListResync = (statusActiveId, Date())
        Task { @MainActor [weak self] in
            await self?.loadServers()
            self?.ensureExitIPResolution()
        }
    }
}
