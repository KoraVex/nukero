import Foundation
import Observation
import AppKit

@MainActor
@Observable
public final class PauseSessionController {
    public private(set) var pauseEndDate: Date? = nil
    public var isTogglingPause: Bool = false

    public var isPauseActive: Bool {
        guard let end = pauseEndDate else { return false }
        return end.timeIntervalSinceNow > 0
    }

    public var menuBarPauseText: String? {
        guard let endDate = pauseEndDate else { return nil }
        return VGFormatters.formatCountdown(until: endDate)
    }

    private let service: VPNGuardService
    private let onToast: (String, Bool) -> Void
    private let onAdvanceEpoch: () -> UInt64
    private let onCurrentEpoch: () -> UInt64
    private let onIsTogglingPower: () -> Bool
    private let onIsProtectionActive: () -> Bool
    private let onRefreshStatus: (Bool, UInt64?) async -> Void
    private let onWakeSettled: () async -> Void

    @ObservationIgnored private var pauseExpirationTask: Task<Void, Never>?
    @ObservationIgnored private var isResumingFromPause: Bool = false
    @ObservationIgnored nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []

    public init(
        service: VPNGuardService = .shared,
        onToast: @escaping (String, Bool) -> Void,
        onAdvanceEpoch: @escaping () -> UInt64,
        onCurrentEpoch: @escaping () -> UInt64,
        onIsTogglingPower: @escaping () -> Bool,
        onIsProtectionActive: @escaping () -> Bool,
        onRefreshStatus: @escaping (Bool, UInt64?) async -> Void,
        onWakeSettled: @escaping () async -> Void
    ) {
        self.service = service
        self.onToast = onToast
        self.onAdvanceEpoch = onAdvanceEpoch
        self.onCurrentEpoch = onCurrentEpoch
        self.onIsTogglingPower = onIsTogglingPower
        self.onIsProtectionActive = onIsProtectionActive
        self.onRefreshStatus = onRefreshStatus
        self.onWakeSettled = onWakeSettled
    }

    deinit {
        pauseExpirationTask?.cancel()
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    public func bootstrapFromLocalPauseIfNeeded() {
        if let initialPauseEnd = service.readLocalPauseUntil() {
            setPauseEndDate(initialPauseEnd)
        }
    }

    public func startWorkspaceObservers() {
        guard workspaceObservers.isEmpty else { return }

        let sleepObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Do not spawn `sudo vpnguard on` on willSleep: macOS freezes userland mid-command
            // and causes state.lock contention on wake (handled by pause-watcher, vpnguard-netwatch, and didWake).
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pauseExpirationTask?.cancel()
                self.pauseExpirationTask = nil
            }
        }

        let wakeObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let end = self.pauseEndDate, end.timeIntervalSinceNow <= 0 {
                    await self.handlePauseExpiration()
                } else if let localEnd = self.service.readLocalPauseUntil() {
                    self.setPauseEndDate(localEnd)
                } else {
                    try? await self.service.resumeIfExpired()
                    await self.onRefreshStatus(true, nil)
                }
                await self.onWakeSettled()
            }
        }

        workspaceObservers = [sleepObs, wakeObs]
    }

    public func pauseForWifi(seconds: Int = 300) async {
        guard !isTogglingPause && !onIsTogglingPower() else { return }
        isTogglingPause = true
        defer { isTogglingPause = false }

        let opEpoch = onAdvanceEpoch()

        do {
            onToast(L("Включение режима авторизации Wi-Fi (Captive Portal)..."), false)
            let endDate = try await service.pauseProtection(seconds: seconds)
            guard opEpoch == onCurrentEpoch() else { return }
            setPauseEndDate(endDate)
            await onRefreshStatus(true, opEpoch)
            let mins = seconds / 60
            onToast(L("Режим авторизации Wi-Fi (%@ мин) активен. Защита вернётся автоматически.", "\(mins)"), false)
        } catch {
            guard opEpoch == onCurrentEpoch() else { return }
            onToast(L("Ошибка паузы: %@", "\(error.localizedDescription)"), true)
            await onRefreshStatus(true, opEpoch)
        }
    }

    public func resumeFromPauseNow() async {
        guard !isTogglingPause && !onIsTogglingPower() else { return }
        isTogglingPause = true
        defer { isTogglingPause = false }

        let opEpoch = onAdvanceEpoch()

        do {
            onToast(L("Возобновление защиты VPNGuard..."), false)
            try await service.turnOn()
            guard opEpoch == onCurrentEpoch() else { return }
            setPauseEndDate(nil)
            await onRefreshStatus(false, opEpoch)
            onToast(L("Защита VPNGuard восстановлена"), false)
        } catch {
            guard opEpoch == onCurrentEpoch() else { return }
            onToast(L("Ошибка возобновления: %@", "\(error.localizedDescription)"), true)
            await onRefreshStatus(true, opEpoch)
        }
    }

    public func setPauseEndDate(_ date: Date?) {
        pauseEndDate = date
        pauseExpirationTask?.cancel()
        pauseExpirationTask = nil

        guard let target = date else { return }

        let delay = target.timeIntervalSinceNow
        if delay <= 0 {
            Task { await handlePauseExpiration() }
            return
        }

        pauseExpirationTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(0.05, delay) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard let self, !Task.isCancelled else { return }
            self.pauseExpirationTask = nil
            await self.handlePauseExpiration()
        }
    }

    public func handlePauseExpiration() async {
        guard !isResumingFromPause else { return }
        isResumingFromPause = true
        defer { isResumingFromPause = false }

        do {
            try await service.resumeIfExpired()
            setPauseEndDate(nil)
            await onRefreshStatus(false, nil)
            if onIsProtectionActive() {
                onToast(L("Пауза завершена: защита снова активна"), false)
            }
        } catch {
            await onRefreshStatus(true, nil)
        }
    }
}
