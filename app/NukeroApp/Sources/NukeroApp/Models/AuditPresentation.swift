import Foundation
import NukeroSchema

/// How a single audit check reads for an ordinary user. The backend ids 1–16 are stable
/// (`AuditRunner`), so plain names live here and the CLI keeps its technical English titles.
public enum AuditCheckState: Equatable, Sendable {
    case passed
    /// Exit checks that need the user's real IP to compare with (`nukero reference acquire`).
    case waitingForReference
    /// Not meaningful in this network (no IPv6).
    case notApplicable
    case degraded
    /// Could not be measured (helper missing, tunnel reconnecting).
    case unknown
    case failed

    public init(_ item: AuditTestItem) {
        switch item.status {
        case .pass: self = .passed
        case .fail: self = .failed
        case .degraded: self = .degraded
        case .unknown:
            if item.detailsKey == "ipv6-unavailable" {
                self = .notApplicable
            } else if item.details.localizedCaseInsensitiveContains("reference") {
                self = .waitingForReference
            } else {
                self = .unknown
            }
        }
    }
}

public enum AuditGroup: Int, CaseIterable, Identifiable, Sendable {
    case killSwitch, dns, isolation, exit

    public var id: Int { rawValue }

    /// Group of a check id; unknown future ids land in «Изоляция программ».
    public static func of(_ id: Int) -> AuditGroup {
        switch id {
        case 1, 6, 7, 13: return .killSwitch
        case 5, 8: return .dns
        case 4, 11, 12: return .exit
        default: return .isolation
        }
    }

    public var title: String {
        switch self {
        case .killSwitch: return L("Kill-switch")
        case .dns: return L("DNS")
        case .isolation: return L("Изоляция программ")
        case .exit: return L("Выход в интернет")
        }
    }

    public var subtitle: String {
        switch self {
        case .killSwitch: return L("Без VPN интернет закрыт")
        case .dns: return L("Адреса сайтов не утекают")
        case .isolation: return L("Каждая часть работает в своей клетке")
        case .exit: return L("Сайты видят сервер, а не вас")
        }
    }

    public var systemImage: String {
        switch self {
        case .killSwitch: return "lock.shield"
        case .dns: return "signpost.right.and.left"
        case .isolation: return "square.split.2x2"
        case .exit: return "arrow.up.forward.circle"
        }
    }
}

public enum AuditPresentation {
    /// Plain name of what the check proves.
    public static func title(for item: AuditTestItem) -> String {
        switch item.id {
        case 1: return L("Блокировка интернета без VPN включена")
        case 2: return L("Движок VPN работает без прав администратора")
        case 3: return L("Другие VPN-клиенты не обходят защиту")
        case 4: return L("Туннель принимает соединения")
        case 5: return L("Адреса сайтов узнаются через туннель")
        case 6: return L("Прямые соединения в обход VPN закрыты")
        case 7: return L("Обход через IPv6 закрыт")
        case 8: return L("DNS-запросы мимо VPN закрыты")
        case 9: return L("Песочница не даёт получить права root")
        case 10: return L("Браузер-песочница настроен верно")
        case 11: return L("Сайты видят IP сервера, а не ваш")
        case 12: return L("Весь трафик идёт через туннель")
        case 13: return L("Сетевой сторож работает")
        case 14: return L("Сессия браузера изолирована")
        case 15: return L("Другие VPN и прокси не мешают")
        case 16: return L("Доступ песочницы к домашней сети ограничен")
        default: return item.name
        }
    }

    /// One short line under the title: what a pass means, or what is going on otherwise.
    public static func explanation(for item: AuditTestItem) -> String {
        switch AuditCheckState(item) {
        case .passed: return passedExplanation(item.id)
        case .waitingForReference: return L("Нужно сравнить с вашим настоящим IP.")
        case .notApplicable: return L("В этой сети нет IPv6 — утечка по нему сейчас невозможна.")
        case .degraded: return L("Работает, но не полностью. Подробности — ниже.")
        case .unknown: return L("Не удалось проверить. Попробуйте ещё раз через минуту.")
        case .failed: return L("Проблема! Откройте подробности или отправьте отчёт в поддержку.")
        }
    }

    private static func passedExplanation(_ id: Int) -> String {
        switch id {
        case 1: return L("Если туннель упадёт, трафик не уйдёт напрямую.")
        case 2: return L("Движок запущен отдельным пользователем без лишних прав.")
        case 3: return L("Порты чужих VPN-клиентов закрыты для песочницы.")
        case 4: return L("Локальные порты 18088 и 18089 отвечают.")
        case 5: return L("Провайдер не видит, какие сайты вы открываете.")
        case 6: return L("Прямое подключение в интернет отклонено.")
        case 7: return L("Прямое подключение по IPv6 отклонено.")
        case 8: return L("Прямой DNS-запрос отклонён.")
        case 9: return L("Повысить права из песочницы нельзя.")
        case 10: return L("Прокси и окружение браузера совпадают с ожидаемыми.")
        case 11: return L("Сайты видят адрес сервера.")
        case 12: return L("Выход через utun99 отличается от вашего IP, DNS роутера закрыт.")
        case 13: return L("Восстанавливает защиту после сна и смены сети.")
        case 14: return L("Ваш пользователь не входит в группу песочницы.")
        case 15: return L("Посторонних туннелей и системных прокси нет.")
        case 16: return L("Открыты только выбранные устройства, их DNS закрыт.")
        default: return ""
        }
    }

    public enum Verdict: String, Equatable, Sendable {
        case clean, warnings, problem, incomplete
    }

    public static func verdict(for report: AuditReport) -> Verdict {
        let states = report.tests.map(AuditCheckState.init)
        if states.contains(.failed) { return .problem }
        if states.contains(.degraded) { return .warnings }
        if states.contains(.unknown) { return .incomplete }
        return .clean
    }

    public static func count(_ state: AuditCheckState, in report: AuditReport) -> Int {
        report.tests.filter { AuditCheckState($0) == state }.count
    }

    /// Checks of a group, in backend order.
    public static func items(of group: AuditGroup, in report: AuditReport) -> [AuditTestItem] {
        report.tests.filter { AuditGroup.of($0.id) == group }
    }

    /// Per-group counts of a report, small enough to keep between launches.
    public static func digest(for report: AuditReport) -> [AuditGroupDigest] {
        AuditGroup.allCases.compactMap { group in
            let states = items(of: group, in: report).map(AuditCheckState.init)
            guard !states.isEmpty else { return nil }
            return AuditGroupDigest(group: group, states: states)
        }
    }
}

/// How one audit group came out: counts only, no check details.
public struct AuditGroupDigest: Equatable, Sendable {
    public enum Status: String, Equatable, Sendable {
        case passed
        /// Nothing wrong, but some checks wait for the user's real IP.
        case waiting
        /// Degraded or not measured.
        case warning
        case failed
    }

    public let group: AuditGroup
    public let passed: Int
    /// Checks that apply in this network (without «not needed here»).
    public let applicable: Int
    public let waiting: Int
    public let status: Status

    public init(group: AuditGroup, passed: Int, applicable: Int, waiting: Int, status: Status) {
        self.group = group
        self.passed = passed
        self.applicable = applicable
        self.waiting = waiting
        self.status = status
    }

    init(group: AuditGroup, states: [AuditCheckState]) {
        let status: Status
        if states.contains(.failed) {
            status = .failed
        } else if states.contains(.degraded) || states.contains(.unknown) {
            status = .warning
        } else if states.contains(.waitingForReference) {
            status = .waiting
        } else {
            status = .passed
        }
        self.init(group: group,
                  passed: states.filter { $0 == .passed }.count,
                  applicable: states.filter { $0 != .notApplicable }.count,
                  waiting: states.filter { $0 == .waitingForReference }.count,
                  status: status)
    }
}
