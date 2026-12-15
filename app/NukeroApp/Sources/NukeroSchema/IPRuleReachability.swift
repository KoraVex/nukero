import Darwin
import Foundation

/// Why traffic to an IPv4 rule's range never enters the tunnel. `sing-box` routes these ranges
/// around `utun99` (`route_exclude_address`) and PF pins the relay address to the upstream engine,
/// so a `proxy` or `block` rule there silently does nothing. Single source of truth for the backend
/// (`IPRules.compile`) and the app (per-rule warning while editing).
public enum IPRuleBypassReason: String, Codable, Sendable, CaseIterable {
    case privateNetwork
    case loopback
    case linkLocal
    case multicast
    case broadcast
    case serverAddress
}

public enum IPRuleReachability {
    private static let staticExclusions: [(network: UInt32, prefix: Int, reason: IPRuleBypassReason)] = [
        (0x0A00_0000, 8, .privateNetwork),  // 10.0.0.0/8
        (0x7F00_0000, 8, .loopback),        // 127.0.0.0/8
        (0xA9FE_0000, 16, .linkLocal),      // 169.254.0.0/16
        (0xAC10_0000, 12, .privateNetwork), // 172.16.0.0/12
        (0xC0A8_0000, 16, .privateNetwork), // 192.168.0.0/16
        (0xE000_0000, 4, .multicast),       // 224.0.0.0/4
        (0xFFFF_FFFF, 32, .broadcast),      // 255.255.255.255/32
    ]

    /// Parses `a.b.c.d[/p]` into its masked network and prefix; nil when invalid.
    public static func parseIPv4CIDR(_ raw: String) -> (network: UInt32, prefix: Int)? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count) else { return nil }
        var prefix = 32
        if parts.count == 2 {
            guard parts[1].allSatisfy(\.isNumber), let p = Int(parts[1]), (0...32).contains(p) else { return nil }
            prefix = p
        }
        var addr = in_addr()
        guard inet_pton(AF_INET, String(parts[0]), &addr) == 1 else { return nil }
        let host = UInt32(bigEndian: addr.s_addr)
        let mask: UInt32 = prefix == 0 ? 0 : (UInt32.max << (32 - prefix))
        return (host & mask, prefix)
    }

    /// The reason the whole range `network/prefix` bypasses the tunnel, or nil when (part of) it is tunnelled.
    public static func bypassReason(network: UInt32, prefix: Int, relayIPs: [String] = []) -> IPRuleBypassReason? {
        var exclusions = staticExclusions
        for rip in relayIPs {
            if let parsed = parseIPv4CIDR(rip) {
                exclusions.append((parsed.network, parsed.prefix, .serverAddress))
            }
        }
        for ex in exclusions where prefix >= ex.prefix {
            let mask: UInt32 = ex.prefix == 0 ? 0 : (UInt32.max << (32 - ex.prefix))
            if (network & mask) == (ex.network & mask) {
                return ex.reason
            }
        }
        return nil
    }

    /// Non-nil when a rule with `action` on `cidr` can have no effect. A `direct` rule on a bypassed
    /// range is already satisfied, so it is not reported.
    public static func ineffectiveReason(cidr: String, action: String, relayIPs: [String] = []) -> IPRuleBypassReason? {
        guard action.lowercased() != "direct", let parsed = parseIPv4CIDR(cidr) else { return nil }
        return bypassReason(network: parsed.network, prefix: parsed.prefix, relayIPs: relayIPs)
    }
}
