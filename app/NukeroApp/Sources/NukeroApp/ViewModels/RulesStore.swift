import Foundation
import Observation

@MainActor
@Observable
public final class RulesStore {
    public var rules: UserRules = .empty
    public var hasUnappliedChanges: Bool = false
    public var lastAppliedRules: UserRules = .empty
    public var isApplyingRules: Bool = false
    /// True while an app-list change from the Apps tab is being applied.
    public private(set) var isApplyingApps: Bool = false
    private var queuedApps: [AppRule]? = nil

    private let service: NukeroService
    private let onToast: (String, Bool) -> Void
    private let onRefreshStatus: () async -> Void

    public init(
        service: NukeroService = .shared,
        onToast: @escaping (String, Bool) -> Void,
        onRefreshStatus: @escaping () async -> Void
    ) {
        self.service = service
        self.onToast = onToast
        self.onRefreshStatus = onRefreshStatus
    }

    public func loadRules() async {
        do {
            let loadedRules = try await service.fetchRules()
            self.rules = loadedRules
            self.lastAppliedRules = loadedRules
            self.hasUnappliedChanges = false
        } catch {
            onToast(L("Не удалось загрузить правила: %@", "\(error.localizedDescription)"), true)
        }
    }

    public func applyChanges() async {
        guard !isApplyingRules else { return }
        isApplyingRules = true
        defer { isApplyingRules = false }

        let snapshot = rules
        do {
            try await service.applyRules(snapshot)
            self.lastAppliedRules = snapshot
            self.hasUnappliedChanges = (self.rules != snapshot)
            onToast(L("Правила успешно применены в sing-box"), false)
            await onRefreshStatus()
        } catch {
            onToast(L("Ошибка применения правил: %@", "\(error.localizedDescription)"), true)
        }
    }

    public func discardChanges() {
        self.rules = self.lastAppliedRules
        self.hasUnappliedChanges = false
    }

    /// Applies a new app list at once. Only the app part of the rules changes: the applied snapshot
    /// keeps the last applied domains, IP rules, presets and DNS, so domain edits still waiting for
    /// «Применить» on their own tab stay pending. A change made while one is being applied is queued and
    /// only the newest list is sent next. On failure the list returns to what is really applied.
    @discardableResult
    public func commitApps(_ apps: [AppRule]) async -> Bool {
        rules.apps = apps
        if isApplyingApps {
            queuedApps = apps
            return true
        }
        isApplyingApps = true
        defer { isApplyingApps = false }

        var next: [AppRule]? = apps
        var succeeded = true
        while let target = next {
            queuedApps = nil
            var snapshot = lastAppliedRules
            snapshot.apps = target
            do {
                try await service.applyRules(snapshot)
                lastAppliedRules.apps = target
                succeeded = true
            } catch {
                onToast(L("Ошибка применения правил: %@", "\(error.localizedDescription)"), true)
                succeeded = false
            }
            next = queuedApps
            if !succeeded && next == nil {
                rules.apps = lastAppliedRules.apps
            }
        }
        hasUnappliedChanges = rules != lastAppliedRules
        if succeeded { await onRefreshStatus() }
        return succeeded
    }

    public func addApp(name: String, bundlePath: String, action: RuleAction = .proxy) {
        guard !rules.apps.contains(where: { $0.bundlePath == bundlePath }) else {
            onToast(L("Приложение уже добавлено"), true)
            return
        }
        let newRule = AppRule(name: name, bundlePath: bundlePath, action: action, enabled: true)
        rules.apps.append(newRule)
        hasUnappliedChanges = true
    }

    public func removeApp(at indexSet: IndexSet) {
        rules.apps.remove(atOffsets: indexSet)
        hasUnappliedChanges = true
    }

    public func removeApp(id: String) {
        rules.apps.removeAll(where: { $0.id == id })
        hasUnappliedChanges = true
    }

    public func addDomain(input: String, action: RuleAction = .proxy) {
        let cleaned = sanitizeDomain(input)
        guard Self.isValidDomainHost(cleaned) else {
            onToast(L("Некорректный домен для правила: %@", "\(input)"), true)
            return
        }

        if rules.domains.contains(where: { $0.domain.caseInsensitiveCompare(cleaned) == .orderedSame }) {
            onToast(L("Домен %@ уже присутствует в списке", "\(cleaned)"), true)
            return
        }

        let newRule = DomainRule(domain: cleaned, action: action, enabled: true)
        rules.domains.append(newRule)
        hasUnappliedChanges = true
    }

    public func removeDomain(id: String) {
        rules.domains.removeAll(where: { $0.id == id })
        hasUnappliedChanges = true
    }

    public func removeDomain(at indexSet: IndexSet) {
        rules.domains.remove(atOffsets: indexSet)
        hasUnappliedChanges = true
    }

    public func sanitizeDomain(_ input: String) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("https://") { text = String(text.dropFirst(8)) }
        if text.hasPrefix("http://") { text = String(text.dropFirst(7)) }
        if let slashIndex = text.firstIndex(of: "/") { text = String(text[..<slashIndex]) }
        if let colonIndex = text.firstIndex(of: ":") { text = String(text[..<colonIndex]) }
        if text.hasPrefix("www.") { text = String(text.dropFirst(4)) }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated public static func canonicalProcessTarget(from processPath: String) -> (name: String, path: String) {
        let trimmed = processPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("Unknown", "") }

        let components = (trimmed as NSString).pathComponents
        var acc: [String] = []
        for comp in components {
            acc.append(comp)
            if comp.lowercased().hasSuffix(".app") {
                let appBundlePath = NSString.path(withComponents: acc)
                let appName = (comp as NSString).deletingPathExtension
                return (appName.isEmpty ? comp : appName, appBundlePath)
            }
        }

        let binName = (trimmed as NSString).lastPathComponent
        return (binName.isEmpty ? trimmed : binName, trimmed)
    }

    nonisolated private static let ccTldRegistrySecondLevelLabels: Set<String> = [
        "co", "com", "org", "net", "gov", "edu", "ac", "mil"
    ]

    nonisolated private static let explicitCompoundPublicSuffixes: Set<String> = [
        "me.uk", "ltd.uk", "plc.uk",
        "pp.ru", "msk.ru", "spb.ru", "sochi.su",
        "ne.jp", "or.jp", "go.jp",
        "or.kr", "ne.kr",
        "in.ua", "kiev.ua", "kyiv.ua",
        "or.id", "gen.in", "firm.in", "ind.in"
    ]

    nonisolated private static func isValidDnsLabel(_ label: Substring) -> Bool {
        guard !label.isEmpty,
              label.count <= 63,
              !label.hasPrefix("-"),
              !label.hasSuffix("-") else {
            return false
        }
        return true
    }

    nonisolated public static func isValidDomainHost(_ host: String) -> Bool {
        let cleaned = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              cleaned != "—",
              cleaned.contains("."),
              !cleaned.hasSuffix("."),
              !cleaned.contains(".."),
              !cleaned.contains("*"),
              !cleaned.contains("/"),
              !cleaned.contains(":"),
              cleaned.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return false
        }

        // Leading-dot TLD suffix rule (e.g. ".ru", ".by", ".su", ".рф", ".xn--p1ai")
        if cleaned.hasPrefix(".") {
            let tld = cleaned.dropFirst()
            guard !tld.contains("."),
                  tld.count >= 2,
                  isValidDnsLabel(tld),
                  !tld.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return false
            }
            return true
        }

        var sin = in_addr()
        var sin6 = in6_addr()
        if inet_pton(AF_INET, cleaned, &sin) == 1 || inet_pton(AF_INET6, cleaned, &sin6) == 1 {
            return false
        }
        let labels = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard isValidDnsLabel(label) else {
                return false
            }
        }
        if let tld = labels.last, tld.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return false
        }
        return true
    }

    nonisolated public static func rootDomain(from host: String) -> String? {
        let cleaned = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.hasPrefix("."), isValidDomainHost(cleaned) else { return nil }
        let parts = cleaned.split(separator: ".").map(String.init)
        guard parts.count >= 3 else { return nil }

        let lastTwo = parts.suffix(2).joined(separator: ".")
        let tld = parts[parts.count - 1]
        let sld = parts[parts.count - 2]
        let isCompoundSuffix = explicitCompoundPublicSuffixes.contains(lastTwo)
            || (tld.count == 2 && ccTldRegistrySecondLevelLabels.contains(sld))

        let registrableLabelCount = isCompoundSuffix ? 3 : 2
        guard parts.count > registrableLabelCount else { return nil }
        return parts.suffix(registrableLabelCount).joined(separator: ".")
    }

    public func upsertDomainRule(domain input: String, action: RuleAction, applyImmediately: Bool = true) async {
        let cleaned = sanitizeDomain(input)
        guard Self.isValidDomainHost(cleaned) else {
            onToast(L("Некорректный домен для правила: %@", "\(input)"), true)
            return
        }

        if let idx = rules.domains.firstIndex(where: { $0.domain.caseInsensitiveCompare(cleaned) == .orderedSame }) {
            rules.domains[idx].action = action
            rules.domains[idx].enabled = true
        } else {
            rules.domains.append(DomainRule(domain: cleaned, action: action, enabled: true))
        }
        hasUnappliedChanges = true

        if applyImmediately {
            await applyChanges()
        }
    }

    public func upsertAppRule(processPath: String, action: RuleAction, applyImmediately: Bool = true) async {
        let target = Self.canonicalProcessTarget(from: processPath)
        guard !target.path.isEmpty else {
            onToast(L("Путь процесса не определён"), true)
            return
        }

        if let idx = rules.apps.firstIndex(where: { $0.bundlePath == target.path }) {
            rules.apps[idx].action = action
            rules.apps[idx].enabled = true
        } else {
            rules.apps.append(AppRule(name: target.name, bundlePath: target.path, action: action, enabled: true))
        }
        hasUnappliedChanges = true

        if applyImmediately {
            await applyChanges()
        }
    }
}
