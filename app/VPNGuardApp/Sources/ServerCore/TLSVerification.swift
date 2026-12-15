import Foundation
import VPNGuardSchema

/// Certificate verification of Xray TLS outbounds under Xray 26.11.9 (see `TLSPinning`).
///
/// One normalization, three layers: share-link/JSON import (strict: a bad pin is an import
/// error), `ServerStore.load` (stored profiles from older versions) and `normalizeDaemonConfig`
/// (every daemon write and `install.sh`). `allowInsecure: true` never reaches Xray, which would
/// refuse to start and leave the fail-closed tunnel without traffic.
public enum TLSVerification {
    /// Profile flag: the certificate is pinned (`pinnedPeerCertSha256`).
    public static let pinnedKey = "tlsPinned"
    /// Profile flag: the source asked to skip verification without a pin; it is verified anyway.
    public static let insecureIgnoredKey = "tlsInsecureIgnored"
    /// Legacy profile/tlsSettings key (Xray 26: removed).
    public static let legacyInsecureKey = "allowInsecure"
    static let pinKey = "pinnedPeerCertSha256"
    static let nameKey = "verifyPeerCertByName"

    public struct Outcome: Equatable, Sendable {
        public var insecureRequested = false
        public var pinned = false
        public var changed = false
        /// Verification is on although the source asked for it off: a self-signed server will
        /// fail its handshake until a pin is supplied.
        public var insecureIgnored: Bool { insecureRequested && !pinned }

        public init(insecureRequested: Bool = false, pinned: Bool = false, changed: Bool = false) {
            self.insecureRequested = insecureRequested
            self.pinned = pinned
            self.changed = changed
        }

        mutating func merge(_ other: Outcome) {
            insecureRequested = insecureRequested || other.insecureRequested
            pinned = pinned || other.pinned
            changed = changed || other.changed
        }
    }

    /// `true` / `1` / `"yes"` in any of the shapes providers emit.
    public static func isTruthy(_ raw: JSONValue?) -> Bool {
        switch raw {
        case .bool(let b)?: return b
        case .int(let i)?: return i != 0
        case .string(let s)?: return TLSPinning.isTruthy(s)
        default: return false
        }
    }

    /// TLS entries from share-link parameters (`pcs`/`pinSHA256`, `vcn`) plus whether the link
    /// asked to skip verification. Never emits `allowInsecure`.
    public static func linkSettings(getParam: (String, String) -> String) throws -> (settings: [String: JSONValue], insecureRequested: Bool) {
        var settings: [String: JSONValue] = [:]
        if let rawPin = TLSPinning.pinParams.map({ getParam($0, "") }).first(where: { !$0.isEmpty }) {
            settings[pinKey] = .string(try TLSPinning.normalizePins(rawPin))
        }
        if let rawName = TLSPinning.nameParams.map({ getParam($0, "") }).first(where: { !$0.isEmpty }) {
            settings[nameKey] = .string(try TLSPinning.normalizeNames(rawName))
        }
        let insecure = TLSPinning.insecureParams.contains { TLSPinning.isTruthy(getParam($0, "")) }
        return (settings, insecure)
    }

    /// Normalizes one `tlsSettings`: drops a truthy `allowInsecure` (a falsy one is valid and
    /// left alone) and canonicalizes pin/name. `strict` throws on an invalid pin or name; the
    /// lenient form (stored and daemon configs) leaves them to `xray run -test`.
    public static func normalize(tlsSettings tls: inout [String: JSONValue], strict: Bool) throws -> Outcome {
        var outcome = Outcome()
        if let raw = tls[legacyInsecureKey], isTruthy(raw) {
            tls.removeValue(forKey: legacyInsecureKey)
            outcome.insecureRequested = true
            outcome.changed = true
        }
        if let raw = tls[pinKey] {
            if let str = raw.stringValue, let pins = try? TLSPinning.normalizePins(str) {
                if pins != str { tls[pinKey] = .string(pins); outcome.changed = true }
                outcome.pinned = true
            } else if strict {
                throw ServerCoreError.message("\(TLSPinning.PinError.invalidPin)")
            }
        }
        if let raw = tls[nameKey] {
            if let str = raw.stringValue, let names = try? TLSPinning.normalizeNames(str) {
                if names != str { tls[nameKey] = .string(names); outcome.changed = true }
            } else if strict {
                throw ServerCoreError.message("\(TLSPinning.PinError.invalidName)")
            }
        }
        return outcome
    }

    /// Every outbound's `streamSettings.tlsSettings` in an Xray config.
    @discardableResult
    public static func normalize(config: inout [String: JSONValue], strict: Bool) throws -> Outcome {
        guard var outbounds = config["outbounds"]?.arrayValue else { return Outcome() }
        var total = Outcome()
        for i in outbounds.indices {
            guard var out = outbounds[i].objectValue,
                  var stream = out["streamSettings"]?.objectValue,
                  var tls = stream["tlsSettings"]?.objectValue else { continue }
            let o = try normalize(tlsSettings: &tls, strict: strict)
            total.merge(o)
            if o.changed {
                stream["tlsSettings"] = .object(tls)
                out["streamSettings"] = .object(stream)
                outbounds[i] = .object(out)
            }
        }
        if total.changed { config["outbounds"] = .array(outbounds) }
        return total
    }

    /// Writes the profile flags from an outcome and drops the legacy profile-level key.
    public static func applyFlags(_ outcome: Outcome, to profile: inout [String: JSONValue]) {
        profile.removeValue(forKey: legacyInsecureKey)
        profile[pinnedKey] = .bool(outcome.pinned)
        profile[insecureIgnoredKey] = .bool(outcome.insecureIgnored)
    }

    /// Migrates a stored profile (lenient). The "ignored" flag is sticky: once the request to
    /// skip verification is stripped from the config, the profile-level flag is its only record.
    /// Returns true when the profile changed.
    public static func migrate(profile: inout [String: JSONValue]) -> Bool {
        guard var cfg = profile["xrayConfig"]?.objectValue else { return false }
        let before = profile
        var outcome = (try? normalize(config: &cfg, strict: false)) ?? Outcome()
        if isTruthy(profile[legacyInsecureKey]) || profile[insecureIgnoredKey]?.boolValue == true {
            outcome.insecureRequested = true
        }
        if outcome.changed { profile["xrayConfig"] = .object(cfg) }
        applyFlags(outcome, to: &profile)
        return profile != before
    }

    /// `(pinned, insecureIgnored)` for display.
    public static func flags(of profile: [String: JSONValue]) -> (pinned: Bool, insecureIgnored: Bool) {
        (profile[pinnedKey]?.boolValue == true, profile[insecureIgnoredKey]?.boolValue == true)
    }

    public static let insecureIgnoredWarning =
        "The link asked to skip TLS certificate verification (allowInsecure/insecure). Xray 26 no longer supports that, so the certificate is verified: a server with a self-signed certificate will not connect until its pin is added (pcs=<SHA-256>)."
}
