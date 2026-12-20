import Foundation
import Darwin
import OSLog
import UserNotifications

public enum NukeroError: LocalizedError {
    case commandFailed(String)
    case decodingError(String)
    case invalidConfig(String)
    /// The installed backend predates the command (sudoers or CLI); only a component update helps.
    case backendOutdated

    public var errorDescription: String? {
        switch self {
        case .commandFailed(let msg): return msg
        case .decodingError(let msg): return L("Ошибка обработки данных: %@", "\(msg)")
        case .invalidConfig(let msg): return L("Некорректная конфигурация: %@", "\(msg)")
        case .backendOutdated:
            return L("Системные компоненты Nukero устарели и не знают этот формат. Обновите их кнопкой «Обновить» на главном экране и повторите импорт.")
        }
    }
}

public final class NukeroService {
    public static let shared = NukeroService()

    private let executor: any PrivilegedBackendTransport
    public var transportKind: PrivilegedBackendTransportKind { executor.transportKind }
    private let jsonDecoder = JSONDecoder()
    private let jsonEncoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }()

    internal init(executor: any PrivilegedBackendTransport = PrivilegedBackendTransportFactory.makeDefault()) {
        self.executor = executor
    }

    // MARK: - Native Local Helpers (No sudo)
    public func isUtunInterfaceUp(name: String = "utun99") -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return false
        }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            if isUp, let cName = cur.pointee.ifa_name {
                let ifName = String(cString: cName)
                if ifName == name {
                    return true
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return false
    }

    public func readLocalApiSecret() -> String? {
        let path = "/usr/local/etc/nukero/api_secret"
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func readLocalPauseUntil() -> Date? {
        let path = "/var/run/nukero/pause_until"
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8),
              let ts = TimeInterval(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ts > Date().timeIntervalSince1970 else {
            return nil
        }
        return Date(timeIntervalSince1970: ts)
    }

    private static let cliLogger = Logger(subsystem: "com.nukero.app", category: "CLI")

    // MARK: - Error Sanitization
    public static func sanitizeCLIError(_ raw: String, fallback: String) -> String {
        let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRaw.isEmpty {
            cliLogger.error("CLI error output: \(trimmedRaw, privacy: .private)")
        }

        // Strip ANSI escape codes
        let ansiStripped = raw.replacingOccurrences(
            of: #"\x1B\[[0-9;]*[A-Za-z]"#,
            with: "",
            options: .regularExpression
        )
        let lines = ansiStripped
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !lines.isEmpty else { return fallback }

        // If a Python traceback slipped through, surface only the final exception line
        if ansiStripped.contains("Traceback (most recent call last):") {
            if let lastLine = lines.last, !lastLine.hasPrefix("File \"") {
                return String(lastLine.prefix(240))
            }
            return fallback
        }

        // Prefer explicit [!] error lines if present
        if let errLine = lines.last(where: { $0.hasPrefix("[!]") }) {
            let cleaned = errLine.replacingOccurrences(of: "[!]", with: "").trimmingCharacters(in: .whitespaces)
            if !cleaned.isEmpty {
                return String(cleaned.prefix(240))
            }
        }

        let joined = lines.prefix(3).joined(separator: " ")
        return String(joined.prefix(240))
    }

    // MARK: - Status
    public func fetchStatus(fast: Bool = false) async throws -> SystemStatus {
        let args = fast ? ["status", "--json", "--fast"] : ["status", "--json"]
        let result = await executor.execute(arguments: args, timeout: fast ? 10.0 : 20.0)
        guard !result.stdout.isEmpty else {
            throw NukeroError.commandFailed(Self.sanitizeCLIError(result.stderr, fallback: L("Команда status не вернула данных")))
        }

        guard let data = result.stdout.data(using: .utf8) else {
            throw NukeroError.decodingError(L("Не удалось прочитать вывод как UTF-8"))
        }

        let status: SystemStatus
        do {
            status = try jsonDecoder.decode(SystemStatus.self, from: data)
        } catch {
            throw NukeroError.decodingError(error.localizedDescription)
        }
        guard status.pfReadable != false else {
            throw NukeroError.commandFailed(L("Не удалось прочитать состояние сетевого фильтра"))
        }
        return status
    }

    // MARK: - Power & DNS Control
    public func turnOn(force: Bool = false) async throws {
        let args = force ? ["on", "--force"] : ["on"]
        let result = await executor.execute(arguments: args, timeout: 45.0)
        if !result.isSuccess {
            let details = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(details, fallback: L("Не удалось включить защиту")))
        }
    }

    public func turnOff() async throws {
        let result = await executor.execute(arguments: ["off"], timeout: 30.0)
        if !result.isSuccess {
            let details = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(details, fallback: L("Не удалось отключить защиту")))
        }
    }

    public func syncDns() async throws {
        let result = await executor.execute(arguments: ["dns-sync"], timeout: 20.0)
        if !result.isSuccess {
            let details = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(details, fallback: L("Не удалось синхронизировать DNS")))
        }
    }

    public func pauseProtection(seconds: Int = 300) async throws -> Date {
        let allowed = (seconds == 900) ? "900" : "300"
        let result = await executor.execute(arguments: ["pause", allowed], timeout: 30.0)
        guard result.isSuccess else {
            let details = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(details, fallback: L("Не удалось поставить защиту на паузу")))
        }
        if let data = result.stdout.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let ts = obj["pauseUntil"] as? TimeInterval {
            return Date(timeIntervalSince1970: ts)
        }
        return Date().addingTimeInterval(TimeInterval(seconds))
    }

    public func resumeIfExpired() async throws {
        let result = await executor.execute(arguments: ["resume-if-expired"], timeout: 45.0)
        if !result.isSuccess {
            let details = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(details, fallback: L("Не удалось восстановить защиту")))
        }
    }

    // MARK: - Sandbox Launchers (Direct user execution, NEVER sudo)
    public func findSupportedChromiumBrowser() -> String? {
        BrowserLauncherService.shared.findSupportedChromiumBrowser()
    }

    public func launchProtectedBrowser() async throws {
        try await BrowserLauncherService.shared.launchProtectedBrowser()
    }

    // MARK: - Native App & Backend Updater
    public func checkForUpdates(repoPath: String) async throws -> UpdateCheckResult {
        try await LocalRepoUpdater.shared.checkForUpdates(repoPath: repoPath)
    }

    public func runUpdateScript(
        repoPath: String,
        forceApp: Bool = false,
        forceBackend: Bool = false,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        try await LocalRepoUpdater.shared.runUpdateScript(
            repoPath: repoPath,
            forceApp: forceApp,
            forceBackend: forceBackend,
            onOutput: onOutput
        )
    }

    // MARK: - Rules (via stdin)
    public func fetchRules() async throws -> UserRules {
        let result = await executor.execute(arguments: ["rules", "get"], timeout: 15.0)
        guard result.isSuccess, let data = result.stdout.data(using: .utf8) else {
            throw NukeroError.commandFailed(result.stderr.isEmpty ? L("Не удалось получить список правил") : result.stderr)
        }

        do {
            return try jsonDecoder.decode(UserRules.self, from: data)
        } catch {
            throw NukeroError.decodingError(L("Ошибка парсинга rules.json: %@", "\(error.localizedDescription)"))
        }
    }

    public func applyRules(_ rules: UserRules) async throws {
        let data = try jsonEncoder.encode(rules)
        let result = await executor.execute(arguments: ["rules", "apply", "--stdin"], stdinData: data, timeout: 40.0)
        if !result.isSuccess {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось применить правила")))
        }
    }

    // MARK: - GID 888 LAN Allowlist (via stdin)
    public func fetchLanAllowStatus() async throws -> LanAllowStatus {
        let result = await executor.execute(arguments: ["lan", "status", "--json"], timeout: 15.0)
        guard result.isSuccess, let data = result.stdout.data(using: .utf8) else {
            throw NukeroError.commandFailed(
                Self.sanitizeCLIError(result.stderr.isEmpty ? result.stdout : result.stderr, fallback: L("Не удалось получить статус LAN-доступа"))
            )
        }
        do {
            return try jsonDecoder.decode(LanAllowStatus.self, from: data)
        } catch {
            throw NukeroError.decodingError(L("Ошибка парсинга lan status: %@", "\(error.localizedDescription)"))
        }
    }

    public func applyLanAllow(_ payload: LanAllowApplyPayload) async throws -> LanAllowApplyResponse {
        let data = try jsonEncoder.encode(payload)
        let result = await executor.execute(arguments: ["lan", "apply", "--stdin"], stdinData: data, timeout: 20.0)
        guard result.isSuccess, let respData = result.stdout.data(using: .utf8) else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось обновить LAN-доступ")))
        }
        do {
            return try jsonDecoder.decode(LanAllowApplyResponse.self, from: respData)
        } catch {
            return LanAllowApplyResponse(status: "ok", enabled: payload.enabled, hosts: payload.hosts, activePfIps: [])
        }
    }

    public func discoverLanDevices() async throws -> LanDiscoverResponse {
        let result = await executor.execute(arguments: ["lan", "discover", "--json"], timeout: 10.0)
        guard result.isSuccess, let data = result.stdout.data(using: .utf8) else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(
                Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось выполнить поиск устройств в Wi-Fi"))
            )
        }
        do {
            return try jsonDecoder.decode(LanDiscoverResponse.self, from: data)
        } catch {
            throw NukeroError.decodingError(L("Ошибка парсинга lan discover: %@", "\(error.localizedDescription)"))
        }
    }

    // MARK: - Server Update (via stdin)
    public func updateServer(xrayConfigText: String) async throws -> String {
        guard let data = xrayConfigText.data(using: .utf8),
              let _ = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NukeroError.invalidConfig(L("Введенный текст не является валидным JSON"))
        }

        let result = await executor.execute(arguments: ["server", "update", "--stdin"], stdinData: data, timeout: 40.0)
        if !result.isSuccess {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось обновить сервер")))
        }

        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Server Profiles (via stdin)
    public func listSubscriptions() async throws -> [SubscriptionInfo] {
        let result = await executor.execute(arguments: ["server", "sub-list", "--json"], timeout: 15.0)
        guard result.isSuccess else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось получить список подписок")))
        }
        guard let data = result.stdout.data(using: .utf8) else {
            return []
        }
        return try jsonDecoder.decode([SubscriptionInfo].self, from: data)
    }

    public struct ExportedServer: Sendable, Equatable, Identifiable {
        public let id: String
        public let name: String
        public let format: String
        public let payload: String

        public init(id: String, name: String, format: String, payload: String) {
            self.id = id
            self.name = name
            self.format = format
            self.payload = payload
        }
    }

    /// Swaps the CLI's English User-Agent hint for the localized sentence.
    public static func localizedSubscriptionError(_ message: String) -> String {
        guard message.contains(SubscriptionUserAgent.errorHint) else { return message }
        return message.replacingOccurrences(of: SubscriptionUserAgent.errorHint, with: L("Попробуйте другой User-Agent в настройках подписки."))
    }

    public func importSubscription(
        url: String,
        name: String? = nil,
        sendHwid: Bool = false,
        userAgent: SubscriptionUserAgent = .default
    ) async throws -> Int {
        var payload: [String: Any] = ["url": url.trimmingCharacters(in: .whitespacesAndNewlines)]
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            payload["name"] = name
        }
        if sendHwid {
            payload["sendHwid"] = true
        }
        if userAgent != .default {
            payload["userAgent"] = userAgent.rawValue
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        let result = await executor.execute(arguments: ["server", "sub-import", "--stdin"], stdinData: data, timeout: 30.0)
        guard result.isSuccess else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.localizedSubscriptionError(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось импортировать подписку"))))
        }
        if let outData = result.stdout.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: outData) as? [String: Any],
           let count = obj["importedCount"] as? Int {
            return count
        }
        return 0
    }

    public func refreshSubscription(
        id: String,
        sendHwid: Bool? = nil,
        userAgent: SubscriptionUserAgent? = nil
    ) async throws -> (added: Int, updated: Int, removed: Int) {
        var payload: [String: Any] = ["id": id]
        if let sendHwid {
            payload["sendHwid"] = sendHwid
        }
        if let userAgent {
            payload["userAgent"] = userAgent.rawValue
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        let result = await executor.execute(arguments: ["server", "sub-refresh", "--stdin"], stdinData: data, timeout: 35.0)
        guard result.isSuccess else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.localizedSubscriptionError(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось обновить подписку"))))
        }
        if let outData = result.stdout.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: outData) as? [String: Any] {
            return (
                added: obj["addedCount"] as? Int ?? 0,
                updated: obj["updatedCount"] as? Int ?? 0,
                removed: obj["removedCount"] as? Int ?? 0
            )
        }
        return (0, 0, 0)
    }

    /// Owner's answer to a provider's address proposal (`sub-refresh --stdin`, no new sudoers line).
    /// `.acceptNewAddress` fetches from the proposed address and switches only if it returns a
    /// valid list; the other answers only update `servers.json`. The app never sees the full URLs.
    public enum SubscriptionAddressAnswer: Sendable {
        case acceptNewAddress, declineNewAddress, acceptFallback, declineFallback

        var payload: (key: String, value: String) {
            switch self {
            case .acceptNewAddress: return ("urlChange", "accept")
            case .declineNewAddress: return ("urlChange", "decline")
            case .acceptFallback: return ("fallback", "accept")
            case .declineFallback: return ("fallback", "decline")
            }
        }
    }

    public func answerSubscriptionAddress(id: String, answer: SubscriptionAddressAnswer) async throws {
        let data = try JSONSerialization.data(withJSONObject: ["id": id, answer.payload.key: answer.payload.value])
        let result = await executor.execute(arguments: ["server", "sub-refresh", "--stdin"], stdinData: data, timeout: 35.0)
        guard result.isSuccess else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.localizedSubscriptionError(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось сменить адрес подписки"))))
        }
    }

    /// Exports a server profile (`uri`, `awg-conf`, or `xray-json`) via admin password prompt (`osascript`),
    /// intentionally NOT via passwordless `sudoers`. Result stays strictly in memory.
    public func exportServer(id: String) async throws -> ExportedServer {
        let reqData = try JSONSerialization.data(withJSONObject: ["id": id])
        let reqJSON = String(decoding: reqData, as: UTF8.self)
        let script = """
        on run argv
            set reqJson to item 1 of argv
            set cmd to "printf '%s' " & quoted form of reqJson & " | /usr/local/bin/nukero server export --stdin"
            do shell script cmd with administrator privileges without altering line endings
        end run
        """

        return try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script, "--", reqJSON]
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()

            guard proc.terminationStatus == 0 else {
                let errStr = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if errStr.contains("-128") || errStr.localizedCaseInsensitiveContains("cancel") {
                    throw NukeroError.commandFailed(L("Экспорт отменён"))
                }
                throw NukeroError.commandFailed(errStr.isEmpty ? L("Не удалось экспортировать сервер") : errStr)
            }

            guard let obj = try? JSONSerialization.jsonObject(with: outData) as? [String: Any],
                  let payload = obj["payload"] as? String,
                  let format = obj["format"] as? String else {
                throw NukeroError.commandFailed(L("Некорректный ответ экспорта"))
            }
            let name = obj["name"] as? String ?? "Nukero"
            return ExportedServer(id: id, name: name, format: format, payload: payload)
        }.value
    }

    // MARK: - Encrypted backup (admin password prompt, intentionally NOT in sudoers)

    /// Largest archive the backend accepts on stdin (`nukero backup restore` reads at most 4 MiB of JSON).
    public static let maxBackupArchiveBytes = BackupLimits.archive

    /// Runs `/usr/local/bin/nukero <arguments>` as root through `osascript … with administrator privileges`,
    /// feeding `stdin` from a private `0600` file in a fresh `0700` directory. The request (backup password,
    /// archive) never appears in any process's argv; only the file path does. The file is removed afterwards.
    private func runAdminCLIWithStdin(arguments: [String], stdin: Data) async throws -> Data {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("nukero-admin-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let reqPath = dir.appendingPathComponent("request.json").path
        guard fm.createFile(atPath: reqPath, contents: nil, attributes: [.posixPermissions: 0o600]),
              let handle = FileHandle(forWritingAtPath: reqPath) else {
            throw NukeroError.commandFailed(L("Не удалось подготовить запрос"))
        }
        try handle.write(contentsOf: stdin)
        try handle.close()

        let cliArgs = arguments.joined(separator: " ")
        let script = """
        on run argv
            set cmd to "/usr/local/bin/nukero \(cliArgs) < " & quoted form of (item 1 of argv)
            do shell script cmd with administrator privileges without altering line endings
        end run
        """

        return try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script, "--", reqPath]
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            // Drain stderr concurrently so a chatty failure can never block stdout.
            let errTask = Task.detached { errPipe.fileHandleForReading.readDataToEndOfFile() }
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = await errTask.value
            proc.waitUntilExit()

            guard proc.terminationStatus == 0 else {
                let errStr = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if errStr.contains("-128") || errStr.localizedCaseInsensitiveContains("cancel") {
                    throw NukeroError.commandFailed(L("Операция отменена"))
                }
                // The CLI prints a JSON error on stderr; osascript wraps it in its own text.
                if let start = errStr.firstIndex(of: "{"), let end = errStr.lastIndex(of: "}"), start < end,
                   let obj = try? JSONSerialization.jsonObject(with: Data(errStr[start...end].utf8)) as? [String: Any],
                   let message = obj["message"] as? String, !message.isEmpty {
                    throw NukeroError.commandFailed(message)
                }
                throw NukeroError.commandFailed(errStr.isEmpty ? L("Команда завершилась с ошибкой") : errStr)
            }
            guard outData.count <= BackupLimits.response else {
                throw NukeroError.invalidConfig(L("Файл резервной копии слишком большой"))
            }
            return outData
        }.value
    }

    /// Encrypts servers, subscriptions, chains and rules in root-CLI; returns the `.nukero-backup` text.
    public func exportBackup(password: String, ruleProfiles: [RuleProfile]) async throws -> String {
        var req: [String: Any] = ["password": password]
        if !ruleProfiles.isEmpty {
            let encoded = try JSONEncoder().encode(ruleProfiles)
            req["ruleProfiles"] = try JSONSerialization.jsonObject(with: encoded)
        }
        let data = try JSONSerialization.data(withJSONObject: req)
        guard data.count <= BackupLimits.exportRequest else {
            throw NukeroError.invalidConfig(L("Файл резервной копии слишком большой"))
        }
        let out = try await runAdminCLIWithStdin(arguments: ["backup", "export", "--stdin"], stdin: data)
        guard let obj = try? JSONSerialization.jsonObject(with: out) as? [String: Any],
              let archive = obj["archive"] as? String, !archive.isEmpty else {
            throw NukeroError.decodingError(L("Некорректный ответ при создании резервной копии"))
        }
        guard BackupLimits.accepts(archive, password: password) else {
            throw NukeroError.invalidConfig(L("Файл резервной копии слишком большой"))
        }
        return archive
    }

    public struct BackupRestoreResult: Sendable, Equatable {
        public let serverCount: Int
        public let subscriptionCount: Int
        public let ruleProfiles: [RuleProfile]
    }

    /// Validates and restores a `.nukero-backup` in root-CLI (which re-applies rules and the active server).
    public func restoreBackup(archive: String, password: String) async throws -> BackupRestoreResult {
        guard BackupLimits.accepts(archive, password: password) else {
            throw NukeroError.invalidConfig(L("Файл резервной копии слишком большой"))
        }
        let data = try JSONSerialization.data(withJSONObject: ["password": password, "archive": archive])
        let out = try await runAdminCLIWithStdin(arguments: ["backup", "restore", "--stdin"], stdin: data)
        guard let obj = try? JSONSerialization.jsonObject(with: out) as? [String: Any] else {
            throw NukeroError.decodingError(L("Некорректный ответ при восстановлении"))
        }
        var profiles: [RuleProfile] = []
        if let raw = obj["ruleProfiles"] {
            guard raw is [Any], let encoded = try? JSONSerialization.data(withJSONObject: raw),
                  let decoded = try? JSONDecoder().decode([RuleProfile].self, from: encoded) else {
                throw NukeroError.decodingError(L("Системные данные восстановлены. Не удалось прочитать профили правил."))
            }
            profiles = decoded.filter { !$0.isBuiltIn }
        }
        return BackupRestoreResult(
            serverCount: obj["serverCount"] as? Int ?? 0,
            subscriptionCount: obj["subscriptionCount"] as? Int ?? 0,
            ruleProfiles: profiles
        )
    }

    public func deleteSubscription(id: String) async throws {
        let data = try JSONEncoder().encode(["id": id])
        let result = await executor.execute(arguments: ["server", "sub-delete", "--stdin"], stdinData: data, timeout: 20.0)
        guard result.isSuccess else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось удалить подписку")))
        }
    }

    public func listServers() async throws -> [ServerProfile] {
        let result = await executor.execute(arguments: ["server", "list", "--json"], timeout: 15.0)
        guard result.isSuccess else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось получить список серверов")))
        }
        guard let data = result.stdout.data(using: .utf8) else {
            throw NukeroError.commandFailed(L("Пустой ответ от сервера"))
        }
        do {
            return try jsonDecoder.decode([ServerProfile].self, from: data)
        } catch {
            throw NukeroError.decodingError(L("Ошибка парсинга списка серверов: %@", "\(error.localizedDescription)"))
        }
    }

    /// Imports a `vless://`/`trojan://`/`vmess://`/`ss://` link, `vpn://` key, WireGuard/AmneziaWG `.conf` or Xray JSON; the backend detects the format.
    /// A `name` overrides the format's own name (an AmneziaWG `.conf` has none) and is sent in the
    /// `{"config", "name"}` envelope; without it the text goes as is, which every backend accepts.
    public func importServer(text: String, name: String? = nil) async throws -> ImportServerResponse {
        let data: Data
        if let rawName = name, !rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let validName = ServerProfile.normalizedName(rawName) else {
                throw NukeroError.invalidConfig(Self.invalidNameMessage)
            }
            let config = String(decoding: try Self.serverPayload(text), as: UTF8.self)
            data = try jsonEncoder.encode(["config": config, "name": validName])
        } else {
            data = try Self.serverPayload(text)
        }
        // AmneziaWG validation runs `nukero-awg check` and may resolve the endpoint.
        let result = await executor.execute(arguments: ["server", "import", "--stdin"], stdinData: data, timeout: 30.0)
        guard result.isSuccess else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            if Self.isOutdatedBackendError(errorDetails) || (name != nil && Self.isLegacyXrayParseError(errorDetails)) {
                throw NukeroError.backendOutdated
            }
            throw NukeroError.commandFailed(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось импортировать профиль")))
        }

        guard let outData = result.stdout.data(using: .utf8),
              let response = try? jsonDecoder.decode(ImportServerResponse.self, from: outData) else {
            throw NukeroError.commandFailed(L("Не удалось прочитать ответ добавления сервера"))
        }
        guard response.server != nil else {
            throw NukeroError.commandFailed(response.message ?? L("Не удалось импортировать профиль"))
        }
        return response
    }

    /// Kept for callers that only know VLESS links; every format goes through `server import`.
    public func importVless(uriText: String) async throws -> ServerProfile {
        let response = try await importServer(text: uriText)
        guard let server = response.server else {
            throw NukeroError.commandFailed(L("Не удалось импортировать профиль"))
        }
        return server
    }

    /// Replaces the config of profile `id` with any supported format, keeping its id and name.
    /// The active server is re-activated by the backend with full rollback on failure.
    public func replaceServerConfig(id: String, text: String) async throws -> ReplaceServerResponse {
        let config = String(decoding: try Self.serverPayload(text), as: UTF8.self)
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else {
            throw NukeroError.invalidConfig(L("Некорректный ID сервера"))
        }
        let payload = try jsonEncoder.encode(["id": trimmedId, "config": config])
        let result = await executor.execute(arguments: ["server", "update", "--stdin"], stdinData: payload, timeout: 60.0)
        guard result.isSuccess else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            if Self.isOutdatedBackendError(errorDetails) {
                throw NukeroError.backendOutdated
            }
            throw NukeroError.commandFailed(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось заменить конфигурацию сервера")))
        }
        guard let outData = result.stdout.data(using: .utf8),
              let response = try? jsonDecoder.decode(ReplaceServerResponse.self, from: outData),
              response.serverId != nil else {
            // An old backend reads `{"id","config"}` as Xray JSON and never answers with serverId.
            throw NukeroError.backendOutdated
        }
        return response
    }

    /// Renames profile `id`. The backend never restarts the tunnel for it: the name is in no daemon config.
    public func renameServer(id: String, name: String) async throws -> RenameServerResponse {
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else {
            throw NukeroError.invalidConfig(L("Некорректный ID сервера"))
        }
        guard let validName = ServerProfile.normalizedName(name) else {
            throw NukeroError.invalidConfig(Self.invalidNameMessage)
        }
        let payload = try jsonEncoder.encode(["id": trimmedId, "name": validName])
        let result = await executor.execute(arguments: ["server", "update", "--stdin"], stdinData: payload, timeout: 30.0)
        guard result.isSuccess else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            if Self.isOutdatedBackendError(errorDetails) || Self.isLegacyXrayParseError(errorDetails) {
                throw NukeroError.backendOutdated
            }
            throw NukeroError.commandFailed(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось переименовать сервер")))
        }
        guard let outData = result.stdout.data(using: .utf8),
              let response = try? jsonDecoder.decode(RenameServerResponse.self, from: outData),
              response.serverId != nil else {
            throw NukeroError.backendOutdated
        }
        return response
    }

    /// Attaches or clears an Xray entry relay (`relayServerId`) on profile `id`.
    /// When `id` is currently active, the backend re-activates it with full rollback on failure.
    public func setServerRelay(id: String, relayServerId: String?) async throws -> SetServerRelayResponse {
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else {
            throw NukeroError.invalidConfig(L("Некорректный ID сервера"))
        }
        let cleanedRelay: String? = relayServerId.flatMap { raw in
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        let body: [String: Any] = [
            "id": trimmedId,
            "relayServerId": cleanedRelay ?? NSNull()
        ]
        let payload = try JSONSerialization.data(withJSONObject: body)
        let result = await executor.execute(arguments: ["server", "update", "--stdin"], stdinData: payload, timeout: 60.0)
        guard result.isSuccess else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            if Self.isOutdatedBackendError(errorDetails) || Self.isLegacyXrayParseError(errorDetails) {
                throw NukeroError.backendOutdated
            }
            throw NukeroError.commandFailed(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось изменить входной релей")))
        }
        guard let outData = result.stdout.data(using: .utf8),
              let response = try? jsonDecoder.decode(SetServerRelayResponse.self, from: outData),
              response.serverId != nil else {
            throw NukeroError.backendOutdated
        }
        return response
    }

    /// Sets or clears TLS Fragment / UDP Noise on profile `id` (`server update --stdin` `antiDpi`).
    /// The backend validates against the server's transport and Xray, and reconnects a live server.
    public func setServerAntiDPI(
        id: String,
        tlsFragment: AntiDPIChange<TLSFragmentSettings>,
        udpNoise: AntiDPIChange<UDPNoiseSettings>,
        skipConnectivityCheck: Bool = false
    ) async throws -> SetAntiDPIResponse {
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else {
            throw NukeroError.invalidConfig(L("Некорректный ID сервера"))
        }
        var override: [String: Any] = [:]
        switch tlsFragment {
        case .unchanged: break
        case .off: override["tlsFragment"] = NSNull()
        case .set(let f): override["tlsFragment"] = ["packets": f.packets, "length": f.length, "interval": f.interval]
        }
        switch udpNoise {
        case .unchanged: break
        case .off: override["udpNoise"] = NSNull()
        case .set(let n): override["udpNoise"] = ["rand": n.rand, "delay": n.delay]
        }
        guard !override.isEmpty else {
            throw NukeroError.invalidConfig(L("Нет изменений"))
        }
        var request: [String: Any] = ["id": trimmedId, "antiDpi": override]
        if skipConnectivityCheck { request["force"] = true }
        let payload = try JSONSerialization.data(withJSONObject: request)
        let result = await executor.execute(arguments: ["server", "update", "--stdin"], stdinData: payload, timeout: 60.0)
        guard result.isSuccess else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            if Self.isOutdatedBackendError(errorDetails) || Self.isLegacyXrayParseError(errorDetails) {
                throw NukeroError.backendOutdated
            }
            throw NukeroError.commandFailed(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось изменить защиту от DPI")))
        }
        guard let outData = result.stdout.data(using: .utf8),
              let response = try? jsonDecoder.decode(SetAntiDPIResponse.self, from: outData),
              response.serverId != nil,
              response.status == "ok" || response.isUnverified else {
            throw NukeroError.backendOutdated
        }
        return response
    }

    static let invalidNameMessage =
        L("Название — от 1 до %@ символов, без переносов строк", "\(ServerProfile.nameMaxScalars)")

    /// A backend that predates a JSON request shape parses it as Xray JSON and fails looking for
    /// a proxy outbound; the request itself was fine, the backend is old.
    static func isLegacyXrayParseError(_ raw: String) -> Bool {
        raw.lowercased().contains("could not find a valid proxy outbound")
    }

    private static func serverPayload(_ text: String) throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NukeroError.invalidConfig(L("Вставьте ссылку, ключ или конфигурацию сервера"))
        }
        let data = Data(trimmed.utf8)
        guard data.count <= ServerImportFormat.maxInputBytes else {
            throw NukeroError.invalidConfig(L("Конфигурация больше 1 МиБ"))
        }
        return data
    }

    /// Recognises a backend that predates `server import`: argparse rejects the subcommand,
    /// or the old exact-match sudoers has no line for it, so `sudo -n` asks for a password.
    static func isOutdatedBackendError(_ raw: String) -> Bool {
        let text = raw.lowercased()
        if text.contains("invalid choice: 'import'") { return true }
        if text.contains("sudo:") && (text.contains("a password is required") || text.contains("is not allowed")) {
            return true
        }
        return false
    }

    public func activateServer(id: String) async throws {
        guard let data = id.data(using: .utf8) else {
            throw NukeroError.invalidConfig(L("Некорректный ID сервера"))
        }
        let result = await executor.execute(arguments: ["server", "activate", "--stdin"], stdinData: data, timeout: 40.0)
        guard result.isSuccess else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось активировать сервер")))
        }
    }

    public func deleteServer(id: String) async throws {
        guard let data = id.data(using: .utf8) else {
            throw NukeroError.invalidConfig(L("Некорректный ID сервера"))
        }
        let result = await executor.execute(arguments: ["server", "delete", "--stdin"], stdinData: data, timeout: 15.0)
        guard result.isSuccess else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось удалить сервер")))
        }
    }

    /// `settings` (owner's probe target and timeout) go on stdin; the wait grows with the
    /// timeout and the number of servers (`PingSettings.cliTimeout`).
    public func pingServers(settings: PingSettings = PingPreferences.stored(), serverCount: Int) async throws -> [ServerPingResult] {
        let payload = try JSONEncoder().encode(settings)
        let result = await executor.execute(
            arguments: ["server", "ping", "--json", "--stdin"],
            stdinData: payload,
            timeout: settings.cliTimeout(serverCount: serverCount)
        )
        guard result.isSuccess, let data = result.stdout.data(using: .utf8), !data.isEmpty else {
            let errorDetails = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(errorDetails, fallback: L("Не удалось выполнить пинг серверов")))
        }
        do {
            return try jsonDecoder.decode([ServerPingResult].self, from: data)
        } catch {
            throw NukeroError.decodingError(L("Ошибка разбора результатов пинга: %@", "\(error.localizedDescription)"))
        }
    }

    /// Stores the autofailover setting that nukero-netwatch reads (`/var/db/nukero/failover.json`).
    public func setAutoFailover(enabled: Bool) async throws {
        let result = enabled
            ? await executor.execute(arguments: ["failover", "on"], timeout: 20.0)
            : await executor.execute(arguments: ["failover", "off"], timeout: 20.0)
        guard result.isSuccess else {
            let details = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(details, fallback: L("Не удалось сохранить настройку автопереключения")))
        }
    }

    /// Stores whether nukero-netwatch returns to the preferred server on its own (`failover.json` `failback`).
    public func setAutoFailback(enabled: Bool) async throws {
        let result = enabled
            ? await executor.execute(arguments: ["failover", "failback", "on"], timeout: 20.0)
            : await executor.execute(arguments: ["failover", "failback", "off"], timeout: 20.0)
        guard result.isSuccess else {
            let details = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(details, fallback: L("Не удалось сохранить настройку автовозврата")))
        }
    }

    /// Stores the owner's backup server order (`nil` = automatic) and the servers excluded from
    /// automatic failover (`failover.json` `order`/`excluded`, read by nukero-netwatch every cycle).
    public func setFailoverBackups(order: [String]?, excluded: [String]) async throws {
        let payload: [String: Any] = [
            "order": order.map { $0 as Any } ?? NSNull(),
            "excluded": excluded,
        ]
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        } catch {
            throw NukeroError.commandFailed(L("Не удалось сохранить порядок запасных серверов"))
        }
        let result = await executor.execute(arguments: ["failover", "backups", "--stdin"], stdinData: data, timeout: 20.0)
        guard result.isSuccess else {
            let details = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(details, fallback: L("Не удалось сохранить порядок запасных серверов")))
        }
    }

    public func syncPfEgress() async throws {
        let result = await executor.execute(arguments: ["server", "sync-pf"], timeout: 25.0)
        if !result.isSuccess {
            let details = result.stderr.isEmpty ? result.stdout : result.stderr
            throw NukeroError.commandFailed(Self.sanitizeCLIError(details, fallback: L("Не удалось обновить nukero/egress")))
        }
    }

    private lazy var healthProbeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4.0
        config.timeoutIntervalForResource = 5.0
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 1
        config.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: 18089,
            kCFNetworkProxiesHTTPSEnable as String: true,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: 18089
        ]
        return URLSession(configuration: config, delegate: NoRedirectDelegate.shared, delegateQueue: nil)
    }()

    // MARK: - Real Upstream Tunnel Health Probe (via 127.0.0.1:18089)
    public func measureTunnelHealth() async -> (ok: Bool, latencyMs: Int?, error: String?) {
        let probeUrls = [
            "https://cp.cloudflare.com/generate_204",
            "https://www.gstatic.com/generate_204"
        ]

        let session = healthProbeSession

        var lastError: String? = nil
        for rawUrl in probeUrls {
            guard let url = URL(string: rawUrl) else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 4.0
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            req.setValue("close", forHTTPHeaderField: "Connection")

            let started = Date()
            do {
                let (_, response) = try await session.data(for: req)
                let ms = max(1, Int(round(Date().timeIntervalSince(started) * 1000.0)))
                // generate_204 answers exactly 204; a 200/30x is a portal or a middlebox, not the tunnel.
                if let http = response as? HTTPURLResponse, http.statusCode == 204 {
                    return (true, ms, nil)
                }
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                lastError = "HTTP \(code)"
            } catch {
                lastError = error.localizedDescription
            }
        }
        return (false, nil, lastError ?? "Tunnel health probe failed")
    }

    internal static var canUseUserNotificationCenter: Bool {
        guard NSClassFromString("XCTestCase") == nil else { return false }
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension.lowercased() == "app" else { return false }
        guard let bundleId = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleId.isEmpty else {
            return false
        }
        return true
    }

    private static func postOsascriptNotification(title: String, message: String) {
        DispatchQueue.global(qos: .utility).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = [
                "-e",
                "on run argv\ndisplay notification (item 2 of argv) with title (item 1 of argv)\nend run",
                title,
                message
            ]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
        }
    }

    public func sendUserNotification(title: String, message: String) {
        guard NSClassFromString("XCTestCase") == nil else { return }
        if Self.canUseUserNotificationCenter {
            let center = UNUserNotificationCenter.current()
            center.requestAuthorization(options: [.alert, .sound]) { granted, authError in
                guard granted, authError == nil else {
                    Self.postOsascriptNotification(title: title, message: message)
                    return
                }
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = message
                content.sound = .default
                let request = UNNotificationRequest(
                    identifier: UUID().uuidString,
                    content: content,
                    trigger: nil
                )
                center.add(request) { addError in
                    if addError != nil {
                        Self.postOsascriptNotification(title: title, message: message)
                    }
                }
            }
        } else {
            Self.postOsascriptNotification(title: title, message: message)
        }
    }

    // MARK: - Audit Test
    public func runAudit() async throws -> AuditReport {
        let result = await executor.execute(arguments: ["test", "--json"], timeout: 60.0)
        guard let data = result.stdout.data(using: .utf8), !data.isEmpty else {
            let msg = result.stderr.isEmpty ? L("Не удалось получить результат тестирования") : result.stderr
            throw NukeroError.commandFailed(msg)
        }

        do {
            return try jsonDecoder.decode(AuditReport.self, from: data)
        } catch {
            throw NukeroError.decodingError(L("Ошибка парсинга аудита: %@", "\(error.localizedDescription)"))
        }
    }

    /// Explicit, consented reference (provider) IP for the egress checks. The real address is sent to
    /// an external service from the GID 890 worker; the UI must show the warning before calling this.
    public func acquireReferenceIP() async throws {
        let result = await executor.execute(arguments: ["reference", "acquire", "--yes", "--json"], timeout: 40.0)
        guard result.isSuccess else {
            let details = result.stdout.isEmpty ? result.stderr : result.stdout
            throw NukeroError.commandFailed(
                Self.sanitizeCLIError(details, fallback: L("Не удалось получить эталонный IP"))
            )
        }
    }

    // MARK: - Sanitized Diagnostics & Logs
    public func fetchDiagnosticLogs() async throws -> DiagnosticsLogsSnapshot {
        let result = await executor.execute(arguments: ["logs", "--json"], timeout: 20.0)
        guard result.isSuccess, let data = result.stdout.data(using: .utf8), !data.isEmpty else {
            let msg = result.stderr.isEmpty ? L("Не удалось получить диагностические логи") : result.stderr
            throw NukeroError.commandFailed(msg.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        do {
            return try jsonDecoder.decode(DiagnosticsLogsSnapshot.self, from: data)
        } catch {
            throw NukeroError.decodingError(L("Ошибка парсинга логов: %@", "\(error.localizedDescription)"))
        }
    }
}
