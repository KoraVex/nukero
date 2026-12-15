import BypassProbeCore
import CommonCrypto
import CoreRuntime
import CryptoKit
import Foundation
import RoutingCore
import Security
import StateCore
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

    /// Implements `vpnguard backup restore --stdin` (`{"password": "...", "archive": "..."}`).
    /// Runs under `StateLock`, validates every server and rule set, writes atomically, and re-applies.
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

        let servers = (storeObj["servers"]?.arrayValue ?? []).compactMap(\.objectValue)
        for srv in servers {
            let name = srv["name"]?.stringValue ?? "Unnamed"
            let engine = UpstreamEngineRegistry.engineForServer(.object(srv))
            if engine == .amneziaWG {
                guard let awg = srv["awgConfig"]?.objectValue,
                      (try? AWGConfig.endpoint(of: awg)) != nil else {
                    return .error("\(BackupError.invalidServerInBackup("Invalid AmneziaWG config on '\(name)'"))")
                }
            } else {
                guard let xc = srv["xrayConfig"]?.objectValue,
                      let outbounds = xc["outbounds"]?.arrayValue, !outbounds.isEmpty else {
                    return .error("\(BackupError.invalidServerInBackup("Missing xrayConfig on '\(name)'"))")
                }
                for ob in outbounds {
                    let proto = (ob["protocol"]?.stringValue ?? "").lowercased()
                    if proto == "freedom" || proto == "direct" {
                        return .error("\(BackupError.invalidServerInBackup("Forbidden outbound '\(proto)' on '\(name)'"))")
                    }
                }
            }
        }

        let rulesVal = payloadObj["rules"]
        if let rulesVal {
            do {
                _ = try SingBoxBuilder.buildConfig(rules: rulesVal, relayIPs: [], apiSecret: "validate", paths: paths)
            } catch {
                return .error("Backup contains invalid rules: \(error)")
            }
        }

        do {
            return try StateLock.withLock(paths: paths) {
                try ServerStore.save(storeObj, paths: paths)
                if let rulesVal {
                    let encoded = try rulesVal.encodeData(pretty: true, sortedKeys: true)
                    try AtomicFile.write(encoded, to: paths.rulesFilePath, mode: 0o644)
                }
                var out: [String: JSONValue] = [
                    "status": .string("ok"),
                    "serverCount": .int(Int64(servers.count)),
                    "subscriptionCount": .int(Int64((storeObj["subscriptions"]?.arrayValue ?? []).count)),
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
