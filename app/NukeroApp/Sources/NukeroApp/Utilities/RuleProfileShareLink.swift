import Compression
import Foundation
import NukeroSchema

/// `nukero://rules?v=1&p=<payload>` — a rule profile passed as a link or a QR code.
///
/// The payload is a compact JSON (`Payload`: rule lists as `[value, action]` pairs without rule ids,
/// which are random and would not compress), raw-DEFLATE compressed and base64url encoded without
/// padding. Ids are created anew on import. A link only ever *proposes* a profile: the import sheet shows how it
/// differs from the current rules and nothing is saved or applied without the user's click
/// (`RuleProfileImportSheet`); applying still goes through the backend's `rules apply` validation.
///
/// Privacy: app rules are shared only for apps under `/Applications` and `/System/Applications`.
/// Anything else (`~/Applications/…`, a path in a user folder) would carry the user name and is
/// dropped on export and refused on import.
enum RuleProfileShareLink {
    static let version = 1
    /// Same bound as other deep links (`DeepLinkParser.maxBytes`).
    static let maxLinkBytes = DeepLinkParser.maxBytes
    /// Decompressed JSON is bounded like an imported profile file.
    static let maxJSONBytes = RuleProfilesStore.maxImportBytes
    /// Upper bound per list, so a hostile link cannot produce a profile nobody can review.
    static let maxEntriesPerList = 5000
    static let maxNameLength = 64
    static let shareableAppRoots = ["/Applications/", "/System/Applications/"]

    struct Encoded: Equatable {
        let link: String
        /// App rules left out because their path is outside `shareableAppRoots`.
        let omittedApps: Int
    }

    struct Decoded: Equatable {
        let name: String
        let rules: UserRules
        /// App rules in the link that were refused (path outside `shareableAppRoots`).
        let refusedApps: Int
    }

    enum ShareError: Error, Equatable, LocalizedError {
        case notARulesLink
        case unsupportedVersion
        case tooLarge
        case corrupted
        case tooManyEntries

        var errorDescription: String? {
            switch self {
            case .notARulesLink: return L("Это не ссылка на профиль правил Nukero (nukero://rules…)")
            case .unsupportedVersion: return L("Ссылка создана более новой версией Nukero: обновите приложение")
            case .tooLarge: return L("Профиль по ссылке слишком большой")
            case .corrupted: return L("Ссылка повреждена: профиль не читается")
            case .tooManyEntries: return L("В профиле по ссылке слишком много правил")
            }
        }
    }

    /// Wire form. Entries are `[value, action]`, `[value, action, "off"]` for a disabled rule;
    /// apps are `[name, bundlePath, action]` (+ `"off"`). Actions are `RuleAction` raw values.
    struct Payload: Codable {
        let n: String
        var d: [[String]] = []
        var i: [[String]] = []
        var a: [[String]] = []
        let p: PresetsConfig
        let dns: DNSConfig

        init(name: String, rules: UserRules) {
            n = name
            d = rules.domains.map { Self.entry([$0.domain], $0.action, $0.enabled) }
            i = rules.ipRules.map { Self.entry([$0.cidr], $0.action, $0.enabled) }
            a = rules.apps.map { Self.entry([$0.name, $0.bundlePath], $0.action, $0.enabled) }
            p = rules.presets
            dns = rules.dns
        }

        private static func entry(_ values: [String], _ action: RuleAction, _ enabled: Bool) -> [String] {
            values + [action.rawValue] + (enabled ? [] : ["off"])
        }

        /// Splits an entry into its `valueCount` values, action and enabled flag; nil when malformed.
        private static func parse(_ raw: [String], valueCount: Int) -> (values: [String], action: RuleAction, enabled: Bool)? {
            guard raw.count == valueCount + 1 || (raw.count == valueCount + 2 && raw.last == "off"),
                  let action = RuleAction(rawValue: raw[valueCount]) else { return nil }
            return (Array(raw.prefix(valueCount)), action, raw.count == valueCount + 1)
        }

        func rules() throws -> UserRules {
            func all<T>(_ list: [[String]], _ count: Int, _ make: ([String], RuleAction, Bool) -> T) throws -> [T] {
                try list.map { raw in
                    guard let e = Self.parse(raw, valueCount: count) else { throw ShareError.corrupted }
                    return make(e.values, e.action, e.enabled)
                }
            }
            return UserRules(
                apps: try all(a, 2) { AppRule(name: $0[0], bundlePath: $0[1], action: $1, enabled: $2) },
                domains: try all(d, 1) { DomainRule(domain: $0[0], action: $1, enabled: $2) },
                ipRules: try all(i, 1) { IPRule(cidr: $0[0], action: $1, enabled: $2) },
                presets: p,
                dns: dns
            )
        }
    }

    static func isShareableApp(_ rule: AppRule) -> Bool {
        let path = rule.bundlePath
        guard !path.contains("/../"), !path.contains("/./") else { return false }
        return shareableAppRoots.contains { path.hasPrefix($0) }
    }

    // MARK: - Encode

    static func encode(name: String, rules: UserRules) throws -> Encoded {
        var shared = rules
        shared.apps = rules.apps.filter(isShareableApp)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = try encoder.encode(Payload(name: cleanName(name), rules: shared))
        guard json.count <= maxJSONBytes, let compressed = deflate(json) else { throw ShareError.tooLarge }
        let link = "nukero://rules?v=\(version)&p=\(base64URL(compressed))"
        guard link.utf8.count <= maxLinkBytes else { throw ShareError.tooLarge }
        return Encoded(link: link, omittedApps: rules.apps.count - shared.apps.count)
    }

    // MARK: - Decode

    static func isRulesLink(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("nukero://rules")
    }

    static func decode(_ text: String) throws -> Decoded {
        let trimmed = DeepLinkParser.stripBidi(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard trimmed.utf8.count <= maxLinkBytes else { throw ShareError.tooLarge }
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "nukero",
              comps.host?.lowercased() == "rules" else {
            throw ShareError.notARulesLink
        }
        let items = comps.queryItems ?? []
        guard let v = items.first(where: { $0.name == "v" })?.value, let ver = Int(v) else { throw ShareError.corrupted }
        guard ver == version else { throw ShareError.unsupportedVersion }
        guard let p = items.first(where: { $0.name == "p" })?.value,
              let compressed = fromBase64URL(p),
              let json = inflate(compressed, limit: maxJSONBytes) else {
            throw ShareError.corrupted
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: json) else { throw ShareError.corrupted }
        guard payload.a.count <= maxEntriesPerList,
              payload.d.count <= maxEntriesPerList,
              payload.i.count <= maxEntriesPerList else {
            throw ShareError.tooManyEntries
        }
        var rules = try payload.rules()
        let allApps = rules.apps.count
        rules.apps = rules.apps.filter(isShareableApp)
        return Decoded(name: cleanName(payload.n), rules: rules, refusedApps: allApps - rules.apps.count)
    }

    /// Bidi controls and other control characters removed, whitespace trimmed, at most 64 characters.
    static func cleanName(_ raw: String) -> String {
        let scalars = DeepLinkParser.stripBidi(raw).unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(maxNameLength))
    }

    // MARK: - Compression (raw DEFLATE, bounded output)

    static func deflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let capacity = data.count + 1024
        var out = Data(count: capacity)
        let written = out.withUnsafeMutableBytes { dst -> Int in
            data.withUnsafeBytes { src -> Int in
                compression_encode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    src.bindMemory(to: UInt8.self).baseAddress!, data.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written > 0 else { return nil }
        return out.prefix(written)
    }

    /// Inflates into a buffer one byte larger than `limit`: filling it means the payload is over
    /// the limit (a decompression bomb is cut off there instead of being expanded).
    static func inflate(_ data: Data, limit: Int) -> Data? {
        guard !data.isEmpty else { return nil }
        let capacity = limit + 1
        var out = Data(count: capacity)
        let written = out.withUnsafeMutableBytes { dst -> Int in
            data.withUnsafeBytes { src -> Int in
                compression_decode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    src.bindMemory(to: UInt8.self).baseAddress!, data.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written > 0, written <= limit else { return nil }
        return out.prefix(written)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func fromBase64URL(_ text: String) -> Data? {
        guard text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        var b64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem == 1 { return nil }
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        return Data(base64Encoded: b64)
    }
}

/// How a proposed profile differs from the current rules, for the import sheet.
struct RulesDiff: Equatable {
    var addedDomains: [String] = []
    var removedDomains: [String] = []
    /// Same domain, different action: `example.com: VPN → напрямую`.
    var changedDomains: [String] = []
    var addedIPs: [String] = []
    var removedIPs: [String] = []
    var changedIPs: [String] = []
    var addedApps: [String] = []
    var removedApps: [String] = []
    var changedApps: [String] = []
    var changedPresets: [String] = []
    var dnsChanged: Bool = false

    var isEmpty: Bool { self == RulesDiff() }

    static func between(current: UserRules, proposed: UserRules) -> RulesDiff {
        var diff = RulesDiff()
        func compare<T>(_ old: [T], _ new: [T], key: (T) -> String, action: (T) -> RuleAction,
                        added: inout [String], removed: inout [String], changed: inout [String]) {
            var oldMap: [String: RuleAction] = [:]
            for item in old { oldMap[key(item).lowercased()] = action(item) }
            var newMap: [String: RuleAction] = [:]
            for item in new { newMap[key(item).lowercased()] = action(item) }
            for item in new {
                let k = key(item).lowercased()
                if let was = oldMap[k] {
                    if was != action(item) { changed.append("\(key(item)): \(actionTitle(was)) → \(actionTitle(action(item)))") }
                } else {
                    added.append("\(key(item)) — \(actionTitle(action(item)))")
                }
            }
            for item in old where newMap[key(item).lowercased()] == nil {
                removed.append(key(item))
            }
        }
        let enabledDomains = { (rules: UserRules) in rules.domains.filter(\.enabled) }
        let enabledIPs = { (rules: UserRules) in rules.ipRules.filter(\.enabled) }
        let enabledApps = { (rules: UserRules) in rules.apps.filter(\.enabled) }
        compare(enabledDomains(current), enabledDomains(proposed), key: \.domain, action: \.action,
                added: &diff.addedDomains, removed: &diff.removedDomains, changed: &diff.changedDomains)
        compare(enabledIPs(current), enabledIPs(proposed), key: \.cidr, action: \.action,
                added: &diff.addedIPs, removed: &diff.removedIPs, changed: &diff.changedIPs)
        compare(enabledApps(current), enabledApps(proposed), key: \.name, action: \.action,
                added: &diff.addedApps, removed: &diff.removedApps, changed: &diff.changedApps)

        let a = current.presets, b = proposed.presets
        let presetPairs: [(String, Bool, Bool)] = [
            (L("Сервисы ИИ через VPN"), a.aiServicesProxy, b.aiServicesProxy),
            (L("Российские сайты напрямую"), a.ruDirect, b.ruDirect),
            (L("Блокировка QUIC"), a.blockQuic, b.blockQuic),
            (L("UDP через VPN"), a.udpProxy, b.udpProxy),
            (L("Блокировка рекламы"), a.blockAds, b.blockAds),
        ]
        let on = L("вкл.")
        let off = L("выкл.")
        for (title, was, now) in presetPairs where was != now {
            diff.changedPresets.append("\(title): \(now ? on : off)")
        }
        diff.dnsChanged = current.dns != proposed.dns
        return diff
    }

    static func actionTitle(_ action: RuleAction) -> String {
        switch action {
        case .proxy: return L("через VPN")
        case .direct: return L("напрямую")
        case .block: return L("блокировать")
        }
    }
}
