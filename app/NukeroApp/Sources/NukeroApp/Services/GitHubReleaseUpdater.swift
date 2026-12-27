import Foundation
import Observation
import CryptoKit
import Security
import AppKit

public struct GitHubReleaseAsset: Codable, Equatable {
    public let name: String
    public let browserDownloadUrl: String
    public let size: Int64

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadUrl = "browser_download_url"
        case size
    }
}

public struct GitHubReleaseInfo: Codable, Equatable {
    public let tagName: String
    public let name: String?
    public let body: String?
    public let htmlUrl: String
    public let publishedAt: String?
    public let assets: [GitHubReleaseAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlUrl = "html_url"
        case publishedAt = "published_at"
        case assets
    }

    public var cleanVersion: String {
        tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
    }

    /// Release archive name for this Mac's architecture. Only an exact match is accepted, so a build
    /// for another architecture can never be installed by mistake.
    public static func zipAssetName(arch: String = GitHubReleaseInfo.currentArchitecture) -> String {
        "Nukero-macos-\(arch).zip"
    }

    public static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    public var zipAsset: GitHubReleaseAsset? {
        assets.first(where: { $0.name == Self.zipAssetName() })
    }

    public var sha256Asset: GitHubReleaseAsset? {
        assets.first(where: { $0.name == Self.zipAssetName() + ".sha256" })
    }

    public var sigAsset: GitHubReleaseAsset? {
        assets.first(where: { $0.name == Self.zipAssetName() + ".sig" })
    }

    /// Strips installation boilerplate and GitHub's `--generate-notes` tail from `body`,
    /// returning a bounded plain/inline-markdown summary safe to render as text.
    public var userFacingReleaseNotes: String? {
        Self.extractUserFacingReleaseNotes(from: body)
    }

    public static func extractUserFacingReleaseNotes(from body: String?, maxLength: Int = 2000) -> String? {
        guard let raw = body, !raw.isEmpty else { return nil }
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        var kept: [String] = []
        for line in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let isInstallHeading = trimmed.hasPrefix("### ") && (
                trimmed.contains("Установка") || trimmed.contains("Встроенные компоненты")
            )
            if isInstallHeading
                || trimmed.hasPrefix("## What's Changed")
                || trimmed.hasPrefix("**Full Changelog**") {
                break
            }
            kept.append(String(line))
        }
        let joined = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else { return nil }
        if joined.count > maxLength {
            let prefix = joined.prefix(max(0, maxLength - 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            return prefix + "…"
        }
        return joined
    }
}

public enum GitHubReleaseStatus: Equatable {
    case idle
    case checking
    case upToDate(currentVersion: String, latestVersion: String)
    case updateAvailable(GitHubReleaseInfo)
    case noReleasesYet
    case noCompatibleBuild(latestVersion: String)
    /// Nukero.app on disk is newer than this running process (replaced by `update.sh` or by hand):
    /// offering GitHub's "latest" here could roll the newer bundle back, so only a restart is offered.
    case restartRequired(runningVersion: String, installedVersion: String)
    case error(String)
}

public enum GitHubReleaseInstallStage: Equatable {
    case idle
    case downloading
    case verifying
    case extracting
    case relaunching
    case failed(String)

    public var description: String {
        switch self {
        case .idle: return ""
        case .downloading: return L("Загрузка релиза с GitHub…")
        case .verifying: return L("Проверка подписи Ed25519 и SHA-256…")
        case .extracting: return L("Распаковка и подготовка /Applications…")
        case .relaunching: return L("Атомарная замена и перезапуск…")
        case .failed(let msg): return msg
        }
    }
}

@MainActor
@Observable
public final class GitHubReleaseUpdater {
    public static let shared = GitHubReleaseUpdater()

    public var status: GitHubReleaseStatus = .idle
    public var installStage: GitHubReleaseInstallStage = .idle
    public var backendSyncNeeded: Bool = false
    public var isSyncingBackend: Bool = false
    /// False on a fresh install (CLI or installed backend hash missing): the app shows first-run setup.
    public private(set) var backendInstalled: Bool = true
    public var backendInstallError: String? = nil
    /// 0...1 while the release archive downloads; nil otherwise.
    public private(set) var downloadProgress: Double? = nil
    /// Shown instead of the stage text while a stalled download is being resumed; nil otherwise.
    public private(set) var downloadNote: String? = nil

    @ObservationIgnored private var devRepoActive: Bool = false
    /// Backend hash of the local repository (`update.sh --check` `currentBackendHash`, short form);
    /// nil until the check has run.
    @ObservationIgnored private var workspaceBackendHash: String?
    private let repoOwner = "KoraVex"
    private let repoName = "nukero"
    private let lastCheckDefaultsKey = "nukero.lastGitHubReleaseCheck"
    private let etagDefaultsKey = "nukero.lastGitHubReleaseETag"
    private let cachedReleaseDefaultsKey = "nukero.cachedGitHubReleaseJSON"
    private let installedBackendHashPath = "/usr/local/etc/nukero/backend.sha256"
    private let installedCLIPath = "/usr/local/bin/nukero"

    /// Embedded Ed25519 public key (raw 32-byte base64) matching GitHub Secret RELEASE_SIGNING_PRIVATE_KEY
    nonisolated public static let embeddedPublicKeyBase64 = "0w4BgAN4QL+j4ta+NHSKL29yCpP+f7SLGhz2DhJyJ2E="

    /// Offline backup Ed25519 public keys (never stored in GitHub). A release signed by any trusted key is
    /// accepted, so if the primary key is lost or leaks, the next release is signed with a backup key and the
    /// retired key is removed from this list. Generate with scripts/generate-release-signing-key.sh.
    nonisolated public static let backupPublicKeysBase64: [String] = [
        "YqTMaFTozwgea2LGbnksoXbEps8kK0oafdmlut5i/Hg=", // offline backup #1, created 2026-12-12
    ]

    nonisolated public static var trustedPublicKeysBase64: [String] {
        [embeddedPublicKeyBase64] + backupPublicKeysBase64
    }

    private init() {
        if let savedRepo = UserDefaults.standard.string(forKey: "sourceRepoPath")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !savedRepo.isEmpty {
            let script = (savedRepo as NSString).appendingPathComponent("update.sh")
            devRepoActive = FileManager.default.fileExists(atPath: script)
        }
        checkBundledBackendSync()
    }

    public func setDevRepoActive(_ active: Bool) {
        if devRepoActive != active {
            devRepoActive = active
            if !active { workspaceBackendHash = nil }
            checkBundledBackendSync()
        }
    }

    /// Feeds the local repository's backend hash from `update.sh --check` (nil when the check failed).
    public func setWorkspaceBackendHash(_ hash: String?) {
        if workspaceBackendHash != hash {
            workspaceBackendHash = hash
            checkBundledBackendSync()
        }
    }

    /// Whether to offer installing the backend bundled in the app.
    ///
    /// With a local repository configured, `update.sh` may have installed a backend newer than the bundle,
    /// so the bundle is offered only when it carries exactly the repository's backend (an app updated from
    /// the GitHub release of the checked-out commit); a repository that is ahead is updated by `update.sh`.
    nonisolated static func bundledBackendSyncNeeded(
        installedHash: String,
        bundledHash: String,
        devRepoActive: Bool,
        workspaceHash: String?
    ) -> Bool {
        let installed = installedHash.lowercased()
        let bundled = bundledHash.lowercased()
        guard !bundled.isEmpty, installed != bundled else { return false }
        guard devRepoActive else { return true }
        // update.sh --check prints shortened hashes; 12 hex digits are enough to tell builds apart.
        guard let workspace = workspaceHash?.lowercased(), workspace.count >= 12 else { return false }
        return bundled.hasPrefix(workspace)
    }

    /// Version of this running process, fixed at launch.
    public var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? NukeroVersion.current
    }

    /// Version of Nukero.app on disk right now (read fresh: `Bundle.main` caches its Info.plist).
    public var installedVersion: String {
        let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: plist),
              let version = info["CFBundleShortVersionString"] as? String,
              !version.isEmpty else { return currentVersion }
        return version
    }

    /// The version updates are compared against: the newer of the running process and the bundle on disk.
    nonisolated static func baselineVersion(running: String, installed: String) -> String {
        compareSemanticVersions(installed, running) > 0 ? installed : running
    }

    nonisolated static func resolveStatus(
        release: GitHubReleaseInfo,
        running: String,
        installed: String
    ) -> GitHubReleaseStatus {
        if compareSemanticVersions(installed, running) > 0 {
            return .restartRequired(runningVersion: running, installedVersion: installed)
        }
        let latest = release.cleanVersion
        guard compareSemanticVersions(latest, running) > 0 else {
            return .upToDate(currentVersion: running, latestVersion: latest)
        }
        guard release.zipAsset != nil, release.sigAsset != nil, release.sha256Asset != nil else {
            return .noCompatibleBuild(latestVersion: latest)
        }
        return .updateAvailable(release)
    }

    public var isUpdateAvailable: Bool {
        if case .updateAvailable = status { return true }
        return false
    }

    public var isInstalling: Bool {
        switch installStage {
        case .downloading, .verifying, .extracting, .relaunching:
            return true
        case .idle, .failed:
            return false
        }
    }

    // MARK: - Bundled Backend Skew Detection
    public var canInstallBundledBackend: Bool {
        Bundle.main.resourceURL != nil
    }

    // Pin the running image, never a hash read from the mutable bundle on disk.
    nonisolated static func runningCodeRequirement() -> String? {
        var code: SecCode?
        var image: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &image) == errSecSuccess, let image,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopySigningInformation(image, [], &info) == errSecSuccess,
              let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              hash.count == 20 else { return nil }
        return "cdhash H\"" + hash.map { String(format: "%02x", $0) }.joined() + "\""
    }

    nonisolated static let stageBackend = #"""
    set -euo pipefail
    export PATH=/usr/bin:/bin:/usr/sbin:/sbin
    cd /
    stage=$(mktemp -d /private/tmp/nukero-install.XXXXXXXX)
    trap 'rm -rf "$stage"' EXIT
    app="$stage/Nukero.app"
    ditto --noacl "$1" "$app"
    links=$(find "$app" ! -type d ! -type f -print)
    [[ -z "$links" ]] || exit 3
    codesign --verify --strict --deep -R="$2" "$app"
    # The private copy is verified: drop the browser's quarantine, or launchd rejects the daemons.
    xattr -dr com.apple.quarantine "$app" 2>/dev/null || true
    backend="$app/Contents/Resources/backend"
    shift 2
    for component in "$@"; do
        [[ -s "$backend/$component" && -x "$backend/$component" ]] || { echo "$component" >&2; exit 3; }
    done
    /bin/bash "$backend/install.sh" --backend-only --bundled
    """#

    private var backendCheckGeneration = 0
    private var didLaunchUI = false

    func confirmLaunch() {
        didLaunchUI = true
        checkBundledBackendSync()
    }

    public func checkBundledBackendSync() {
        backendCheckGeneration &+= 1
        let generation = backendCheckGeneration
        let pending = FileManager.default.fileExists(atPath: "/usr/local/etc/nukero/backend.pending")
        let installedHashPresent = !((try? String(contentsOfFile: installedBackendHashPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        backendInstalled = !pending && FileManager.default.fileExists(atPath: installedCLIPath) && installedHashPresent
        guard let bundledHashUrl = Bundle.main.url(forResource: "backend.sha256", withExtension: nil, subdirectory: "backend"),
              let bundledHash = try? String(contentsOf: bundledHashUrl, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !bundledHash.isEmpty else {
            backendSyncNeeded = false
            return
        }

        let installedHash = (try? String(contentsOfFile: installedBackendHashPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if didLaunchUI, FileManager.default.fileExists(atPath: UpdateTransaction.live.folder.path) {
            let compatible = backendInstalled && installedHash == bundledHash
            let cli = installedCLIPath
            Task { [weak self] in
                let ready = await Task.detached {
                    compatible && Self.runProcess(cli, args: ["--version"], timeout: 5) == 0
                }.value
                guard let self, self.backendCheckGeneration == generation else { return }
                if compatible && !ready {
                    self.backendInstalled = false
                    self.backendSyncNeeded = true
                }
                Task.detached { UpdateTransaction.live.finishLaunch(compatible: ready) }
            }
        }
        backendSyncNeeded = Self.bundledBackendSyncNeeded(
            installedHash: pending ? "" : installedHash,
            bundledHash: bundledHash,
            devRepoActive: devRepoActive,
            workspaceHash: workspaceBackendHash
        )
    }

    public func installBundledBackendWithTouchID() async -> Bool {
        guard !isSyncingBackend else { return false }
        if let component = BackendPayload.invalidComponent(resources: Bundle.main.resourceURL) {
            backendInstallError = L("Не удалось проверить компонент %@. Скачайте Nukero заново со страницы релизов.", component)
            return false
        }
        isSyncingBackend = true
        backendInstallError = nil
        defer { isSyncingBackend = false }

        let app = Bundle.main.bundleURL.path
        guard let requirement = Self.runningCodeRequirement(),
              await Task.detached(priority: .userInitiated, operation: {
                  Self.runProcess("/usr/bin/codesign", args: ["--verify", "--strict", "--deep", "-R=" + requirement, app])
              }).value == 0 else {
            backendInstallError = L("Не удалось проверить компонент %@. Скачайте Nukero заново со страницы релизов.", "Nukero.app")
            return false
        }
        let appleScriptLines = [
            "on run argv",
            "set cmd to \"/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/bash -c\"",
            "repeat with arg in argv",
            "set cmd to cmd & \" \" & quoted form of (contents of arg)",
            "end repeat",
            "do shell script cmd with administrator privileges",
            "end run"
        ]
        let finalArgs = appleScriptLines.flatMap { ["-e", $0] }
            + ["--", Self.stageBackend, "nukero-install", app, requirement] + BackendPayload.executables

        let result = await Task.detached(priority: .userInitiated) {
            Self.runProcessCapturing("/usr/bin/osascript", args: finalArgs)
        }.value

        checkBundledBackendSync()
        if result.status == 0 && backendInstalled && !backendSyncNeeded {
            return true
        }
        backendInstallError = Self.describeInstallFailure(status: result.status, stderr: result.stderr)
        return false
    }

    nonisolated static func describeInstallFailure(status: Int32, stderr: String) -> String {
        if stderr.contains("-128") || stderr.localizedCaseInsensitiveContains("User canceled") {
            return L("Установка отменена — подтверждение администратора не получено.")
        }
        let lastLine = VGFormatters.stripOsascriptWrapper(VGFormatters.stripANSI(stderr))
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last(where: { !$0.isEmpty })
        if let lastLine {
            return L("Не удалось установить системные компоненты: %@", "\(lastLine)")
        }
        return L("Не удалось установить системные компоненты (код %@).", "\(status)")
    }

    // MARK: - Daily & Manual GitHub Release Check (ETag + 403 HTML Fallback)
    public func checkIfDailyDue() async {
        let lastCheck = UserDefaults.standard.object(forKey: lastCheckDefaultsKey) as? Date ?? .distantPast
        if Date().timeIntervalSince(lastCheck) > 86_400 {
            await checkForRelease(silent: true)
        }
    }

    public func checkForRelease(silent: Bool = false) async {
        guard status != .checking, !isInstalling else { return }
        if !silent {
            status = .checking
        }

        let urlString = "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases/latest"
        guard let url = URL(string: urlString) else {
            if !silent { status = .error(L("Некорректный URL GitHub API")) }
            return
        }

        var request = URLRequest(url: url, timeoutInterval: 10.0)
        request.setValue("Nukero-macOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let savedETag = UserDefaults.standard.string(forKey: etagDefaultsKey), !savedETag.isEmpty {
            request.setValue(savedETag, forHTTPHeaderField: "If-None-Match")
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                if !silent { status = .error(L("Некорректный ответ сервера")) }
                return
            }

            UserDefaults.standard.set(Date(), forKey: lastCheckDefaultsKey)

            if http.statusCode == 304,
               let cachedData = UserDefaults.standard.data(forKey: cachedReleaseDefaultsKey),
               let cachedRelease = try? JSONDecoder().decode(GitHubReleaseInfo.self, from: cachedData) {
                applyReleaseInfo(cachedRelease)
                return
            }

            if http.statusCode == 404 {
                status = .noReleasesYet
                return
            }

            if http.statusCode == 403 || http.statusCode == 429 {
                // Rate limit fallback via HEAD redirect (zero API quota)
                if let fallbackRelease = await checkLatestViaRedirect() {
                    applyReleaseInfo(fallbackRelease)
                    return
                }
                if !silent { status = .error(L("Превышен лимит GitHub API (%@)", "\(http.statusCode)")) }
                return
            }

            guard (200..<300).contains(http.statusCode) else {
                if !silent { status = .error(L("GitHub API вернул код %@", "\(http.statusCode)")) }
                return
            }

            if let etag = http.value(forHTTPHeaderField: "ETag") {
                UserDefaults.standard.set(etag, forKey: etagDefaultsKey)
            }
            UserDefaults.standard.set(data, forKey: cachedReleaseDefaultsKey)

            let release = try JSONDecoder().decode(GitHubReleaseInfo.self, from: data)
            applyReleaseInfo(release)
        } catch {
            if !silent {
                status = .error(L("Ошибка сети: %@", "\(error.localizedDescription)"))
            }
        }
    }

    private func applyReleaseInfo(_ release: GitHubReleaseInfo) {
        status = Self.resolveStatus(
            release: release,
            running: currentVersion,
            installed: installedVersion
        )
    }

    private func checkLatestViaRedirect() async -> GitHubReleaseInfo? {
        guard let url = URL(string: "https://github.com/\(repoOwner)/\(repoName)/releases/latest") else {
            return nil
        }
        var req = URLRequest(url: url, timeoutInterval: 10.0)
        req.httpMethod = "HEAD"
        req.setValue("Nukero-macOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let finalUrl = resp.url,
              finalUrl.path.contains("/releases/tag/") else {
            return nil
        }

        let tag = finalUrl.lastPathComponent
        let baseDownload = "https://github.com/\(repoOwner)/\(repoName)/releases/download/\(tag)"
        return GitHubReleaseInfo(
            tagName: tag,
            name: "Nukero \(tag)",
            body: nil,
            htmlUrl: finalUrl.absoluteString,
            publishedAt: nil,
            assets: ["", ".sha256", ".sig"].map { suffix in
                let name = GitHubReleaseInfo.zipAssetName() + suffix
                return GitHubReleaseAsset(name: name, browserDownloadUrl: "\(baseDownload)/\(name)", size: 0)
            }
        )
    }

    // MARK: - Download, Verify (Ed25519 + SHA-256 + codesign) & Atomic Staging Install
    public func downloadAndInstall(release: GitHubReleaseInfo) async {
        guard !isInstalling else { return }
        guard Self.compareSemanticVersions(installedVersion, currentVersion) <= 0 else {
            installStage = .failed(L("Nukero уже обновлён до %@ — перезапустите приложение", "\(installedVersion)"))
            return
        }
        guard let zipAsset = release.zipAsset,
              let zipUrl = URL(string: zipAsset.browserDownloadUrl), zipUrl.scheme == "https" else {
            installStage = .failed(L("В релизе не найден архив Nukero.app (.zip)"))
            return
        }

        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("nukero-release-\(UUID().uuidString)")
        let zipLocalUrl = tempRoot.appendingPathComponent(zipAsset.name)
        let extractedDir = tempRoot.appendingPathComponent("extracted")
        let applicationsStaging = "/Applications/.Nukero.app.staging.\(UUID().uuidString)"

        do {
            try FileManager.default.createDirectory(at: extractedDir, withIntermediateDirectories: true)

            // 1. Download ZIP
            installStage = .downloading
            downloadProgress = 0
            downloadNote = nil
            let downloader = ResumableDownloader(
                onProgress: { [weak self] fraction in
                    Task { @MainActor in
                        // Hops may land out of order: only ever move forward.
                        guard let self, self.installStage == .downloading,
                              fraction > (self.downloadProgress ?? 0) else { return }
                        self.downloadProgress = fraction
                    }
                },
                onRetry: { [weak self] attempt, maxAttempts in
                    Task { @MainActor in
                        guard let self, self.installStage == .downloading else { return }
                        self.downloadNote = L("Соединение подвисло — докачиваю (попытка %@ из %@)…", "\(attempt)", "\(maxAttempts)")
                    }
                }
            )
            let downloadedTemp: URL
            do {
                (downloadedTemp, _) = try await downloader.download(from: zipUrl)
            } catch {
                downloadProgress = nil
                downloadNote = nil
                installStage = .failed(error.localizedDescription)
                try? FileManager.default.removeItem(at: tempRoot)
                return
            }
            downloadProgress = nil
            downloadNote = nil
            try FileManager.default.moveItem(at: downloadedTemp, to: zipLocalUrl)
            let zipData = try Data(contentsOf: zipLocalUrl)

            // 2. Cryptographic Verification: Ed25519 (.sig) + SHA-256 (.sha256)
            installStage = .verifying

            guard let sigAsset = release.sigAsset,
                  let sigUrl = URL(string: sigAsset.browserDownloadUrl), sigUrl.scheme == "https" else {
                installStage = .failed(L("В релизе отсутствует криптографическая подпись (.sig)"))
                try? FileManager.default.removeItem(at: tempRoot)
                return
            }

            let (sigDataRaw, sigResp) = try await Self.fetchSmallAsset(sigUrl)
            guard let sigHttp = sigResp as? HTTPURLResponse,
                  sigHttp.statusCode == 200,
                  let sigString = String(data: sigDataRaw, encoding: .utf8),
                  Self.verifyReleaseSignature(data: zipData, signatureBase64: sigString) else {
                installStage = .failed(L("Подпись Ed25519 не прошла проверку — обновление отклонено"))
                try? FileManager.default.removeItem(at: tempRoot)
                return
            }

            guard let shaAsset = release.sha256Asset, let shaUrl = URL(string: shaAsset.browserDownloadUrl),
                  shaUrl.scheme == "https" else {
                throw NukeroError.invalidConfig(L("Контрольная сумма SHA-256 не совпадает"))
            }
            let (shaData, shaResp) = try await Self.fetchSmallAsset(shaUrl)
            guard Self.validChecksum(data: zipData, checksum: shaData, response: shaResp, name: zipAsset.name) else {
                throw NukeroError.invalidConfig(L("Контрольная сумма SHA-256 не совпадает"))
            }

            // 3. Extract via ditto and stage onto /Applications volume
            installStage = .extracting
            let extractOk = await Task.detached(priority: .userInitiated) {
                Self.runProcess("/usr/bin/ditto", args: ["-x", "-k", zipLocalUrl.path, extractedDir.path]) == 0
            }.value

            guard extractOk else {
                installStage = .failed(L("Не удалось распаковать архив релиза"))
                try? FileManager.default.removeItem(at: tempRoot)
                return
            }

            let newAppUrl = extractedDir.appendingPathComponent("Nukero.app")
            let binaryPath = newAppUrl.appendingPathComponent("Contents/MacOS/NukeroApp").path
            guard FileManager.default.fileExists(atPath: binaryPath) else {
                installStage = .failed(L("В архиве отсутствует Nukero.app"))
                try? FileManager.default.removeItem(at: tempRoot)
                return
            }

            // Anti-rollback: the signed archive must carry exactly the advertised version, newer than ours.
            let bundledVersion = Bundle(url: newAppUrl)?.infoDictionary?["CFBundleShortVersionString"] as? String
            if let reason = Self.rejectReasonForStagedVersion(
                bundledVersion,
                advertised: release.cleanVersion,
                current: Self.baselineVersion(running: currentVersion, installed: installedVersion)
            ) {
                installStage = .failed(reason)
                try? FileManager.default.removeItem(at: tempRoot)
                return
            }

            let signOk = await Task.detached(priority: .userInitiated) {
                Self.runProcess("/usr/bin/codesign", args: ["--verify", "--deep", "--strict", newAppUrl.path]) == 0
            }.value

            guard signOk else {
                installStage = .failed(L("Проверка подписи бандла Nukero.app не пройдена"))
                try? FileManager.default.removeItem(at: tempRoot)
                return
            }

            // Stage directly on /Applications volume so final rename is atomic
            try? FileManager.default.removeItem(atPath: applicationsStaging)
            let copyOk = await Task.detached(priority: .userInitiated) {
                let ok = Self.runProcess("/usr/bin/ditto", args: [newAppUrl.path, applicationsStaging]) == 0
                return ok && Self.runProcess("/usr/bin/codesign", args: ["--verify", "--deep", "--strict", applicationsStaging]) == 0
            }.value
            try? FileManager.default.removeItem(at: tempRoot)

            guard copyOk else {
                installStage = .failed(L("Нет прав на запись в /Applications"))
                try? FileManager.default.removeItem(atPath: applicationsStaging)
                return
            }

            // 4. Atomic replacement with backup & bounded 10s PID wait, relaunch without -n
            installStage = .relaunching
            guard await AppRelauncher.prepareForUpdate() else {
                installStage = .failed(L("Не удалось запустить замену приложения: %@", "Nukero.app"))
                try? FileManager.default.removeItem(atPath: applicationsStaging)
                return
            }
            if !replaceAndRelaunch(stagedAppPath: applicationsStaging) {
                try? FileManager.default.removeItem(atPath: applicationsStaging)
            }
        } catch {
            downloadProgress = nil
            downloadNote = nil
            installStage = .failed(error.localizedDescription)
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(atPath: applicationsStaging)
        }
    }

    nonisolated static func validChecksum(data: Data, checksum: Data, response: URLResponse, name: String) -> Bool {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              checksum.count <= 512, let text = String(data: checksum, encoding: .utf8) else { return false }
        let fields = text.split(whereSeparator: { $0.isWhitespace })
        guard fields.count == 1 || (fields.count == 2 && fields[1] == name) else { return false }
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return fields[0].lowercased() == actual
    }

    /// Fetches a small release asset (`.sig`, `.sha256`) with a short timeout and a few retries:
    /// a flow frozen in the tunnel must not hang the update on a 100-byte file.
    nonisolated static func fetchSmallAsset(_ url: URL, attempts: Int = 3, timeout: TimeInterval = 20) async throws -> (Data, URLResponse) {
        var lastError: Error = URLError(.unknown)
        for attempt in 1...max(1, attempts) {
            do {
                let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
                return try await URLSession.shared.data(for: request)
            } catch {
                lastError = error
                guard attempt < attempts, ResumableDownloader.isRetryable(error) else { throw error }
            }
        }
        throw lastError
    }

    nonisolated public static func verifyEd25519Signature(
        data: Data,
        signatureBase64: String,
        publicKeyBase64: String = embeddedPublicKeyBase64
    ) -> Bool {
        let cleanSig = signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pubData = Data(base64Encoded: publicKeyBase64),
              let sigData = Data(base64Encoded: cleanSig),
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData) else {
            return false
        }
        return pubKey.isValidSignature(sigData, for: data)
    }

    /// True when any trusted (primary or backup) key validates the signature.
    nonisolated public static func verifyReleaseSignature(
        data: Data,
        signatureBase64: String,
        trustedKeysBase64: [String] = trustedPublicKeysBase64
    ) -> Bool {
        trustedKeysBase64.contains { verifyEd25519Signature(data: data, signatureBase64: signatureBase64, publicKeyBase64: $0) }
    }

    nonisolated public static func compareSemanticVersions(_ lhs: String, _ rhs: String) -> Int {
        let lParsed = parseSemVer(lhs)
        let rParsed = parseSemVer(rhs)

        let coreCount = max(lParsed.core.count, rParsed.core.count)
        for i in 0..<coreCount {
            let l = i < lParsed.core.count ? lParsed.core[i] : 0
            let r = i < rParsed.core.count ? rParsed.core[i] : 0
            if l != r {
                return l > r ? 1 : -1
            }
        }

        // SemVer 2.0.0 §11.3: a pre-release version has lower precedence than a normal version.
        switch (lParsed.prerelease, rParsed.prerelease) {
        case (nil, nil):
            return 0
        case (.some, nil):
            return -1
        case (nil, .some):
            return 1
        case (.some(let lPre), .some(let rPre)):
            let lIds = lPre.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            let rIds = rPre.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            let minCount = min(lIds.count, rIds.count)
            for i in 0..<minCount {
                let cmp = comparePrereleaseIdentifier(lIds[i], rIds[i])
                if cmp != 0 {
                    return cmp
                }
            }
            if lIds.count == rIds.count {
                return 0
            }
            return lIds.count > rIds.count ? 1 : -1
        }
    }

    nonisolated private static func parseSemVer(_ raw: String) -> (core: [Int], prerelease: String?) {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = cleaned.first, first == "v" || first == "V" {
            cleaned.removeFirst()
        }
        // Ignore build metadata (+...) per SemVer 2.0.0 §10.
        if let plusIdx = cleaned.firstIndex(of: "+") {
            cleaned = String(cleaned[..<plusIdx])
        }
        let coreStr: String
        let prerelease: String?
        if let dashIdx = cleaned.firstIndex(of: "-") {
            coreStr = String(cleaned[..<dashIdx])
            let pre = String(cleaned[cleaned.index(after: dashIdx)...])
            prerelease = pre.isEmpty ? nil : pre
        } else {
            coreStr = cleaned
            prerelease = nil
        }
        let core = coreStr.split(separator: ".").map { Int($0) ?? 0 }
        return (core, prerelease)
    }

    nonisolated private static func comparePrereleaseIdentifier(_ lhs: String, _ rhs: String) -> Int {
        if lhs == rhs { return 0 }
        let lIsNum = !lhs.isEmpty && lhs.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
        let rIsNum = !rhs.isEmpty && rhs.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
        if lIsNum && rIsNum {
            let lTrim = String(lhs.drop(while: { $0 == "0" }))
            let rTrim = String(rhs.drop(while: { $0 == "0" }))
            if lTrim.count != rTrim.count {
                return lTrim.count > rTrim.count ? 1 : -1
            }
            if lTrim == rTrim { return 0 }
            return lTrim > rTrim ? 1 : -1
        }
        // Numeric identifiers always have lower precedence than non-numeric identifiers.
        if lIsNum != rIsNum {
            return lIsNum ? -1 : 1
        }
        return lhs > rhs ? 1 : -1
    }

    nonisolated static func rejectReasonForStagedVersion(_ bundled: String?, advertised: String, current: String) -> String? {
        guard let bundled, !bundled.isEmpty else {
            return L("В архиве не указана версия Nukero.app — обновление отклонено")
        }
        guard compareSemanticVersions(bundled, advertised) == 0 else {
            return L("Версия в архиве (%@) не совпадает с релизом %@ — обновление отклонено", "\(bundled)", "\(advertised)")
        }
        guard compareSemanticVersions(bundled, current) > 0 else {
            return L("Версия %@ не новее установленной %@ — откат отклонён", "\(bundled)", "\(current)")
        }
        return nil
    }

    nonisolated private static func runProcessCapturing(_ executable: String, args: [String]) -> (status: Int32, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        proc.standardError = errPipe
        do {
            try proc.run()
            // Drain before waiting so a chatty installer can never block on a full pipe.
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (proc.terminationStatus, String(decoding: errData, as: UTF8.self))
        } catch {
            return (-1, error.localizedDescription)
        }
    }

    nonisolated private static func runProcess(_ executable: String, args: [String], timeout: TimeInterval = 120) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            while proc.isRunning && ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.05) }
            if proc.isRunning {
                proc.terminate()
                return -1
            }
            return proc.terminationStatus
        } catch {
            return -1
        }
    }

    @discardableResult
    internal func replaceAndRelaunch(
        stagedAppPath: String,
        nohupPath: String = "/usr/bin/nohup",
        terminateOnSuccess: Bool = true
    ) -> Bool {
        let pid = ProcessInfo.processInfo.processIdentifier
        let targetApp = "/Applications/Nukero.app"
        let transaction = UpdateTransaction.live
        guard Bundle.main.bundleURL.path == targetApp, let executable = Bundle.main.executableURL,
              let id = try? transaction.prepare(stage: URL(fileURLWithPath: stagedAppPath)) else {
            if !terminateOnSuccess { try? FileManager.default.removeItem(atPath: stagedAppPath) }
            installStage = .failed(L("Не удалось запустить замену приложения: %@", "Nukero.app"))
            return false
        }
        let logDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/Nukero")
        try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
        let logPath = (logDir as NSString).appendingPathComponent("github-update-relaunch.log")
        let logHandle = FileHandle(forWritingAtPath: logPath) ?? {
            FileManager.default.createFile(atPath: logPath, contents: nil)
            return FileHandle(forWritingAtPath: logPath)
        }()
        defer {
            try? logHandle?.close()
        }
        try? logHandle?.truncate(atOffset: 0)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nohupPath)
        proc.arguments = [executable.path, "--monitor-update", id.uuidString, String(pid)]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = logHandle ?? FileHandle.nullDevice
        proc.standardError = logHandle ?? FileHandle.nullDevice
        // If AppKit vetoes quitting, the monitor rolls back after its parent wait.
        // Never leave the surviving UI stuck on "relaunching".
        proc.terminationHandler = { [weak self] process in
            guard process.terminationStatus != 0 else { return }
            Task { @MainActor [weak self] in
                guard let self, self.installStage == .relaunching else { return }
                try? transaction.rollback(id: id)
                self.installStage = .failed(L("Не удалось запустить замену приложения: %@", "Nukero.app"))
            }
        }

        do {
            try proc.run()
        } catch {
            try? transaction.rollback(id: id)
            installStage = .failed(L("Не удалось запустить замену приложения: %@", "\(error.localizedDescription)"))
            return false
        }

        if terminateOnSuccess {
            AppDelegate.terminateAfterUpdateFlush()
        }
        return true
    }
}
