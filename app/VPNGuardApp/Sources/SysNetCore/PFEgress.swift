import Foundation

/// PF sub-anchor `vpnguard/egress`: the only outbound pass for the upstream engine (GID 889) —
/// TCP and UDP to the relay IPs and port. The single owner of the rule's text, its file and its load.
public enum PFEgress {
    public static let pfctl = "/sbin/pfctl"
    public static let anchor = "vpnguard/egress"
    /// Maximum allowed port-hopping span for Hysteria 2 (`end - start <= 10_000`).
    public static let maxPortRangeSpan = 10_000

    public enum RuleError: Error, Equatable, CustomStringConvertible {
        case noAddresses
        case invalidAddress(String)
        case invalidPort(String)
        case invalidPortRange(String)
        case portRangeTooWide(Int, Int)

        public var description: String {
            switch self {
            case .noAddresses: return "No valid relay IP addresses for PF egress rule"
            case .invalidAddress(let value): return "Invalid relay IP address for PF egress rule: \(value)"
            case .invalidPort(let value): return "Invalid relay port for PF egress rule: \(value)"
            case .invalidPortRange(let value): return "Invalid port range '\(value)' (expected start-end with 1 <= start < end <= 65535)"
            case .portRangeTooWide(let start, let end): return "Port range \(start)-\(end) exceeds maximum allowed width of \(maxPortRangeSpan) ports"
            }
        }
    }

    /// Validates a `"start-end"` or `"start:end"` port range (`1 <= start < end <= 65535`, width `<= 10_000`).
    public static func validatePortRange(_ raw: String) throws -> (start: Int, end: Int) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let sep: Character = trimmed.contains(":") ? ":" : "-"
        let parts = trimmed.split(separator: sep, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let start = Int(parts[0].trimmingCharacters(in: .whitespaces)),
              let end = Int(parts[1].trimmingCharacters(in: .whitespaces)),
              (1...65535).contains(start),
              (1...65535).contains(end),
              start < end else {
            throw RuleError.invalidPortRange(raw)
        }
        guard (end - start) <= maxPortRangeSpan else {
            throw RuleError.portRangeTooWide(start, end)
        }
        return (start, end)
    }

    /// True for a literal IPv4 or IPv6 address (no names, no prefixes).
    public static func isIPAddress(_ value: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, value, &v4) == 1 || inet_pton(AF_INET6, value, &v6) == 1
    }

    /// The rule line(s); addresses are validated, de-duplicated and kept in their given order.
    /// When `udpPortRange` is set (active Hysteria 2 with port hopping), emits UDP-only port range rule(s).
    public static func rule(
        ips: [String],
        port: String,
        udpPortRange: (start: Int, end: Int)? = nil
    ) throws -> String {
        var clean: [String] = []
        for raw in ips {
            let ip = raw.trimmingCharacters(in: .whitespaces)
            if ip.isEmpty { continue }
            guard isIPAddress(ip) else { throw RuleError.invalidAddress(ip) }
            if !clean.contains(ip) { clean.append(ip) }
        }
        guard !clean.isEmpty else { throw RuleError.noAddresses }
        guard let portValue = Int(port.trimmingCharacters(in: .whitespaces)), (1...65535).contains(portValue) else {
            throw RuleError.invalidPort(port)
        }
        let ipList = clean.joined(separator: ", ")
        if let range = udpPortRange {
            let validated = try validatePortRange("\(range.start)-\(range.end)")
            var lines = [
                "pass out quick proto udp from any to { \(ipList) } port \(validated.start):\(validated.end) group 889 keep state (if-bound)"
            ]
            if portValue < validated.start || portValue > validated.end {
                lines.append("pass out quick proto udp from any to { \(ipList) } port \(portValue) group 889 keep state (if-bound)")
            }
            return lines.joined(separator: "\n") + "\n"
        }
        return "pass out quick proto { tcp, udp } from any to { \(ipList) } port \(portValue) group 889 keep state (if-bound)\n"
    }

    /// Writes the rule file (0644 root:wheel) and, when `load` is set, loads it into the sub-anchor.
    public static func apply(
        ips: [String],
        port: String,
        udpPortRange: (start: Int, end: Int)? = nil,
        file: String,
        load: Bool,
        runner: CommandRunner
    ) -> (ok: Bool, message: String) {
        let text: String
        do {
            text = try rule(ips: ips, port: port, udpPortRange: udpPortRange)
            try AtomicFile.write(Data(text.utf8), to: file, mode: 0o644)
        } catch {
            return (false, "\(error)")
        }
        guard load else { return (true, "Wrote \(file)") }
        let res = runner.run(pfctl, ["-a", anchor, "-f", file], timeout: 10)
        if res.succeeded { return (true, "Loaded \(anchor)") }
        let detail = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return (false, detail.isEmpty ? (fallback.isEmpty ? "pfctl failed" : fallback) : detail)
    }
}
