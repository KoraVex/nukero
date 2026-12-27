import Foundation

/// Two-phase power toggle guarded by `stateEpoch`.
extension NukeroViewModel {
    // MARK: - Power Toggle (Two-Phase Activation + stateEpoch)
    public func toggleProtection(force: Bool = false) async {
        await setProtection(enabled: force || !isKillSwitchArmed, force: force)
    }

    /// Onboarding has an explicit target even when PF is armed and the tunnel is recovering.
    func enableProtection() async {
        guard !isProtectionActive else { return }
        await setProtection(enabled: true, force: false)
    }

    private func setProtection(enabled targetState: Bool, force: Bool) async {
        guard !isTogglingPower else { return }
        if statusError != nil {
            await refreshStatus(fast: true)
            return
        }
        let previousState = protectionState
        stateEpoch &+= 1
        let opEpoch = stateEpoch
        statusTask?.cancel()
        exitIpTask?.cancel()
        protectionState = targetState ? .turningOn : .turningOff

        do {
            if targetState {
                showToast(L("Включение защиты Nukero..."), isError: false)
                try await service.turnOn(force: force)
                guard opEpoch == stateEpoch else { return }
                pauseController.setPauseEndDate(nil)
                await refreshStatus(fast: true, expectedEpoch: opEpoch)
                guard opEpoch == stateEpoch else { return }
                if isTogglingPower { protectionState = previousState }
                if isProtectionActive {
                    showToast(L("Защита Nukero активирована"), isError: false)
                    scheduleBackgroundExitIPResolution()
                } else if isTunnelRecovering {
                    showToast(L("PF Kill-Switch включён, туннель запускается…"), isError: true)
                } else {
                    showToast(L("Не удалось подтвердить запуск туннеля"), isError: true)
                }
            } else {
                showToast(L("Отключение защиты..."), isError: false)
                try await service.turnOff()
                guard opEpoch == stateEpoch else { return }
                pauseController.setPauseEndDate(nil)
                await refreshStatus(fast: true, expectedEpoch: opEpoch)
                guard opEpoch == stateEpoch else { return }
                if isTogglingPower { protectionState = previousState }
                if presentation == .off {
                    showToast(L("Защита отключена"), isError: false)
                } else {
                    showToast(L("Не удалось подтвердить отключение защиты"), isError: true)
                }
            }
        } catch {
            guard opEpoch == stateEpoch else { return }
            showToast(error.localizedDescription, isError: true)
            protectionState = previousState
            await refreshStatus(fast: true, expectedEpoch: opEpoch)
        }
    }
}
