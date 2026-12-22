import BypassProbeCore
import CommonCrypto
import CoreRuntime
import CryptoKit
import Foundation
import RoutingCore
import Security
import StateCore
import SysNetCore
import NukeroSchema

/// Encrypted `.nukero-backup` archive (AES-256-GCM over PBKDF2-HMAC-SHA256 >= 600,000 iterations).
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
        guard (minIterations...BackupLimits.maximumIterations).contains(iterations) else {
            throw BackupError.invalidArchive("KDF iterations (\(iterations)) outside supported range")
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

    /// Encrypts `payload` JSON into a `.nukero-backup` JSON string.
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
        let archive = String(decoding: data, as: UTF8.self)
        guard BackupLimits.accepts(archive, password: password) else {
            throw BackupError.invalidArchive("archive exceeds restore limits")
        }
        return archive
    }

    /// Decrypts and authenticates a `.nukero-backup` JSON string.
    public static func open(archiveString: String, password: String) throws -> JSONValue {
        guard BackupLimits.accepts(archiveString, password: password),
              let parsed = try? JSONValue.parse(string: archiveString),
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
              let iterations = UInt32(exactly: rawIter),
              (minIterations...BackupLimits.maximumIterations).contains(iterations),
              let saltB64 = env["salt"]?.stringValue,
              let salt = Data(base64Encoded: saltB64),
              (16...64).contains(salt.count),
              let sealedB64 = env["sealed"]?.stringValue,
              let combined = Data(base64Encoded: sealedB64), combined.count >= 28 else {
            throw BackupError.invalidArchive("missing or malformed KDF/cipher fields")
        }

        let key = try deriveKey(password: password, salt: salt, iterations: iterations)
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

    /// Implements `nukero backup export --stdin` (`{"password": "...", "ruleProfiles": [...]}`).
    public static func exportBackup(
        rawInput: String,
        paths: NukeroPaths = .system
    ) -> ServerCommands.CommandOutput {
        guard let req = try? JSONValue.parse(string: rawInput),
              let reqObj = req.objectValue,
              let password = reqObj["password"]?.stringValue else {
            return .error("Expected JSON object with 'password' field")
        }

        guard rawInput.utf8.count <= BackupLimits.exportRequest else { return .error("Export request too large") }
        let store: [String: JSONValue], rules: JSONValue
        do {
            (store, rules) = try StateLock.withLock(paths: paths) {
                let snapshot = try ServerStore.load(paths: paths)
                let data = try ServerStore.existingData(paths.rulesFilePath)
                let value = try data.map { try JSONValue.parse(data: $0) } ?? DomainRules.defaultRulesJSON()
                guard value["apps"] != nil, value["domains"] != nil else {
                    throw BackupError.invalidArchive("invalid rules")
                }
                return (snapshot, value)
            }
        } catch { return .error("Cannot export server store or rules") }
        guard (store["servers"]?.arrayValue?.count ?? 0) <= BackupLimits.servers else {
            return .error("Too many servers to restore")
        }
        var payloadObj: [String: JSONValue] = [
            "createdAt": .int(Int64(Date().timeIntervalSince1970)),
            "appVersion": .string(NukeroVersion.current),
            "serverStore": .object(store),
            "rules": rules,
        ]
        if let profiles = reqObj["ruleProfiles"] {
            payloadObj["ruleProfiles"] = profiles
        }

        do {
            let archive = try seal(payload: .object(payloadObj), password: password)
            let response = JSONValue.object(["status": .string("ok"), "archive": .string(archive)])
            guard try response.encodeData().count + 1 <= BackupLimits.response else {
                return .error("Export response too large")
            }
            return .ok(response)
        } catch {
            return .error("\(error)")
        }
    }

    /// Upper bound on servers accepted from a backup (subscriptions are capped at 200 each).
    public static let maxRestoredServers = BackupLimits.servers

    /// Resolves nothing: restore validation must never touch the network.
    struct OfflineProber: BypassProbing {
        func resolveHostIPv4(_ host: String) -> [String] { [] }
        func physicalDefaultInterface() -> String? { nil }
    }

    /// Hand out ascending indices. Once an error arrives all smaller indices
    /// are already in flight or complete. Wait for those before reporting it.
    static func validateInOrder(count: Int, validate: (Int) throws -> Void) throws {
        let lock = NSLock()
        var next = 0
        var failure: (index: Int, error: Error)?
        DispatchQueue.concurrentPerform(iterations: min(count, 8)) { _ in
            while true {
                lock.lock()
                guard next < count, failure == nil else {
                    lock.unlock()
                    return
                }
                let index = next
                next += 1
                lock.unlock()
                do {
                    try validate(index)
                } catch {
                    lock.lock()
                    if index < (failure?.index ?? count) { failure = (index, error) }
                    lock.unlock()
                    return
                }
            }
        }
        if let failure { throw failure.error }
    }

    /// Validates a restored `servers.json` with the same parsers and validators as `server import`:
    /// Xray profiles go through `ServerProfileBuilder.parseXrayServerJSON` (protocol whitelist, single proxy
    /// outbound, ports, VLESS encryption, proxy host policy) plus `xray run -test`; AmneziaWG profiles through
    /// `ServerImport.validationDaemonConfig` plus `nukero-awg check`. References (relay, active, preferred,
    /// subscription) must resolve inside the store.
    public static func validateRestoredStore(
        _ storeObj: [String: JSONValue],
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) throws {
        guard let records = storeObj["servers"]?.arrayValue,
              storeObj["subscriptions"] == nil || storeObj["subscriptions"]?.arrayValue != nil else {
            throw BackupError.invalidServerInBackup("invalid server or subscription list")
        }
        let servers = try records.map { item -> [String: JSONValue] in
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

        func validateSingleServer(_ srv: [String: JSONValue]) throws {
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

        if runner.allowsConcurrentCommands && servers.count > 1 {
            try validateInOrder(count: servers.count) { try validateSingleServer(servers[$0]) }
        } else {
            for srv in servers { try validateSingleServer(srv) }
        }

        for key in ["activeId", "preferredId"] {
            if let ref = storeObj[key]?.stringValue, !ref.isEmpty, byId[ref] == nil {
                throw BackupError.invalidServerInBackup("\(key) '\(ref)' does not match any server")
            }
        }
    }

    /// Implements `nukero backup restore --stdin` (`{"password": "...", "archive": "..."}`).
    /// Validates every server and the rules OUTSIDE `StateLock` (validators spawn `xray`/`nukero-awg`), then under
    /// `StateLock` writes `servers.json`, applies the rules (`sing-box` config + check + kickstart) and re-activates
    /// the active server (Xray/AWG config, PF `nukero/egress`, `active_server.json`). Any failure restores the
    /// previous `servers.json` / `rules.json` and re-applies them.
    public static func restoreBackup(
        rawInput: String,
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil
    ) -> ServerCommands.CommandOutput {
        guard let req = try? JSONValue.parse(string: rawInput),
              let reqObj = req.objectValue,
              let password = reqObj["password"]?.stringValue,
              let archive = reqObj["archive"]?.stringValue else {
            return .error("Expected JSON object with 'password' and 'archive' fields")
        }

        guard rawInput.utf8.count <= BackupLimits.restoreRequest else { return .error("Restore request too large") }
        let payload: JSONValue
        do {
            payload = try open(archiveString: archive, password: password)
        } catch {
            return .error("\(error)")
        }

        guard let payloadObj = payload.objectValue,
              var storeObj = payloadObj["serverStore"]?.objectValue else {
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

        // An imported subscription is a new instance even when the archive reuses its ID.
        if let subscriptions = storeObj["subscriptions"]?.arrayValue {
            storeObj["subscriptions"] = .array(subscriptions.map { entry in
                var obj = entry.objectValue ?? [:]
                obj["instanceId"] = .string(UUID().uuidString)
                return .object(obj)
            })
        }
        storeObj.removeValue(forKey: "pendingConfigRevision")
        storeObj.removeValue(forKey: "appliedConfigRevision")
        let serverCount = (storeObj["servers"]?.arrayValue ?? []).count
        let subscriptionCount = (storeObj["subscriptions"]?.arrayValue ?? []).count
        let resolvedProber = prober ?? BypassProbeClient(paths: paths, runner: runner)

        do {
            return try StateLock.withLock(paths: paths) {
                let fm = FileManager.default
                var recovering = false
                let previous: [String: JSONValue]
                do {
                    previous = try ServerStore.load(paths: paths)
                } catch {
                    // A read failure must never authorize replacing an inaccessible file.
                    guard reqObj["recoverDamagedStore"] == .bool(true),
                          DesiredState.read(paths: paths) == .off,
                          try ServerStore.existingData(paths.serversFilePath) != nil else {
                        return .error("Cannot read servers.json. For explicit recovery turn VPN off and restore a verified archive with recoverDamagedStore=true.")
                    }
                    recovering = true
                    previous = [:]
                }
                let active = previous["activeId"]?.stringValue ?? ""
                let snapshot = try RestoreSnapshot(paths: paths)
                var retainSnapshot = recovering
                defer { if !retainSnapshot { try? fm.removeItem(at: snapshot.directory) } }
                let wasOnline = DesiredState.read(paths: paths) == .on
                    && !PauseStateStore.isCaptivePauseActive(paths: paths)
                    && DaemonStatusReader.getSingboxProcessStatus(runner: runner).running
                if wasOnline && (storeObj["activeId"]?.stringValue ?? "").isEmpty {
                    return .error("Turn off VPN before restoring an archive without an active server")
                }
                var changedRules = false
                var runtimeFailures: [String] = []
                do {
                    try ServerStore.save(storeObj, paths: paths)
                    if try ServerStore.existingData(paths.needsReconnectPath) != nil {
                        try fm.removeItem(atPath: paths.needsReconnectPath)
                    }
                    if let rulesVal {
                        changedRules = true
                        try SingBoxBuilder.applyRulesLocked(rulesVal, paths: paths, runner: runner, prober: resolvedProber)
                    }
                    if let id = storeObj["activeId"]?.stringValue, !id.isEmpty {
                        let res = ServerActivator.activate(serverId: id, paths: paths, runner: runner, prober: resolvedProber)
                        if !res.ok {
                            if case .recovering(let steps) = res.rollback { runtimeFailures = steps }
                            throw ServerCoreError.message(res.message)
                        }
                    }
                } catch {
                    var failed = snapshot.rollback() + runtimeFailures
                    if wasOnline && changedRules {
                        if !active.isEmpty && failed.isEmpty {
                            let restored = ServerActivator.activate(serverId: active, paths: paths, runner: runner, prober: resolvedProber)
                            let tunnel = DaemonStatusReader.getUtunStatus(runner: runner)
                            if !restored.ok || !DaemonStatusReader.getSingboxProcessStatus(runner: runner).running
                                || !tunnel.active || tunnel.interface != "utun99" || tunnel.ip != "172.19.0.1" {
                                failed.append("active connection")
                            }
                            failed += snapshot.rollback()
                        } else { failed.append("active connection") }
                    }
                    if !failed.isEmpty {
                        retainSnapshot = true
                        let sections = Set(failed).sorted().joined(separator: ", ")
                        return .error("Restore failed. Rollback incomplete: \(sections). Recovery files: \(snapshot.directory.lastPathComponent). GUI profiles unchanged.")
                    }
                    return .error("Restore failed and was rolled back. Servers, subscriptions, rules and GUI profiles unchanged.")
                }

                var out: [String: JSONValue] = [
                    "status": .string("ok"),
                    "serverCount": .int(Int64(serverCount)),
                    "subscriptionCount": .int(Int64(subscriptionCount)),
                    "reactivated": .bool(!(storeObj["activeId"]?.stringValue ?? "").isEmpty),
                ]
                if recovering { out["recoveryDirectory"] = .string(snapshot.directory.lastPathComponent) }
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
