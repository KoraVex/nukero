import Foundation
import NukeroSchema

/// The last successful state is retained for recovery, but cannot confirm a failed poll.
enum ProtectionPresentation: Equatable {
    case checking, unknown, active, recovering, paused, off

    var title: String {
        switch self {
        case .checking: return L("Проверяем защиту…")
        case .unknown: return L("Статус неизвестен")
        case .active: return L("Защита активна")
        case .recovering: return L("Восстанавливаем туннель")
        case .paused: return L("Пауза для Wi-Fi (Captive Portal)")
        case .off: return L("Защита отключена")
        }
    }

    var unconfirmed: Bool { self == .checking || self == .unknown }
}

extension NukeroViewModel {
    var presentation: ProtectionPresentation {
        if isTogglingPower { return .checking }
        if statusError != nil { return .unknown }
        if lastSuccessfulStatusAt == nil { return .checking }
        if isPauseActive || status.captivePauseActive == true { return .paused }
        if protectionState.isProtectionActive { return .active }
        if protectionState.isTunnelRecovering { return .recovering }
        return .off
    }

    var protectionDetail: String {
        switch presentation {
        case .checking: return L("Проверяем…")
        case .unknown:
            guard let date = lastSuccessfulStatusAt else { return L("Повторить проверку") }
            return L("Последняя успешная проверка — %@", date.formatted(date: .abbreviated, time: .standard))
        case .active: return L("Туннель работает. Трафик идёт по вашим правилам.")
        case .paused: return L("Временный режим авторизации Wi-Fi. Песочница GID 888 заблокирована; защита восстановится автоматически.")
        case .recovering: return L("Сетевой фильтр блокирует трафик, назначенный VPN. Исключения могут работать напрямую.")
        case .off: return L("Трафик идёт напрямую. Сетевой фильтр отключён.")
        }
    }
}
