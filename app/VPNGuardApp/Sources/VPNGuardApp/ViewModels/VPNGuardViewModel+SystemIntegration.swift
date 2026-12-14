import Foundation

/// Sandboxed GID 888 browser launcher and the LaunchAgent-based launch at login.
extension VPNGuardViewModel {
    // MARK: - Sandbox Browser Launcher (Non-root GID 888)
    public func refreshBrowserAvailability() {
        hasSupportedBrowser = (service.findSupportedChromiumBrowser() != nil)
    }

    public func launchProtectedBrowser() async {
        guard !isLaunchingBrowser else { return }
        refreshBrowserAvailability()
        guard hasSupportedBrowser else {
            showToast(L("Не найден Chromium-браузер (Chrome, Brave, Edge, Arc, Vivaldi или Chromium)"), isError: true)
            return
        }
        isLaunchingBrowser = true
        defer { isLaunchingBrowser = false }

        do {
            showToast(L("Запуск защищённого браузера (GID 888)..."), isError: false)
            try await service.launchProtectedBrowser()
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    // MARK: - Launch At Login (Single LaunchAgent mechanism for ad-hoc builds)
    public func checkLaunchAtLoginStatus() {
        self.launchAtLogin = LaunchAtLoginManager.shared.isEnabled()
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            self.launchAtLogin = try LaunchAtLoginManager.shared.updateEnabled(enabled)
            showToast(
                enabled ? L("Автозапуск при входе включен") : L("Автозапуск при входе выключен"),
                isError: false
            )
        } catch {
            self.launchAtLogin = LaunchAtLoginManager.shared.isEnabled()
            showToast(L("Не удалось обновить LaunchAgent: %@", "\(error.localizedDescription)"), isError: true)
        }
    }
}
