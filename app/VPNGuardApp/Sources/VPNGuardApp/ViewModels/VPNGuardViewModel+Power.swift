import Foundation

/// Two-phase power toggle guarded by `stateEpoch`.
extension VPNGuardViewModel {
    // MARK: - Power Toggle (Two-Phase Activation + stateEpoch)
    public func toggleProtection(force: Bool = false) async {
        guard !isTogglingPower else { return }
        let previousState = protectionState
        let targetState = force ? true : !isKillSwitchArmed
        stateEpoch &+= 1
        let opEpoch = stateEpoch
        statusTask?.cancel()
        exitIpTask?.cancel()
        protectionState = targetState ? .turningOn : .turningOff

        do {
            if targetState {
                showToast(L("Включение защиты VPNGuard..."), isError: false)
                try await service.turnOn(force: force)
                guard opEpoch == stateEpoch else { return }
                pauseController.setPauseEndDate(nil)
                await refreshStatus(fast: true, expectedEpoch: opEpoch)
                guard opEpoch == stateEpoch else { return }
                if isTogglingPower {
                    // Fallback if fetchStatus transiently failed right after a successful turnOn()
                    protectionState = service.isUtunInterfaceUp(name: "utun99")
                        ? .on(exitIP: .loading)
                        : .tunnelRecovering
                }
                if isProtectionActive {
                    showToast(L("Защита VPNGuard активирована"), isError: false)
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
                if isTogglingPower {
                    protectionState = .off
                }
                if !isKillSwitchArmed {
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
