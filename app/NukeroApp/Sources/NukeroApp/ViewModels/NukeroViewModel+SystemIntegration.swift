import Foundation

/// LaunchAgent-based launch at login.
extension NukeroViewModel {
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
