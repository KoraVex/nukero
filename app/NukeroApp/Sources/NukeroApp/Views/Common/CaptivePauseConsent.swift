import AppKit
import Foundation

/// Asks before starting the Wi-Fi (captive portal) pause: for its duration ordinary traffic bypasses the VPN.
@MainActor
public enum CaptivePauseConsent {
    public static var title: String { L("Поставить защиту на паузу?") }

    public static func message(seconds: Int) -> String {
        L("На время паузы (%@ мин) весь обычный трафик этого Mac пойдёт напрямую, без VPN: сайты и сеть Wi-Fi увидят ваш реальный IP. Используйте паузу только чтобы войти на страницу авторизации. Песочница (GID 888) останется заблокированной, защита вернётся автоматически.", "\(max(1, seconds / 60))")
    }

    /// Modal confirmation; `true` only if the user chose to pause.
    public static func confirm(seconds: Int) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message(seconds: seconds)
        alert.addButton(withTitle: L("Пауза"))
        alert.addButton(withTitle: L("Отмена"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}
