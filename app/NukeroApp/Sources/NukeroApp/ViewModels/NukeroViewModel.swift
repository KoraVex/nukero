import Foundation
import Observation
import SwiftUI
import AppKit
import Combine
import Network

/// App-wide state: stored properties, controller wiring and toasts live here; behaviour is split into
/// extensions: `+StatusPolling`, `+Power`, `+AppUpdate`, `+SystemIntegration`, `+DomainForwarding`.
@MainActor
@Observable
public final class NukeroViewModel {
    // MARK: - Domain Controllers
    @ObservationIgnored public private(set) var diagnosticsController: DiagnosticsController!
    @ObservationIgnored public private(set) var pauseController: PauseSessionController!
    @ObservationIgnored public private(set) var rulesStore: RulesStore!
    @ObservationIgnored public private(set) var serverFailoverController: ServerFailoverController!
    @ObservationIgnored public private(set) var lanAllowController: LanAllowController!

    // MARK: - Published Core State
    public var status: SystemStatus = .initial
    public internal(set) var protectionState: ProtectionState = .off {
        didSet {
            notifyTunnelTransitionIfNeeded(from: oldValue, to: protectionState)
            FeedbackService.shared.recordProtection(
                active: protectionState.isProtectionActive,
                recovering: protectionState.isTunnelRecovering
            )
            syncTimersForActivity()
        }
    }
    /// Feedback sheet, opened from the sidebar or the rating prompt on the dashboard (ADR 0009).
    public var showingFeedbackSheet: Bool = false
    @ObservationIgnored private var lastTunnelNotificationAt: Date = .distantPast
    var lastSuccessfulStatusAt: Date?
    @ObservationIgnored var statusRequest: UInt64 = 0
    @ObservationIgnored var isStatusRefreshInFlight: Bool = false
    @ObservationIgnored var periodicSyncInterval: TimeInterval = 0
    public var statusError: String? = nil

    public var isProtectionActive: Bool { presentation == .active }
    public var isKillSwitchArmed: Bool { protectionState.isKillSwitchArmed }
    public var isTunnelRecovering: Bool { presentation == .recovering }
    public var isTogglingPower: Bool { protectionState.isTogglingPower }
    public var isResolvingExitIP: Bool { protectionState.isResolvingExitIP }

    // Navigation & UI Messages
    public var requestedNavigationSection: NavigationSection? = nil
    public var requestedOpenUpdateSheet: Bool = false
    public var toastMessage: String? = nil
    public var toastIsError: Bool = false

    // System Integration & Browser
    public var launchAtLogin: Bool = false
    public var isLaunchingBrowser: Bool = false
    public var hasSupportedBrowser: Bool = true

    // Self-Update State (stored in UserDefaults so ad-hoc signature stays intact)
    static let sourceRepoPathKey = "sourceRepoPath"
    public var sourceRepoPath: String
    public var isUpdatingApp: Bool = false
    public var isCheckingUpdates: Bool = false
    public var updateCheckResult: UpdateCheckResult? = nil
    public var updateLogOutput: String? = nil

    // Services & Timers
    @ObservationIgnored let service: NukeroService
    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []
    @ObservationIgnored var nativeProbeCancellable: AnyCancellable?
    @ObservationIgnored var periodicSyncCancellable: AnyCancellable?
    @ObservationIgnored var healthProbeCancellable: AnyCancellable?
    @ObservationIgnored var pathMonitor: NWPathMonitor?
    @ObservationIgnored var lastPathSignature: String? = nil
    @ObservationIgnored var networkChangeTask: Task<Void, Never>?
    @ObservationIgnored var statusTask: Task<Void, Never>?
    @ObservationIgnored var exitIpTask: Task<Void, Never>?
    /// A full status (exit-IP lookup) is scheduled or running; set and cleared only by
    /// `scheduleBackgroundExitIPResolution`, so a fast refresh never cancels it midway.
    /// Observed: the menu bar shows «определяем» while it is set.
    var isExitIPResolutionPending: Bool = false
    @ObservationIgnored var exitIPResolutionGeneration: UInt64 = 0
    /// Retries already spent on the exit IP of `exitIPRetryServerId` (reset when it resolves,
    /// the server changes or a window opens).
    @ObservationIgnored var exitIPRetryCount: Int = 0
    @ObservationIgnored var exitIPRetryServerId: String? = nil
    @ObservationIgnored var stateEpoch: UInt64 = 0
    @ObservationIgnored var isNetworkSatisfied: Bool = true
    @ObservationIgnored var wakeGraceUntil: Date? = nil
    @ObservationIgnored var isControlCenterVisible: Bool = false
    @ObservationIgnored var isPopoverVisible: Bool = false
    @ObservationIgnored var timersStarted: Bool = false
    @ObservationIgnored var cachedProcessStart: (pid: Int32, date: Date)? = nil
    @ObservationIgnored var lastPeriodicSyncAt: Date = .distantPast
    /// Last out-of-app server switch the list was re-read for (throttles repeated reloads).
    @ObservationIgnored var lastServerListResync: (activeId: String, at: Date)? = nil
    @ObservationIgnored var lastHealthPollAt: Date = .distantPast

    /// Posts a macOS notification when the tunnel drops under an armed kill-switch or
    /// recovers from it, so a silent loss of connectivity is explained even with all
    /// windows closed. Visible UI already shows the state, and bursts are rate limited.
    private func notifyTunnelTransitionIfNeeded(from old: ProtectionState, to new: ProtectionState) {
        guard let event = TunnelTransitionNotice.event(from: old, to: new) else { return }
        guard !isAnyUIVisible else { return }
        guard NotificationPreferences.isEnabled(NotificationPreferences.tunnelTransitionsKey) else { return }
        let now = Date()
        guard now.timeIntervalSince(lastTunnelNotificationAt) >= TunnelTransitionNotice.minimumInterval else { return }
        lastTunnelNotificationAt = now
        service.sendUserNotification(title: event.title, message: event.message)
    }

    public var isAnyUIVisible: Bool {
        isControlCenterVisible || isPopoverVisible
    }

    public convenience init() {
        self.init(service: .shared, startBackgroundTasks: true)
    }

    internal init(service: NukeroService, startBackgroundTasks: Bool = true) {
        self.service = service
        let home = FileManager.default.homeDirectoryForCurrentUser
        let defaultFallbackRepo = home.appendingPathComponent("Developer/nukero").path
        let storedRepo = UserDefaults.standard.string(forKey: Self.sourceRepoPathKey)
        self.sourceRepoPath = (storedRepo?.isEmpty == false) ? storedRepo! : defaultFallbackRepo
        self.hasSupportedBrowser = true

        self.diagnosticsController = DiagnosticsController(
            service: service,
            onToast: { [weak self] msg, isError in
                self?.showToast(msg, isError: isError)
            },
            onNeedStateSnapshot: { [weak self] in
                guard let self else {
                    return DiagnosticsController.StateSnapshot(
                        isProtectionActive: false,
                        status: .initial,
                        activeServerName: nil
                    )
                }
                return DiagnosticsController.StateSnapshot(
                    isProtectionActive: self.isProtectionActive,
                    status: self.status,
                    activeServerName: self.activeServer?.name,
                    servers: self.servers,
                    transportKind: "sudoCLI"
                )
            }
        )

        self.pauseController = PauseSessionController(
            service: service,
            onToast: { [weak self] msg, isError in
                self?.showToast(msg, isError: isError)
            },
            onAdvanceEpoch: { [weak self] in
                guard let self else { return 0 }
                self.stateEpoch &+= 1
                self.statusTask?.cancel()
                self.exitIpTask?.cancel()
                return self.stateEpoch
            },
            onCurrentEpoch: { [weak self] in
                self?.stateEpoch ?? 0
            },
            onIsTogglingPower: { [weak self] in
                self?.isTogglingPower ?? false
            },
            onIsProtectionActive: { [weak self] in
                self?.isProtectionActive ?? false
            },
            onRefreshStatus: { [weak self] fast, expectedEpoch in
                await self?.refreshStatus(fast: fast, expectedEpoch: expectedEpoch)
            },
            onWakeSettled: { [weak self] in
                guard let self else { return }
                self.wakeGraceUntil = Date().addingTimeInterval(6.0)
                try? await Task.sleep(nanoseconds: 6_200_000_000)
                await self.refreshTunnelHealth()
            }
        )

        self.rulesStore = RulesStore(
            service: service,
            onToast: { [weak self] msg, isError in
                self?.showToast(msg, isError: isError)
            },
            onRefreshStatus: { [weak self] in
                await self?.refreshStatus(fast: true)
            }
        )

        self.serverFailoverController = ServerFailoverController(
            service: service,
            onToast: { [weak self] msg, isError in
                self?.showToast(msg, isError: isError)
            },
            onAdvanceEpoch: { [weak self] in
                guard let self else { return 0 }
                self.stateEpoch &+= 1
                self.statusTask?.cancel()
                self.exitIpTask?.cancel()
                return self.stateEpoch
            },
            onCurrentEpoch: { [weak self] in
                self?.stateEpoch ?? 0
            },
            onRefreshStatus: { [weak self] fast, expectedEpoch in
                await self?.refreshStatus(fast: fast, expectedEpoch: expectedEpoch)
            },
            onReloadRules: { [weak self] in
                await self?.loadRules()
            },
            onNeedEnvSnapshot: { [weak self] in
                guard let self else {
                    return ServerFailoverController.EnvSnapshot(
                        isProtectionActive: false,
                        isTogglingPower: false,
                        isTogglingPause: false,
                        isUpdatingApp: false,
                        wakeGraceUntil: nil
                    )
                }
                return ServerFailoverController.EnvSnapshot(
                    isProtectionActive: self.isProtectionActive,
                    isTogglingPower: self.isTogglingPower,
                    isTogglingPause: self.isTogglingPause,
                    isUpdatingApp: self.isUpdatingApp,
                    wakeGraceUntil: self.wakeGraceUntil
                )
            }
        )

        self.lanAllowController = LanAllowController(
            service: service,
            onToast: { [weak self] msg, isError in
                self?.showToast(msg, isError: isError)
            }
        )

        GitHubReleaseUpdater.shared.setDevRepoActive(hasLocalUpdateScript)
        checkLaunchAtLoginStatus()
        pauseController.bootstrapFromLocalPauseIfNeeded()

        if startBackgroundTasks {
            if let localSecret = service.readLocalApiSecret() {
                TrafficMonitorService.shared.configure(url: "127.0.0.1:9090", secret: localSecret)
            }

            Task { [weak self, service] in
                let envRepo = ProcessInfo.processInfo.environment["NUKERO_REPO_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let (resolvedRepo, browserFound) = await Task.detached(priority: .utility) { () -> (String, Bool) in
                    let fm = FileManager.default
                    let home = fm.homeDirectoryForCurrentUser
                    var candidates: [String] = []
                    if let envRepo, !envRepo.isEmpty {
                        candidates.append(envRepo)
                    }
                    candidates.append(contentsOf: [
                        home.appendingPathComponent("Developer/nukero").path,
                        home.appendingPathComponent("Developer/Nukero").path,
                        home.appendingPathComponent("Projects/nukero").path,
                        home.appendingPathComponent("nukero").path
                    ])
                    let defaultRepo = candidates.first(where: {
                        fm.fileExists(atPath: ($0 as NSString).appendingPathComponent("update.sh"))
                    }) ?? home.appendingPathComponent("Developer/nukero").path
                    let repo: String
                    if let storedRepo, !storedRepo.isEmpty,
                       fm.fileExists(atPath: (storedRepo as NSString).appendingPathComponent("update.sh")) {
                        repo = storedRepo
                    } else {
                        repo = defaultRepo
                    }
                    return (repo, service.findSupportedChromiumBrowser() != nil)
                }.value
                guard let self else { return }
                if self.sourceRepoPath != resolvedRepo {
                    self.sourceRepoPath = resolvedRepo
                }
                self.hasSupportedBrowser = browserFound
                GitHubReleaseUpdater.shared.setDevRepoActive(self.hasLocalUpdateScript)
            }

            let initialStatus: Task<Void, Never> = Task { @MainActor [weak self] in
                await self?.refreshStatus(fast: true)
            }
            self.statusTask = initialStatus

            Task { [weak self] in
                await initialStatus.value
                guard let self else { return }
                async let rulesTask: () = self.loadRules()
                async let serversTask: () = self.loadServers(force: false)
                async let lanTask: () = self.loadLanAllowStatus()
                async let healthTask: () = self.refreshTunnelHealth()
                async let updateTask: () = UpdatePreferences.autoCheckEnabled()
                    ? GitHubReleaseUpdater.shared.checkIfDailyDue() : ()
                _ = await (rulesTask, serversTask, lanTask, healthTask, updateTask)
                if self.isProtectionActive {
                    self.scheduleBackgroundExitIPResolution()
                }
            }
            FeedbackService.shared.contextProvider = { [weak self] in
                FeedbackService.Context(
                    appVersion: GitHubReleaseUpdater.shared.currentVersion,
                    macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                    architecture: GitHubReleaseInfo.currentArchitecture,
                    serverProtocols: self?.servers.map(\.protocol) ?? [],
                    sensitiveLiterals: (self?.servers ?? []).flatMap { [$0.name, $0.host, $0.sni ?? ""] }
                        + [self?.status.relayIp ?? "", self?.status.exitIp ?? ""]
                )
            }
            FeedbackService.shared.startMaintenance()
            startTimers()
            startNetworkMonitor()
            pauseController.startWorkspaceObservers()
        }
    }

    deinit {
        nativeProbeCancellable?.cancel()
        periodicSyncCancellable?.cancel()
        healthProbeCancellable?.cancel()
        networkChangeTask?.cancel()
        statusTask?.cancel()
        exitIpTask?.cancel()
        pathMonitor?.cancel()
    }

    // MARK: - Toast Helpers
    public func dismissToast() {
        self.toastMessage = nil
        self.toastIsError = false
    }

    public func showToast(_ message: String, isError: Bool = false) {
        if isError { FeedbackService.shared.recordError(message) }
        self.toastMessage = message
        self.toastIsError = isError

        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            if self?.toastMessage == message {
                self?.toastMessage = nil
            }
        }
    }
}
