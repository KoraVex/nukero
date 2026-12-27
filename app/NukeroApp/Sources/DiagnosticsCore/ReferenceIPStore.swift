import CoreRuntime
import Darwin
import Foundation
import LanCore
import StateCore
import SysNetCore
import NukeroSchema

/// The user's real (provider) IPv4 address, used only as a comparison reference by `nukero test`.
///
/// It is never fetched automatically. `nukero reference acquire --yes` asks one external service from
/// the GID 890 bypass worker (the real address leaves the Mac), after explicit consent in the app/CLI.
/// The value lives in `/var/run/nukero/reference_ip.json` (`0600`, cleared on reboot), expires after
/// `ttl` and is discarded as soon as the network (interface, gateway or local address) changes.
public enum ReferenceIPStore {
    public static let ttl: TimeInterval = 3600

    public struct Record: Codable, Equatable, Sendable {
        public let ip: String
        public let obtainedAt: Double
        public let networkSignature: String
    }

    public enum AcquireError: Error, Equatable, CustomStringConvertible {
        case noNetwork
        case fetchFailed(EgressFailure)
        case invalidAnswer
        case tunnelEgress

        public var description: String {
            switch self {
            case .noNetwork: return "No physical network (default route/gateway) detected"
            case .fetchFailed(let stage): return "The reference address could not be obtained (\(stage))"
            case .invalidAnswer: return "The service answer is not a usable public IPv4 address"
            case .tunnelEgress: return "The answer equals the tunnel exit address: the request did not leave through the physical interface"
            }
        }
    }

    /// Public-looking IPv4 literal only. Private, loopback, link-local, multicast and reserved ranges are refused.
    /// (Documentation ranges such as 203.0.113.0/24 are accepted so tests can use them.)
    public static func validatedPublicIPv4(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        var addr = in_addr()
        guard inet_pton(AF_INET, t, &addr) == 1 else { return nil }
        let v = UInt32(bigEndian: addr.s_addr)
        let a = Int(v >> 24), b = Int((v >> 16) & 0xff)
        if a == 0 || a == 10 || a == 127 || a >= 224 { return nil }
        if a == 169 && b == 254 { return nil }
        if a == 172 && (16...31).contains(b) { return nil }
        if a == 192 && b == 168 { return nil }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var copy = addr
        guard inet_ntop(AF_INET, &copy, &buf, socklen_t(buf.count)) != nil else { return nil }
        return String(cString: buf)
    }

    /// `interface|gateway|local-ipv4` of the physical default interface; `nil` without one.
    public static func networkSignature(runner: CommandRunner = BoundedProcess()) -> String? {
        guard let iface = PhysicalInterface.detectDefaultInterface(runner: runner),
              let gateway = LanAllowStore.getDefaultGatewayIP(runner: runner) else { return nil }
        return "\(iface)|\(gateway)|\(localIPv4(of: iface) ?? "-")"
    }

    static func localIPv4(of iface: String) -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = cursor {
            defer { cursor = cur.pointee.ifa_next }
            guard String(cString: cur.pointee.ifa_name) == iface,
                  let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return nil
    }

    public static func save(ip: String, signature: String, now: Date = Date(), paths: NukeroPaths = .system) throws {
        guard let valid = validatedPublicIPv4(ip) else { throw AcquireError.invalidAnswer }
        let rec = Record(ip: valid, obtainedAt: now.timeIntervalSince1970, networkSignature: signature)
        let data = try JSONEncoder().encode(rec)
        try AtomicFile.write(data, to: paths.referenceIPPath, mode: 0o600)
    }

    /// Valid only while fresh and for the same network.
    public static func load(signature: String?, now: Date = Date(), paths: NukeroPaths = .system) -> Record? {
        guard let signature,
              let data = FileManager.default.contents(atPath: paths.referenceIPPath),
              let rec = try? JSONDecoder().decode(Record.self, from: data),
              validatedPublicIPv4(rec.ip) == rec.ip,
              rec.networkSignature == signature else { return nil }
        let age = now.timeIntervalSince1970 - rec.obtainedAt
        guard age >= 0, age <= ttl else { return nil }
        return rec
    }

    public static func currentIP(paths: NukeroPaths = .system, runner: CommandRunner = BoundedProcess(), now: Date = Date()) -> String? {
        load(signature: networkSignature(runner: runner), now: now, paths: paths)?.ip
    }

    @discardableResult
    public static func clear(paths: NukeroPaths = .system) -> Bool {
        unlink(paths.referenceIPPath) == 0 || errno == ENOENT
    }

    /// `fetch` asks the GID 890 worker for the address seen on the physical interface;
    /// `tunnelEgress` returns the address seen through the tunnel, to reject a mis-routed answer.
    @discardableResult
    public static func acquire(
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        now: Date = Date(),
        fetch: () -> Result<String, EgressFailure>,
        tunnelEgress: () -> String? = { nil }
    ) throws -> Record {
        guard let signature = networkSignature(runner: runner) else { throw AcquireError.noNetwork }
        let answer: String
        switch fetch() {
        case .success(let ip): answer = ip
        case .failure(let stage): throw AcquireError.fetchFailed(stage)
        }
        guard let ip = validatedPublicIPv4(answer) else { throw AcquireError.invalidAnswer }
        if let tun = validatedPublicIPv4(tunnelEgress()), tun == ip { throw AcquireError.tunnelEgress }
        try save(ip: ip, signature: signature, now: now, paths: paths)
        return Record(ip: ip, obtainedAt: now.timeIntervalSince1970, networkSignature: signature)
    }
}

/// Address an external service sees through the transparent tunnel (only while `utun99` is up).
public enum TunnelEgressProbe {
    public static func currentIP(runner: CommandRunner = BoundedProcess()) -> String? {
        guard DaemonStatusReader.getUtunStatus(runner: runner).active else { return nil }
        let res = runner.run(
            "/usr/bin/curl",
            ["-s", "--noproxy", "*", "--max-time", "5", "https://api.ipify.org?format=json"],
            timeout: 10.0
        )
        guard res.succeeded, let parsed = try? JSONValue.parse(string: res.stdout) else { return nil }
        return ReferenceIPStore.validatedPublicIPv4(parsed["ip"]?.stringValue)
    }
}
