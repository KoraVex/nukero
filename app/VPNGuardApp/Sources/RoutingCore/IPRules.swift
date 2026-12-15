import Darwin
import Foundation
import VPNGuardSchema

/// IPv4 CIDR parsing, normalization, fail-closed validation, specificity sorting, and grouping.
public enum IPRules {
    public static let minDirectPrefixLength = 8

    public struct CompiledRule: Equatable, Sendable {
        public let cidr: String
        public let prefixLength: Int
        public let action: String
        public let warning: String?

        public init(cidr: String, prefixLength: Int, action: String, warning: String? = nil) {
            self.cidr = cidr
            self.prefixLength = prefixLength
            self.action = action
            self.warning = warning
        }
    }

    public struct GroupedRule: Equatable, Sendable {
        public let cidrs: [String]
        public let action: String

        public init(cidrs: [String], action: String) {
            self.cidrs = cidrs
            self.action = action
        }
    }

    public enum ValidationError: Error, Equatable, CustomStringConvertible {
        case invalidIPv4CIDR(String)
        case directPrefixTooBroad(String)

        public var description: String {
            switch self {
            case .invalidIPv4CIDR(let raw):
                return "Invalid IPv4 IP/CIDR: '\(raw)' (only IPv4 addresses and /0../32 CIDRs are supported)"
            case .directPrefixTooBroad(let cidr):
                return "Direct IP rule '\(cidr)' is too broad (prefix must be /\(minDirectPrefixLength) or narrower to preserve fail-closed routing)"
            }
        }
    }

    /// Parses and normalizes an IPv4 address or CIDR (`a.b.c.d` -> `a.b.c.d/32`, masking host bits).
    public static func normalizeIPv4CIDR(_ raw: String) throws -> (cidr: String, network: UInt32, prefix: Int) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(":") else {
            throw ValidationError.invalidIPv4CIDR(raw)
        }
        let parts = trimmed.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else {
            throw ValidationError.invalidIPv4CIDR(raw)
        }
        let ipPart = String(parts[0])
        let prefix: Int
        if parts.count == 2 {
            guard let p = Int(parts[1]), (0...32).contains(p) else {
                throw ValidationError.invalidIPv4CIDR(raw)
            }
            prefix = p
        } else {
            prefix = 32
        }

        var addr = in_addr()
        guard inet_pton(AF_INET, ipPart, &addr) == 1 else {
            throw ValidationError.invalidIPv4CIDR(raw)
        }
        let hostOrder = UInt32(bigEndian: addr.s_addr)
        let mask: UInt32 = prefix == 0 ? 0 : (UInt32.max << (32 - prefix))
        let network = hostOrder & mask
        let formatted = formatIPv4(network)
        return ("\(formatted)/\(prefix)", network, prefix)
    }

    /// Warning (stable reason code, see `IPRuleBypassReason`) when the whole `network/prefix` never
    /// enters the tunnel: RFC1918, loopback, link-local, multicast, broadcast, or the active relay IP.
    public static func excludedRangeWarning(network: UInt32, prefix: Int, relayIPs: [String] = []) -> String? {
        IPRuleReachability.bypassReason(network: network, prefix: prefix, relayIPs: relayIPs)
            .map { "not tunnelled: \($0.rawValue)" }
    }

    /// Validates, normalizes, deduplicates, and sorts IP rules by descending prefix length
    /// (most specific first). Throws on invalid IPv4 CIDR or `direct` with prefix < `/8`.
    public static func compile(
        rawRules: [[String: JSONValue]],
        relayIPs: [String] = []
    ) throws -> [CompiledRule] {
        var seen: [String: (prefix: Int, action: String, warning: String?)] = [:]
        for item in rawRules {
            if item["enabled"]?.boolValue == false { continue }
            let rawCIDR = item["cidr"]?.stringValue ?? ""
            let action = (item["action"]?.stringValue ?? "proxy").lowercased()
            guard ["proxy", "direct", "block"].contains(action) else { continue }
            let (norm, net, prefix) = try normalizeIPv4CIDR(rawCIDR)
            if action == "direct" && prefix < minDirectPrefixLength {
                throw ValidationError.directPrefixTooBroad(norm)
            }
            // A `direct` rule on a range that already bypasses the tunnel is satisfied, not ineffective.
            let warn = action == "direct" ? nil : excludedRangeWarning(network: net, prefix: prefix, relayIPs: relayIPs)
            seen[norm] = (prefix, action, warn)
        }
        return seen
            .map { CompiledRule(cidr: $0.key, prefixLength: $0.value.prefix, action: $0.value.action, warning: $0.value.warning) }
            .sorted { lhs, rhs in
                if lhs.prefixLength != rhs.prefixLength {
                    return lhs.prefixLength > rhs.prefixLength
                }
                return lhs.cidr < rhs.cidr
            }
    }

    /// Groups only adjacent same-action compiled IP rules so specificity ordering is strictly preserved.
    public static func groupAdjacent(_ rules: [CompiledRule]) -> [GroupedRule] {
        var groups: [GroupedRule] = []
        for rule in rules {
            if let last = groups.last, last.action == rule.action {
                groups[groups.count - 1] = GroupedRule(cidrs: last.cidrs + [rule.cidr], action: last.action)
            } else {
                groups.append(GroupedRule(cidrs: [rule.cidr], action: rule.action))
            }
        }
        return groups
    }

    private static func formatIPv4(_ hostOrder: UInt32) -> String {
        let b0 = (hostOrder >> 24) & 0xFF
        let b1 = (hostOrder >> 16) & 0xFF
        let b2 = (hostOrder >> 8) & 0xFF
        let b3 = hostOrder & 0xFF
        return "\(b0).\(b1).\(b2).\(b3)"
    }
}
