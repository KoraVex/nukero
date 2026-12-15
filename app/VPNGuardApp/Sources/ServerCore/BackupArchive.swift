import BypassProbeCore
import CommonCrypto
import CoreRuntime
import CryptoKit
import Foundation
import RoutingCore
import Security
import StateCore
import SysNetCore
import VPNGuardSchema

/// Encrypted `.vpnguard-backup` archive (AES-256-GCM over PBKDF2-HMAC-SHA256 >= 600,000 iterations).
public enum BackupArchive {
    public static let formatVersion = 1
    public static let defaultIterations: UInt32 = 600_000
    public static let minIterations: UInt32 = 600_000
    public static let minPasswordLength = 8

    public enum BackupError: Error, Equatable, CustomStringConvertible {
        case weakPassword
        case invalidArchive(String)
        case unsupportedVersion(Int)
        case authenticationFailed
        case cryptoFailure(String)
        case invalidServerInBackup(String)

        public var description: String {
            switch self {
            case .weakPassword:
                return "Backup password must be at least \(minPasswordLength) characters"
            case .invalidArchive(let msg):
                return "Invalid backup archive: \(msg)"
            case .unsupportedVersion(let v):
                return "Unsupported backup format version: \(v) (expected \(formatVersion))"
            case .authenticationFailed:
                return "Decryption failed: wrong password or corrupted backup archive"
            case .cryptoFailure(let msg):
                return "Crypto error: \(msg)"
            case .invalidServerInBackup(let msg):
                return "Backup contains invalid server profile: \(msg)"
            }
        }
    }

    public static func deriveKey(password: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        guard password.utf8.count >= minPasswordLength else {
            throw BackupError.weakPassword
        }
        guard iterations >= minIterations else {
            throw BackupError.invalidArchive("KDF iterations (\(iterations)) below minimum \(minIterations)")
        }
        let passData = Data(password.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        let status: Int32 = passData.withUnsafeBytes { passPtr in
            salt.withUnsafeBytes { saltPtr in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passPtr.bindMemory(to: Int8.self).baseAddress,
                    passData.count,
                    saltPtr.bindMemory(to: UInt8.self).baseAddress,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    &derived,
                    derived.count
                )
            }
        }
        guard status == kCCSuccess else {
            throw BackupError.cryptoFailure("PBKDF2 exited \(status)")
        }
        return SymmetricKey(data: Data(derived))
    }

    /// Encrypts `payload` JSON into a `.vpnguard-backup` JSON string.
    public static func seal(
        payload: JSONValue,
        password: String,
        iterations: UInt32 = defaultIterations
    ) throws -> String {
        var saltBytes = [UInt8](repeating: 0, count: 32)
        let rng = SecRandomCopyBytes(kSecRandomDefault, saltBytes.count, &saltBytes)
        guard rng == errSecSuccess else {
            throw BackupError.cryptoFailure("RNG failed (\(rng))")
        }
        let salt = Data(saltBytes)
        let key = try deriveKey(password: password, salt: salt, iterations: iterations)
        let plaintext = try payload.encodeData(pretty: false, sortedKeys: true)

        let sealedBox: AES.GCM.SealedBox
        do {
            sealedBox = try AES.GCM.seal(plaintext, using: key)
        } catch {
            throw BackupError.cryptoFailure("\(error)")
        }
        guard let combined = sealedBox.combined else {
            throw BackupError.cryptoFailure("Missing combined AES-GCM output")
        }

        let envelope: JSONValue = .object([
            "version": .int(Int64(formatVersion)),
            "kdf": .string("pbkdf2-hmac-sha256"),
            "iterations": .int(Int64(iterations)),
            "salt": .string(salt.base64EncodedString()),
            "cipher": .string("aes-256-gcm"),
            "sealed": .string(combined.base64EncodedString()),
        ])
        let data = try envelope.encodeData(pretty: true, sortedKeys: true)
        return String(decoding: data, as: UTF8.self)
    }

    /// Decrypts and authenticates a `.vpnguard-backup` JSON string.
    public static func open(archiveString: String, password: String) throws -> JSONValue {
        guard let parsed = try? JSONValue.parse(string: archiveString),
              let env = parsed.objectValue else {
            throw BackupError.invalidArchive("not a JSON object")
        }
        guard let ver = env["version"]?.intValue else {
            throw BackupError.invalidArchive("missing version")
        }
        guard ver == formatVersion else {
            throw BackupError.unsupportedVersion(ver)
        }
        guard env["kdf"]?.stringValue == "pbkdf2-hmac-sha256",
              env["cipher"]?.stringValue == "aes-256-gcm",
              let rawIter = env["iterations"]?.intValue,
              rawIter >= Int(minIterations),
              let saltB64 = env["salt"]?.stringValue,
              let salt = Data(base64Encoded: saltB64),
              salt.count >= 16,
              let sealedB64 = env["sealed"]?.stringValue,
              let combined = Data(base64Encoded: sealedB64) else {
            throw BackupError.invalidArchive("missing or malformed KDF/cipher fields")
        }

        let key = try deriveKey(password: password, salt: salt, iterations: UInt32(rawIter))
        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            plaintext = try AES.GCM.open(box, using: key)
        } catch {
            throw BackupError.authenticationFailed
        }
        guard let payload = try? JSONValue.parse(data: plaintext) else {
            throw BackupError.invalidArchive("decrypted payload is not valid JSON")
        }
        return payload
    }

    // MARK: - Root-CLI Export & Restore

    /// Implements `vpnguard backup export --stdin` (`{"password": "...", "ruleProfiles": [...]}`).
    public static func exportBackup(
        rawInput: String,
        paths: VPNGuardPaths = .system
    ) -> ServerCommands.CommandOutput {
        guard let req = try? JSONValue.parse(string: rawInput),
              let reqObj = req.objectValue,
              let password = reqObj["password"]?.stringValue else {
            return .error("Expected JSON object with 'password' field")
        }

        let store = ServerStore.load(paths: paths, persistIfMigrated: false)
        let (rules, _) = SingBoxBuilder.readRules(paths: paths, createIfMissing: false)
        var payloadObj: [String: JSONValue] = [
            "createdAt": .int(Int64(Date().timeIntervalSince1970)),
            "appVersion": .string(VPNGuardVersion.current),
            "serverStore": .object(store),
            "rules": rules,
        ]
        if let profiles = reqObj["ruleProfiles"] {
            payloadObj["ruleProfiles"] = profiles
        }

        do {
            let archive = try seal(payload: .object(payloadObj), password: password)
            return .ok(.object([
                "status": .string("ok"),
                "archive": .string(archive),
            ]))
        } catch {
            return .error("\(error)")
        }
    }

    /// Upper bound on servers accepted from a backup (subscriptions are capped at 200 each).
    public static let maxRestoredServers = 2000

    /// Resolves nothing: restore validation must never touch the network.
    struct OfflineProber: BypassProbing {
        func resolveHostIPv4(_ host: String) -> [String] { [] }
        func physicalDefaultInterface() -> String? { nil }
    }

    /// Validates a restored `servers.json` with the same parsers and validators as `server import`:
    /// Xray profiles go through `ServerProfileBuilder.parseXrayServerJSON` (protocol whitelist, single proxy
    /// outbound, ports, VLESS encryption, proxy host policy) plus `xray run -test`; AmneziaWG profiles through
    /// `ServerImport.validationDaemonConfig` plus `vpnguard-awg check`. References (relay, active, preferred,
    /// subscription) must resolve inside the store.
    public static func validateRestoredStore(
        _ storeObj: [String: JSONValue],
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) throws {
        let servers = try (storeObj["servers"]?.arrayValue ?? []).map { item -> [String: JSONValue] in
            guard let obj = item.objectValue else {
                throw BackupError.invalidServerInBackup("server entry is not an object")
            }
            return obj
        }
        guard servers.count <= maxRestoredServers else {
            throw BackupError.invalidServerInBackup("too many servers (\(servers.count) > \(maxRestoredServers))")
        }

        var byId: [String: [String: JSONValue]] = [:]
        for srv in servers {
            guard let id = srv["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                throw BackupError.invalidServerInBackup("server without id")
            }
            guard byId[id] == nil else {
                throw BackupError.invalidServerInBackup("duplicate server id '\(id)'")
            }
            byId[id] = srv
        }

        let subscriptions = try (storeObj["subscriptions"]?.arrayValue ?? []).map { item -> [String: JSONValue] in
            guard let obj = item.objectValue,
                  let subId = obj["id"]?.stringValue, !subId.isEmpty,
                  let url = obj["url"]?.stringValue else {
                throw BackupError.invalidServerInBackup("malformed subscription entry")
            }
            do {
                _ = try SubscriptionSSRF.validateURL(url)
            } catch {
                throw BackupError.invalidServerInBackup("subscription '\(obj["name"]?.stringValue ?? subId)' has an invalid URL")
            }
            return obj
        }
        let subIds = Set(subscriptions.compactMap { $0["id"]?.stringValue })

        let allowedOutbounds: Set<String> = ["vless", "vmess", "trojan", "shadowsocks", "socks", "http", "hysteria", "blackhole"]
        for srv in servers {
            let name = srv["name"]?.stringValue ?? srv["id"]?.stringValue ?? "Unnamed"
            if UpstreamEngineRegistry.engineForServer(.object(srv)) == .amneziaWG {
                let daemonCfg: [String: JSONValue]
                do {
                    daemonCfg = try ServerImport.validationDaemonConfig(for: srv, paths: paths)
                } catch {
                    throw BackupError.invalidServerInBackup("'\(name)': \(error)")
                }
                let (ok, msg) = AWGConfig.validateDaemonConfig(daemonCfg, paths: paths, runner: runner)
                guard ok else {
                    throw BackupError.invalidServerInBackup("'\(name)': \(msg)")
                }
                if let relay = srv["relayServerId"]?.stringValue, !relay.isEmpty {
                    throw BackupError.invalidServerInBackup("'\(name)': AmneziaWG profiles cannot use a relay")
                }
            } else {
                guard let xc = srv["xrayConfig"]?.objectValue,
                      let outbounds = xc["outbounds"]?.arrayValue, !outbounds.isEmpty else {
                    throw BackupError.invalidServerInBackup("'\(name)': missing xrayConfig")
                }
                for ob in outbounds {
                    let proto = (ob["protocol"]?.stringValue ?? "").lowercased()
                    guard allowedOutbounds.contains(proto) else {
                        throw BackupError.invalidServerInBackup("'\(name)': forbidden outbound '\(proto)'")
                    }
                }
                let parsed: [String: JSONValue]
                do {
                    parsed = try ServerProfileBuilder.parseXrayServerJSON(xc, defaultName: name, prober: OfflineProber())
                } catch {
                    throw BackupError.invalidServerInBackup("'\(name)': \(error)")
                }
                let storedHost = (srv["host"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let storedPort = srv["port"]?.intValue ?? -1
                guard storedHost.caseInsensitiveCompare(parsed["host"]?.stringValue ?? "") == .orderedSame,
                      storedPort == (parsed["port"]?.intValue ?? -2) else {
                    throw BackupError.invalidServerInBackup("'\(name)': host/port do not match its xrayConfig")
                }
                if let range = srv["portRange"]?.stringValue, !range.isEmpty {
                    do {
                        _ = try PFEgress.validatePortRange(range)
                    } catch {
                        throw BackupError.invalidServerInBackup("'\(name)': \(error)")
                    }
                }
                let (ok, msg) = XrayConfigBuilder.validateConfig(xc, paths: paths, runner: runner)
                guard ok else {
                    throw BackupError.invalidServerInBackup("'\(name)': \(msg)")
                }
                if let relayId = srv["relayServerId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !relayId.isEmpty {
                    guard let relay = byId[relayId], relayId != srv["id"]?.stringValue else {
                        throw BackupError.invalidServerInBackup("'\(name)': relay '\(relayId)' not found")
                    }
                    guard UpstreamEngineRegistry.engineForServer(.object(relay)) == .xray,
                          (relay["relayServerId"]?.stringValue ?? "").isEmpty else {
                        throw BackupError.invalidServerInBackup("'\(name)': relay must be a single-hop Xray profile")
                    }
                }
            }
            if let subId = srv["subscriptionId"]?.stringValue, !subId.isEmpty, !subIds.contains(subId) {
                throw BackupError.invalidServerInBackup("'\(name)': unknown subscription '\(subId)'")
            }
            if let orphanOf = srv[SubscriptionCommands.orphanedFromKey]?.stringValue, !orphanOf.isEmpty, !subIds.contains(orphanOf) {
                throw BackupError.invalidServerInBackup("'\(name)': unknown subscription '\(orphanOf)'")
            }
            if let override = srv[AntiDPI.overrideKey] {
                do {
                    _ = try AntiDPI.validatedOverride(override, for: srv)
                } catch {
                    throw BackupError.invalidServerInBackup("'\(name)': \(error)")
                }
            }
        }

        for key in ["activeId", "preferredId"] {
            if let ref = storeObj[key]?.stringValue, !ref.isEmpty, byId[ref] == nil {
                throw BackupError.invalidServerInBackup("\(key) '\(ref)' does not match any server")
            }
        }
    }

    /// Implements `vpnguard backup restore --stdin` (`{"password": "...", "archive": "..."}`).
    /// Validates every server and the rules OUTSIDE `StateLock` (validators spawn `xray`/`vpnguard-awg`), then under
    /// `StateLock` writes `servers.json`, applies the rules (`sing-box` config + check + kickstart) and re-activates
    /// the active server (Xray/AWG config, PF `vpnguard/egress`, `active_server.json`). Any failure restores the
    /// previous `servers.json` / `rules.json` and re-applies them.
    public static func restoreBackup(
        rawInput: String,
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil
    ) -> ServerCommands.CommandOutput {
        guard let req = try? JSONValue.parse(string: rawInput),
              let reqObj = req.objectValue,
              let password = reqObj["password"]?.stringValue,
              let archive = reqObj["archive"]?.stringValue else {
            return .error("Expected JSON object with 'password' and 'archive' fields")
        }

        let payload: JSONValue
        do {
            payload = try open(archiveString: archive, password: password)
        } catch {
            return .error("\(error)")
        }

        guard let payloadObj = payload.objectValue,
              let storeObj = payloadObj["serverStore"]?.objectValue else {
            return .error("Backup archive is missing serverStore")
        }

        do {
            try validateRestoredStore(storeObj, paths: paths, runner: runner)
        } catch {
            return .error("\(error)")
        }

        let rulesVal = payloadObj["rules"]
        if let rulesVal {
            guard let rObj = rulesVal.objectValue, rObj["apps"] != nil, rObj["domains"] != nil else {
                return .error("Backup contains invalid rules: must contain 'apps' and 'domains'")
            }
            do {
                _ = try SingBoxBuilder.buildConfig(rules: rulesVal, relayIPs: [], apiSecret: "validate", paths: paths)
            } catch {
                return .error("Backup contains invalid rules: \(error)")
            }
        }

        let serverCount = (storeObj["servers"]?.arrayValue ?? []).count
        let subscriptionCount = (storeObj["subscriptions"]?.arrayValue ?? []).count
        let resolvedProber = prober ?? BypassProbeClient(paths: paths, runner: runner)

        do {
            return try StateLock.withLock(paths: paths) {
                let fm = FileManager.default
                let prevStoreData = fm.contents(atPath: paths.serversFilePath)
                let prevRulesData = fm.contents(atPath: paths.rulesFilePath)
                let prevActiveId = ServerStore.load(paths: paths, persistIfMigrated: false, prober: resolvedProber)["activeId"]?.stringValue ?? ""

                func reapply(rules: JSONValue?, activeId: String) throws {
                    if let rules {
                        try SingBoxBuilder.applyRulesLocked(rules, paths: paths, runner: runner, prober: resolvedProber)
                    }
                    if !activeId.isEmpty {
                        let res = ServerActivator.activate(serverId: activeId, paths: paths, runner: runner, prober: resolvedProber)
                        if !res.ok {
                            throw ServerCoreError.message(res.message)
                        }
                    }
                }

                do {
                    try ServerStore.save(storeObj, paths: paths)
                    try reapply(rules: rulesVal, activeId: storeObj["activeId"]?.stringValue ?? "")
                } catch {
                    // Roll back to the previous on-disk state and re-apply it (best effort).
                    if let prevStoreData {
                        try? AtomicFile.write(prevStoreData, to: paths.serversFilePath, mode: 0o600)
                    } else {
                        try? fm.removeItem(atPath: paths.serversFilePath)
                    }
                    let prevRules = prevRulesData.flatMap { try? JSONValue.parse(data: $0) }
                    try? reapply(rules: rulesVal == nil ? nil : prevRules, activeId: prevActiveId)
                    return .error("Restore failed and was rolled back: \(error)")
                }

                var out: [String: JSONValue] = [
                    "status": .string("ok"),
                    "serverCount": .int(Int64(serverCount)),
                    "subscriptionCount": .int(Int64(subscriptionCount)),
                    "reactivated": .bool(!(storeObj["activeId"]?.stringValue ?? "").isEmpty),
                ]
                if let profiles = payloadObj["ruleProfiles"] {
                    out["ruleProfiles"] = profiles
                }
                return .ok(.object(out))
            }
        } catch {
            return .error("\(error)")
        }
    }
}
