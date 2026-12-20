import Foundation

/// macOS network-service DNS while protection is on: point active physical services at the managed
/// resolver (so mDNSResponder goes through utun99 → sing-box hijack-dns), keep the user's originals
/// in a backup file, and put them back on `off`. Callers serialize mutations under the state lock.
public struct SystemDNS {
    public struct Outcome: Equatable {
        public let ok: Bool
        public let message: String
        public let changedServices: [String]
    }

    /// sing-box TUN DNS address: a service pointing there is ours, never a user's original.
    public static let tunDNSServer = "172.19.0.2"

    public static let networksetup = "/usr/sbin/networksetup"
    public static let ifconfig = "/sbin/ifconfig"
    public static let dscacheutil = "/usr/bin/dscacheutil"
    public static let killall = "/usr/bin/killall"

    let runner: CommandRunner
    let managedServer: String
    let backupPath: String

    public init(runner: CommandRunner, managedServer: String, backupPath: String) {
        self.runner = runner
        self.managedServer = managedServer
        self.backupPath = backupPath
    }

    // MARK: Parsing (pure)

    /// Physical `en*` interfaces with `status: active` or an IPv4 address in `ifconfig` output.
    public static func activeEnInterfaces(ifconfigOutput: String) -> Set<String> {
        var active = Set<String>()
        var current: String?
        for line in ifconfigOutput.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let first = line.first else { continue }
            if !first.isWhitespace {
                let iface = String(line.split(separator: ":", maxSplits: 1).first ?? "").trimmingCharacters(in: .whitespaces)
                current = isEnInterface(iface) ? iface : nil
            } else if let current {
                let stripped = line.trimmingCharacters(in: .whitespaces)
                if stripped.hasPrefix("status: active") || stripped.hasPrefix("inet ") {
                    active.insert(current)
                }
            }
        }
        return active
    }

    /// Enabled services backed by `en*` devices, in service order, from `networksetup -listnetworkserviceorder`.
    public static func hardwareServices(serviceOrderOutput: String, activeDevices: Set<String>?) -> [String] {
        var services: [String] = []
        var current: String?
        for raw in serviceOrderOutput.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let name = serviceName(line) {
                current = name.hasPrefix("*") ? nil : name
                continue
            }
            guard let svc = current, let device = deviceName(line) else { continue }
            if isEnInterface(device), activeDevices == nil || activeDevices!.contains(device) {
                services.append(svc)
            }
            current = nil
        }
        return services
    }

    /// DNS servers from `networksetup -getdnsservers`; [] means DHCP (none set).
    public static func dnsServers(getOutput: String) -> [String] {
        let out = getOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.isEmpty || out.contains("There aren't any DNS Servers") { return [] }
        return out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func isEnInterface(_ name: String) -> Bool {
        guard name.hasPrefix("en"), name.count > 2 else { return false }
        return name.dropFirst(2).allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// `(12) Wi-Fi` → `Wi-Fi`.
    static func serviceName(_ line: String) -> String? {
        guard line.hasPrefix("("), let close = line.firstIndex(of: ")") else { return nil }
        let number = line[line.index(after: line.startIndex)..<close]
        guard !number.isEmpty, number.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        let rest = line[line.index(after: close)...]
        guard rest.first?.isWhitespace == true else { return nil }
        let name = rest.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// `(Hardware Port: Wi-Fi, Device: en0)` → `en0`.
    static func deviceName(_ line: String) -> String? {
        guard let range = line.range(of: "Device:") else { return nil }
        let tail = line[range.upperBound...]
        guard let close = tail.firstIndex(of: ")") else { return nil }
        let device = tail[..<close].trimmingCharacters(in: .whitespaces)
        return device.isEmpty ? nil : device
    }

    // MARK: System access

    func services(activeOnly: Bool) -> [String]? {
        var active: Set<String>?
        if activeOnly {
            let res = runner.run(Self.ifconfig, [], timeout: 3)
            guard res.succeeded, !res.stdout.isEmpty else { return nil }
            active = Self.activeEnInterfaces(ifconfigOutput: res.stdout)
        }
        let res = runner.run(Self.networksetup, ["-listnetworkserviceorder"], timeout: 5)
        guard res.succeeded, !res.stdout.isEmpty else { return nil }
        return Self.hardwareServices(serviceOrderOutput: res.stdout, activeDevices: active)
    }

    func currentDNS(_ service: String) -> [String]? {
        let res = runner.run(Self.networksetup, ["-getdnsservers", service], timeout: 5)
        guard res.succeeded else { return nil }
        let text = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if text == "There aren't any DNS Servers set on \(service)." { return [] }
        let servers = Self.dnsServers(getOutput: text)
        return !servers.isEmpty && servers.allSatisfy(Self.validAddress) ? servers : nil
    }

    private static func validAddress(_ value: String) -> Bool {
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        return !value.utf8.contains(0) && (inet_pton(AF_INET, value, &ipv4) == 1 || inet_pton(AF_INET6, value, &ipv6) == 1)
    }

    func setDNS(_ service: String, _ servers: [String]) -> Bool {
        runner.run(Self.networksetup, ["-setdnsservers", service] + (servers.isEmpty ? ["Empty"] : servers), timeout: 10).succeeded
    }

    func readBackup() -> [String: [String]]? {
        var info = stat()
        guard lstat(backupPath, &info) == 0 else { return errno == ENOENT ? [:] : nil }
        guard info.st_mode & S_IFMT == S_IFREG,
              let data = try? Data(contentsOf: URL(fileURLWithPath: backupPath)),
              let backup = try? JSONDecoder().decode([String: [String]].self, from: data),
              backup.allSatisfy({ !$0.key.isEmpty && $0.value.allSatisfy(Self.validAddress) }) else { return nil }
        return backup
    }

    func writeBackup(_ backup: [String: [String]]) throws {
        let data = try JSONSerialization.data(withJSONObject: backup, options: [.prettyPrinted, .sortedKeys])
        try AtomicFile.write(data, to: backupPath, mode: 0o644)
    }

    // MARK: Operations

    /// Flush the resolver cache so routing/DNS changes take effect immediately.
    public func flushCache() {
        _ = runner.run(Self.dscacheutil, ["-flushcache"], timeout: 10)
        _ = runner.run(Self.killall, ["-HUP", "mDNSResponder"], timeout: 10)
    }

    private func failure(_ message: String, changed: [String] = []) -> Outcome {
        Outcome(ok: false, message: message, changedServices: changed)
    }

    private func managed(_ servers: [String]) -> Bool {
        servers == [managedServer] || servers == [Self.tunDNSServer]
    }

    /// Snapshot every original before the first mutation. A retry preserves the first snapshot.
    public func sync() -> Outcome {
        guard var backup = readBackup() else { return failure("Failed reading DNS backup") }
        guard let services = services(activeOnly: true) else { return failure("Failed listing DNS services") }
        var pending: [String] = []
        let saved = backup
        for service in services {
            guard let current = currentDNS(service) else { return failure("Failed reading DNS settings") }
            if backup[service] == nil, !managed(current) { backup[service] = current }
            if current != [managedServer] { pending.append(service) }
        }
        if backup != saved || !FileManager.default.fileExists(atPath: backupPath) {
            do { try writeBackup(backup) }
            catch { return failure("Failed saving DNS backup") }
        }
        var updated: [String] = []
        var failed = false
        for service in pending {
            guard setDNS(service, [managedServer]), currentDNS(service) == [managedServer] else {
                failed = true
                continue
            }
            updated.append(service)
        }
        if !pending.isEmpty { flushCache() }
        if failed { return failure("Failed applying or verifying DNS settings", changed: updated) }
        let list = updated.isEmpty ? "all services up to date" : updated.joined(separator: ", ")
        return Outcome(ok: true, message: "Synced DNS (\(managedServer)) on: \(list)", changedServices: updated)
    }

    /// Only undo settings still owned by Nukero. Keep unreadable or unverified entries for retry.
    public func restore() -> Outcome {
        guard let backup = readBackup() else { return failure("Failed reading DNS backup") }
        let listed = services(activeOnly: false)
        var failed = listed == nil
        var remaining = backup
        var restored: [String] = []
        var attempted = false
        for service in Set(backup.keys).union(listed ?? []).sorted() {
            guard let current = currentDNS(service) else {
                failed = true
                continue
            }
            let original = backup[service] ?? []
            if managed(current), current != original {
                attempted = true
                guard setDNS(service, original), currentDNS(service) == original else {
                    failed = true
                    remaining[service] = original
                    continue
                }
                restored.append(service)
            }
            remaining.removeValue(forKey: service)
        }
        if attempted { flushCache() }
        if remaining.isEmpty {
            if unlink(backupPath) != 0 && errno != ENOENT { failed = true }
        } else if remaining != backup {
            do { try writeBackup(remaining) }
            catch { failed = true }
        }
        if failed { return failure("DNS restoration incomplete. Retry turning protection off.", changed: restored) }
        let list = restored.isEmpty ? "none needed" : restored.joined(separator: ", ")
        return Outcome(ok: true, message: "Restored DNS on: \(list)", changedServices: restored)
    }
}
