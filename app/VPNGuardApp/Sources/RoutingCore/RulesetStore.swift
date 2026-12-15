import Foundation
import VPNGuardSchema

/// Locates and validates bundled binary `.srs` rule-sets installed under `/usr/local/share/vpnguard/rulesets/` (ADR 0007).
///
/// Online fetching is intentionally unsupported: rule-sets ship exclusively inside the Ed25519-signed
/// VPNGuard release bundle and are referenced strictly via `type: "local"`, `format: "binary"`.
public enum RulesetStore {
    public static let geositeRuTag = "geosite-ru"
    public static let geoipRuTag = "geoip-ru"
    public static let geositeAdsTag = "geosite-category-ads-all"

    public static let geositeRuFile = "geosite-ru.srs"
    public static let geoipRuFile = "geoip-ru.srs"
    public static let geositeAdsFile = "geosite-category-ads-all.srs"

    public struct AvailableRuleset: Equatable, Sendable {
        public let tag: String
        public let path: String

        public init(tag: String, path: String) {
            self.tag = tag
            self.path = path
        }
    }

    /// Returns the validated local `.srs` path if it exists as a regular non-empty file strictly inside `paths.rulesetsDir`.
    public static func localRulesetPath(fileName: String, paths: VPNGuardPaths = .system) -> String? {
        guard !fileName.contains("/"), !fileName.contains(".."), fileName.hasSuffix(".srs") else {
            return nil
        }
        let fullPath = (paths.rulesetsDir as NSString).appendingPathComponent(fileName)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fullPath, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        guard isTrustedOwnership(path: fullPath), isTrustedOwnership(path: paths.rulesetsDir) else {
            return nil
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fullPath),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > 0 {
            return fullPath
        }
        return nil
    }

    /// Root's sing-box reads these files: accept only entries owned by root (or by the current user in tests,
    /// where the process itself owns the temp tree) that no group/other can write. `lstat` refuses symlinks.
    static func isTrustedOwnership(path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        if (st.st_mode & S_IFMT) == S_IFLNK { return false }
        guard st.st_uid == 0 || st.st_uid == geteuid() else { return false }
        return (st.st_mode & (S_IWGRP | S_IWOTH)) == 0
    }

    public static func availableRuRulesets(paths: VPNGuardPaths = .system) -> (geosite: AvailableRuleset?, geoip: AvailableRuleset?) {
        let gs = localRulesetPath(fileName: geositeRuFile, paths: paths).map { AvailableRuleset(tag: geositeRuTag, path: $0) }
        let gi = localRulesetPath(fileName: geoipRuFile, paths: paths).map { AvailableRuleset(tag: geoipRuTag, path: $0) }
        return (gs, gi)
    }

    public static func availableAdsRuleset(paths: VPNGuardPaths = .system) -> AvailableRuleset? {
        localRulesetPath(fileName: geositeAdsFile, paths: paths).map { AvailableRuleset(tag: geositeAdsTag, path: $0) }
    }
}
