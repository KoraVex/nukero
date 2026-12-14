import Foundation

/// macOS network-service DNS while protection is on: point active physical services at the managed
/// resolver (so mDNSResponder goes through utun99 → sing-box hijack-dns), keep the user's originals
/// in a backup file, and put them back on `off`. The single owner of this logic; the Python CLI
/// calls it through `vpnguard-netwatch sysnet dns …` under its state lock.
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

    func services(activeOnly: Bool) -> [String] {
        var active: Set<String>?
        if activeOnly {
            let res = runner.run(Self.ifconfig, [], timeout: 3)
            if res.succeeded, !res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                active = Self.activeEnInterfaces(ifconfigOutput: res.stdout)
            }
        }
        let res = runner.run(Self.networksetup, ["-listnetworkserviceorder"], timeout: 5)
        guard res.succeeded else { return [] }
        return Self.hardwareServices(serviceOrderOutput: res.stdout, activeDevices: active)
    }

    func currentDNS(_ service: String) -> [String] {
        let res = runner.run(Self.networksetup, ["-getdnsservers", service], timeout: 5)
        return res.succeeded ? Self.dnsServers(getOutput: res.stdout) : []
    }

    func setDNS(_ service: String, _ servers: [String]) -> Bool {
        runner.run(Self.networksetup, ["-setdnsservers", service] + (servers.isEmpty ? ["Empty"] : servers), timeout: 10).succeeded
    }

    func readBackup() -> [String: [String]] {
        guard let data = FileManager.default.contents(atPath: backupPath),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var backup: [String: [String]] = [:]
        for (service, value) in object {
            backup[service] = (value as? [Any])?.compactMap { $0 as? String } ?? []
        }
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

    /// Back up originals (never overwriting a backup, never saving our own resolver) and point
    /// every active hardware service at the managed resolver.
    public func sync() -> Outcome {
        var backup = readBackup()
        var backupDirty = false
        var updated: [String] = []
        for service in services(activeOnly: true) {
            let current = currentDNS(service)
            if backup[service] == nil, current != [managedServer], current != [Self.tunDNSServer] {
                backup[service] = current
                backupDirty = true
            }
            if current != [managedServer], setDNS(service, [managedServer]) {
                updated.append(service)
            }
        }
        if backupDirty || !FileManager.default.fileExists(atPath: backupPath) {
            do {
                try writeBackup(backup)
            } catch {
                return Outcome(ok: false, message: "Failed saving DNS backup: \(error)", changedServices: updated)
            }
        }
        if !updated.isEmpty { flushCache() }
        let list = updated.isEmpty ? "all services up to date" : updated.joined(separator: ", ")
        return Outcome(ok: true, message: "Synced DNS (\(managedServer)) on: \(list)", changedServices: updated)
    }

    /// Put the backed-up servers back (services without a backup that still point at us go to
    /// DHCP), then delete the backup.
    public func restore() -> Outcome {
        let backup = readBackup()
        var targets: [String] = []
        for service in backup.keys.sorted() + services(activeOnly: false) where !targets.contains(service) {
            targets.append(service)
        }
        var restored: [String] = []
        for service in targets {
            let current = currentDNS(service)
            if let original = backup[service] {
                if current != original, setDNS(service, original) { restored.append(service) }
            } else if current == [managedServer] || current == [Self.tunDNSServer] {
                if setDNS(service, []) { restored.append(service) }
            }
        }
        if FileManager.default.fileExists(atPath: backupPath) {
            unlink(backupPath)
        }
        if !restored.isEmpty { flushCache() }
        let list = restored.isEmpty ? "none needed" : restored.joined(separator: ", ")
        return Outcome(ok: true, message: "Restored DNS on: \(list)", changedServices: restored)
    }
}
