import Foundation
import NukeroSchema

/// Direct (non-tunnel) exceptions of the current rule set, shown in the overview so "protected"
/// never hides that some traffic is deliberately routed around the VPN.
public enum DirectExceptions {
    public struct Summary: Equatable {
        /// Enabled app, domain and CIDR rules whose action is `direct`.
        public let customCount: Int
        /// The "Russian services directly" preset (`.ru`, banks, rule-sets) is on.
        public let ruPreset: Bool

        public var text: String {
            switch (customCount, ruPreset) {
            case (0, false): return L("Нет")
            case (0, true): return L("Сервисы РФ")
            case (let n, false): return "\(n)"
            case (let n, true): return L("%@ + сервисы РФ", "\(n)")
            }
        }
    }

    public static func summary(for rules: UserRules) -> Summary {
        let apps = rules.apps.filter { $0.enabled && $0.action == .direct }.count
        let domains = rules.domains.filter { $0.enabled && $0.action == .direct }.count
        let ips = rules.ipRules.filter { $0.enabled && $0.action == .direct }.count
        return Summary(customCount: apps + domains + ips, ruPreset: rules.presets.ruDirect)
    }
}
