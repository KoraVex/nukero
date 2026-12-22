import Foundation

/// Semantic colour of an update status line; `UpdateStatusLine` maps it onto `VGTokens.Colors`.
enum UpdateStatusTone: Equatable {
    case protected
    case accent
    case warning
    case neutral
}

/// What the update sheet shows for one channel state: icon, tone and text. Pure data, so the
/// state → wording mapping is unit-tested without rendering SwiftUI.
struct UpdateStatusPresentation: Equatable {
    let systemImage: String
    let tone: UpdateStatusTone
    let title: String
    let subtitle: String?
    /// A quiet line draws its title in the secondary style (used for raw error messages).
    var isQuiet: Bool = false

    /// GitHub Releases channel. `nil` while the check runs: the card shows a progress row instead.
    static func gitHubRelease(_ status: GitHubReleaseStatus) -> UpdateStatusPresentation? {
        switch status {
        case .idle, .checking:
            return nil
        case .upToDate(let current, let latest):
            return .init(
                systemImage: "checkmark.seal.fill",
                tone: .protected,
                title: L("Установлена актуальная версия (%@)", "\(current)"),
                subtitle: L("Последний релиз на GitHub: v%@", "\(latest)")
            )
        case .updateAvailable(let release):
            return .init(
                systemImage: "arrow.down.app.fill",
                tone: .accent,
                title: L("Доступен новый релиз Nukero v%@", "\(release.cleanVersion)"),
                subtitle: L("Готовая сборка: подпись Ed25519, SHA-256 и автоперезапуск")
            )
        case .noReleasesYet:
            return .init(
                systemImage: "shippingbox",
                tone: .neutral,
                title: L("Релизы на GitHub ещё не опубликованы"),
                subtitle: L("Создайте и отправьте тег (например, git tag vX.Y.Z && git push --tags)")
            )
        case .noCompatibleBuild(let latest):
            return .init(
                systemImage: "cpu",
                tone: .warning,
                title: L("Релиз v%@ не содержит сборки для этого Mac", "\(latest)"),
                subtitle: L("Нужен архив %@ с подписью — обновление пропущено", "\(GitHubReleaseInfo.zipAssetName())")
            )
        case .restartRequired(let running, let installed):
            return .init(
                systemImage: "arrow.clockwise.circle.fill",
                tone: .warning,
                title: L("Nukero обновлён до %@ — перезапустите приложение", "\(installed)"),
                subtitle: L("Сейчас работает %@; обновления с GitHub проверятся после перезапуска", "\(running)")
            )
        case .error(let message):
            return .init(
                systemImage: "exclamationmark.triangle.fill",
                tone: .warning,
                title: message,
                subtitle: nil,
                isQuiet: true
            )
        }
    }

    /// Local source repository channel (`update.sh --check`).
    static func localRepo(_ check: UpdateCheckResult?) -> UpdateStatusPresentation {
        let subtitle = check.map {
            L("Ветка HEAD %@ • новых коммитов: %@", "\($0.headCommit.isEmpty ? "—" : $0.headCommit)", "\($0.remoteAheadCount)")
        }
        if check?.updateAvailable == true {
            return .init(
                systemImage: "arrow.triangle.2.circlepath.circle.fill",
                tone: .accent,
                title: L("Доступно локальное обновление"),
                subtitle: subtitle
            )
        }
        if check?.fetchFailed == true {
            return .init(
                systemImage: "exclamationmark.triangle.fill",
                tone: .warning,
                title: L("Не удалось проверить origin (git fetch)"),
                subtitle: subtitle
            )
        }
        return .init(
            systemImage: "checkmark.seal.fill",
            tone: .protected,
            title: L("Локальная сборка актуальна"),
            subtitle: subtitle
        )
    }
}

/// Only advertise actions that the update sheet can offer.
enum UpdateNotice: Equatable {
    case release(String)
    case restart(String)
    case components
    case local

    static func resolve(status: GitHubReleaseStatus, backend: Bool, local: Bool, busy: Bool) -> Self? {
        guard !busy else { return nil }
        switch status {
        case .restartRequired(_, let version): return .restart(version)
        case .updateAvailable(let release): return .release(release.cleanVersion)
        default:
            if backend { return .components }
            return local ? .local : nil
        }
    }

    var title: String {
        switch self {
        case .release: return L("Новая версия")
        case .restart: return L("Нужен перезапуск")
        case .components: return L("Обновить компоненты")
        case .local: return L("Локальная сборка")
        }
    }

    var detail: String {
        switch self {
        case .release(let version), .restart(let version): return "Nukero " + version
        case .components: return L("Системные службы")
        case .local: return L("Есть изменения")
        }
    }

    var icon: String {
        switch self {
        case .release: return "arrow.down.circle.fill"
        case .restart: return "arrow.clockwise.circle.fill"
        case .components: return "shippingbox.fill"
        case .local: return "hammer.fill"
        }
    }
}
