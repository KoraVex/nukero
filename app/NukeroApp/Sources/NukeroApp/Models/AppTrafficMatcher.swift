import Foundation
import NukeroSchema

/// Connects the session ledger (tunnel bytes keyed by the process name sing-box reports) with the
/// owner's app rules, which know an app by its name and bundle path. Names are compared without
/// case, and a ledger name like "Safari / WebKit" matches on its first part.
public enum AppTrafficMatcher {
    /// Tunnel bytes this session for one rule, or nil when the ledger has never seen the app.
    public static func bytes(for rule: AppRule, in byApp: [String: Int64]) -> Int64? {
        let names = candidateNames(for: rule)
        var total: Int64 = 0
        var seen = false
        for (key, value) in byApp where names.contains(normalized(key)) {
            total += value
            seen = true
        }
        return seen ? total : nil
    }

    /// Apps with no rule that moved at least `minBytes` through the tunnel, biggest first.
    public static func suggestions(
        rules: [AppRule],
        byApp: [String: Int64],
        minBytes: Int64,
        limit: Int
    ) -> [(name: String, bytes: Int64)] {
        // Typed steps keep the chain cheap to type-check (it took ~2.3 s as one expression).
        typealias Suggestion = (name: String, bytes: Int64)
        let covered: Set<String> = Set(rules.flatMap(candidateNames(for:)))
        let unruled: [Suggestion] = byApp.compactMap { (key: String, value: Int64) -> Suggestion? in
            guard value >= minBytes, !covered.contains(normalized(key)) else { return nil }
            return (name: displayName(key), bytes: value)
        }
        let ranked: [Suggestion] = unruled.sorted { (l: Suggestion, r: Suggestion) -> Bool in
            l.bytes != r.bytes ? l.bytes > r.bytes : l.name < r.name
        }
        return Array(ranked.prefix(limit))
    }

    /// "Safari / WebKit" → "Safari": the part a person would search for in the app picker.
    public static func displayName(_ ledgerName: String) -> String {
        let first = ledgerName.components(separatedBy: " / ").first ?? ledgerName
        return first.trimmingCharacters(in: .whitespaces)
    }

    private static func candidateNames(for rule: AppRule) -> Set<String> {
        var names: Set<String> = [normalized(rule.name)]
        let file = (rule.bundlePath as NSString).lastPathComponent
        let base = (file as NSString).deletingPathExtension
        if !base.isEmpty { names.insert(normalized(base)) }
        return names
    }

    private static func normalized(_ name: String) -> String {
        displayName(name).lowercased()
    }
}
