import Foundation
import NukeroSchema

/// One sentence about automatic failover, shared by the Overview and the Servers tab.
public extension NukeroViewModel {
    var nextFailoverBackup: ServerProfile? {
        FailoverPreview.next(
            servers: servers,
            activeId: activeServer?.id,
            latencies: serverLatencies,
            order: failoverBackupOrder,
            excluded: failoverExcluded
        )
    }

    var failoverSummaryText: String {
        guard isFailoverAvailable else { return L("Статус автопереключения недоступен") }
        guard autoFailoverEnabled else { return L("Выключено: при сбое сервера интернет пропадёт") }
        if let preferred = preferredServerWhileOnFallback {
            return L("Сейчас на запасном; вернёмся на %@", preferred.name)
        }
        if let backup = nextFailoverBackup {
            return failoverBackupOrder == nil
                ? L("При сбое — на %@ (выбран автоматически)", backup.name)
                : L("При сбое — на %@ (ваш порядок)", backup.name)
        }
        return L("При сбое Nukero сам выберет рабочий сервер")
    }
}
