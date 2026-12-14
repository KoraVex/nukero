import CoreRuntime
import Darwin
import Foundation

/// Physical IPv4 default interface detection via `netstat -rn -f inet` and `networksetup`.
/// Matches `_get_physical_default_interface()` in `gid890_worker.py`.
public enum PhysicalInterface {
    public static let excludedPrefixes: [String] = [
        "utun", "lo", "awdl", "llw", "ipsec", "bridge", "gif", "stf",
    ]

    private static let deviceRegex = try? NSRegularExpression(pattern: #"Device:\s*(en\d+)\)"#)

    /// Parse the first physical IPv4 default interface from `netstat -rn -f inet` output.
    /// Returns `nil` when no physical IPv4 default route exists (e.g. IPv6-only / NAT64 uplink).
    public static func parsePhysicalDefaultInterface(netstatIPv4Output: String) -> String? {
        for line in netstatIPv4Output.components(separatedBy: .newlines) {
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            guard parts.count >= 4, parts[0] == "default" else { continue }
            let iface = String(parts[3]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !iface.isEmpty else { continue }
            if !excludedPrefixes.contains(where: { iface.hasPrefix($0) }) {
                return iface
            }
        }
        return nil
    }

    /// Parse the first `en<N>` device from `networksetup -listnetworkserviceorder` output.
    public static func parseFirstEthernetDevice(networksetupOutput: String) -> String? {
        guard let regex = deviceRegex else { return nil }
        let ns = networksetupOutput as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: networksetupOutput, range: range),
              match.numberOfRanges >= 2,
              let swiftRange = Range(match.range(at: 1), in: networksetupOutput) else {
            return nil
        }
        return String(networksetupOutput[swiftRange])
    }

    /// Returns `true` if `netstat -rn -f inet` reports a non-tunnel physical IPv4 default route.
    public static func hasPhysicalIPv4DefaultRoute(runner: CommandRunner = BoundedProcess()) -> Bool {
        let res = runner.run("/usr/sbin/netstat", ["-rn", "-f", "inet"], timeout: 3.0)
        guard res.succeeded else { return false }
        return parsePhysicalDefaultInterface(netstatIPv4Output: res.stdout) != nil
    }

    /// Detect active physical IPv4 default interface (excluding `utun`/`lo`/`awdl`/etc.).
    /// Mirrors `_get_physical_default_interface()` in `gid890_worker.py`.
    public static func detectDefaultInterface(runner: CommandRunner = BoundedProcess()) -> String? {
        let netstat = runner.run("/usr/sbin/netstat", ["-rn", "-f", "inet"], timeout: 3.0)
        if netstat.succeeded, let iface = parsePhysicalDefaultInterface(netstatIPv4Output: netstat.stdout) {
            return iface
        }
        if FileManager.default.fileExists(atPath: "/usr/sbin/networksetup") {
            let ns = runner.run("/usr/sbin/networksetup", ["-listnetworkserviceorder"], timeout: 3.0)
            if ns.succeeded, let iface = parseFirstEthernetDevice(networksetupOutput: ns.stdout) {
                return iface
            }
        }
        return "en0"
    }

    /// Resolve an interface name (e.g. `"en0"`) to its kernel interface index (`if_nametoindex`).
    public static func interfaceIndex(for name: String?) -> UInt32? {
        guard let name, !name.isEmpty else { return nil }
        let idx = if_nametoindex(name)
        return idx > 0 ? idx : nil
    }
}
