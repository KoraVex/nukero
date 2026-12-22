import Foundation
import AppKit

/// Self-update from the local source repository (`sourceRepoPath` lives in UserDefaults).
extension NukeroViewModel {
    // MARK: - Self-Update (UserDefaults sourceRepoPath)
    public func setSourceRepoPath(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        sourceRepoPath = trimmed
        UserDefaults.standard.set(trimmed, forKey: Self.sourceRepoPathKey)
        updateCheckResult = nil
        GitHubReleaseUpdater.shared.setDevRepoActive(hasLocalUpdateScript)
    }

    /// With a local repository, the installed backend is behind it and the app's own bundle can't
    /// supply it (the repository is ahead): `update.sh` updates it.
    public var repoBackendUpdateNeeded: Bool {
        hasLocalUpdateScript
            && updateCheckResult?.backendUpdateNeeded == true
            && !GitHubReleaseUpdater.shared.backendSyncNeeded
    }

    public var hasLocalUpdateScript: Bool {
        let scriptPath = (sourceRepoPath as NSString).appendingPathComponent("update.sh")
        return FileManager.default.fileExists(atPath: scriptPath)
    }

    public func checkForUpdates() async {
        guard !isCheckingUpdates && !isUpdatingApp else { return }
        guard hasLocalUpdateScript else {
            updateCheckResult = nil
            GitHubReleaseUpdater.shared.setWorkspaceBackendHash(nil)
            return
        }
        isCheckingUpdates = true
        defer { isCheckingUpdates = false }

        do {
            let check = try await service.checkForUpdates(repoPath: sourceRepoPath)
            updateCheckResult = check
            GitHubReleaseUpdater.shared.setWorkspaceBackendHash(check.currentBackendHash)
        } catch {
            updateCheckResult = nil
            GitHubReleaseUpdater.shared.setWorkspaceBackendHash(nil)
            updateLogOutput = error.localizedDescription
        }
    }

    public func triggerAppUpdate(forceApp: Bool = false, forceBackend: Bool = false) async {
        guard !isUpdatingApp else { return }
        isUpdatingApp = true
        updateLogOutput = L("Проверка и обновление из %@...", "\(sourceRepoPath)")

        do {
            let output = try await service.runUpdateScript(
                repoPath: sourceRepoPath,
                forceApp: forceApp,
                forceBackend: forceBackend,
                onOutput: { [weak self] partial in
                    Task { @MainActor [weak self] in
                        guard let self, self.isUpdatingApp else { return }
                        self.updateLogOutput = partial
                    }
                }
            )
            updateLogOutput = output
            LocalRepoUpdater.saveUpdateLog(output)
            if output.contains("NUKERO_RELAUNCH_SCHEDULED") {
                showToast(L("Обновление собрано. Перезапуск Nukero..."), isError: false)
                guard await AppRelauncher.prepareForUpdate() else {
                    isUpdatingApp = false
                    showToast(L("Не удалось запустить замену приложения: %@", "Nukero.app"), isError: true)
                    return
                }
                AppDelegate.terminateAfterUpdateFlush()
            } else if output.contains("NUKERO_UP_TO_DATE") {
                isUpdatingApp = false
                GitHubReleaseUpdater.shared.checkBundledBackendSync()
                await checkForUpdates()
                showToast(L("Актуальная версия уже установлена"), isError: false)
            } else {
                isUpdatingApp = false
                GitHubReleaseUpdater.shared.checkBundledBackendSync()
                await checkForUpdates()
                await refreshStatus(fast: true)
                showToast(L("Обновление завершено"), isError: false)
            }
        } catch {
            // A timeout carries no script output: keep what was streamed so far as well.
            LocalRepoUpdater.saveUpdateLog([updateLogOutput, error.localizedDescription].compactMap { $0 }.joined(separator: "\n"))
            updateLogOutput = error.localizedDescription
            showToast(L("Ошибка обновления: %@", "\(error.localizedDescription)"), isError: true)
            isUpdatingApp = false
        }
    }
}

extension NukeroViewModel {
    var updateNotice: UpdateNotice? {
        let updater = GitHubReleaseUpdater.shared
        return .resolve(status: updater.status, backend: updater.backendSyncNeeded,
                        local: repoBackendUpdateNeeded || updateCheckResult?.updateAvailable == true,
                        busy: isUpdatingApp || updater.isInstalling || updater.isSyncingBackend)
    }
}
