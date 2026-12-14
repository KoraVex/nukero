import CoreRuntime
import Darwin
import Foundation
import VPNGuardSchema

/// Local TCP port checks and exit-IP probes (SOCKS5, HTTP proxy, physical interface).
/// Matches `src/vpnguard_core/ip_probes.py` 1:1.
public enum IPProbes {
    public static let curlBin = "/usr/bin/curl"

    /// Check if a TCP port is accepting connections on `host` using a non-blocking socket + `poll`.
    public static func checkPortListening(host: String, port: Int, timeout: TimeInterval = 0.5) -> Bool {
        guard (1...65535).contains(port) else { return false }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else {
            return false
        }
        defer { freeaddrinfo(first) }

        let timeoutMs = Int32(max(50.0, timeout * 1000.0))
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            let sock = socket(current.pointee.ai_family, current.pointee.ai_socktype, current.pointee.ai_protocol)
            if sock >= 0 {
                var noSigPipe: Int32 = 1
                _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                let flags = fcntl(sock, F_GETFL, 0)
                if flags >= 0 {
                    _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
                }

                let rc = connect(sock, current.pointee.ai_addr, current.pointee.ai_addrlen)
                if rc == 0 {
                    close(sock)
                    return true
                }
                if errno == EINPROGRESS {
                    var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                    let ready = poll(&pfd, 1, timeoutMs)
                    if ready > 0 {
                        var soErr: Int32 = 0
                        var len = socklen_t(MemoryLayout<Int32>.size)
                        if getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0 {
                            close(sock)
                            return true
                        }
                    }
                }
                close(sock)
            }
            cursor = current.pointee.ai_next
        }
        return false
    }

    public static func querySocks5IP(
        host: String,
        port: Int,
        timeout: TimeInterval = 2.5,
        runner: CommandRunner = BoundedProcess()
    ) -> [String: JSONValue]? {
        let mirrors: [(String, String)] = [
            ("https://ipinfo.io/json", "ipinfo"),
            ("https://api.ip.sb/geoip", "ipsb"),
            ("https://ifconfig.co/json", "ifconfig"),
        ]
        let procTimeout = max(5.0, timeout + 2.5)
        for (url, kind) in mirrors {
            let res = runner.run(
                curlBin,
                ["-s", "--max-time", String(timeout), "-x", "socks5h://\(host):\(port)", url],
                timeout: procTimeout
            )
            let trimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard res.succeeded, !trimmed.isEmpty,
                  let parsed = try? JSONValue.parse(string: trimmed),
                  let data = parsed.objectValue,
                  let ipVal = data["ip"]?.stringValue, !ipVal.isEmpty else {
                continue
            }
            if kind == "ipsb" {
                let country = data["country_code"]?.stringValue ?? data["country"]?.stringValue ?? "Unknown"
                let city = data["city"]?.stringValue ?? ""
                let org = data["organization"]?.stringValue ?? data["isp"]?.stringValue ?? ""
                return [
                    "ip": .string(ipVal),
                    "country": .string(country),
                    "city": .string(city),
                    "org": .string(org),
                ]
            }
            if kind == "ifconfig" {
                let country = data["country_iso"]?.stringValue ?? data["country"]?.stringValue ?? "Unknown"
                let city = data["city"]?.stringValue ?? ""
                let org = data["asn_org"]?.stringValue ?? ""
                return [
                    "ip": .string(ipVal),
                    "country": .string(country),
                    "city": .string(city),
                    "org": .string(org),
                ]
            }
            return data
        }
        return nil
    }

    public static func queryHttpProxyIP(
        proxyURL: String,
        timeout: TimeInterval = 2.5,
        runner: CommandRunner = BoundedProcess()
    ) -> [String: JSONValue]? {
        let procTimeout = max(5.0, timeout + 2.5)
        for url in ["https://ipinfo.io/json", "https://ifconfig.co/json"] {
            let res = runner.run(
                curlBin,
                ["-s", "--max-time", String(timeout), "-x", proxyURL, url],
                timeout: procTimeout
            )
            let trimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard res.succeeded, !trimmed.isEmpty,
                  let parsed = try? JSONValue.parse(string: trimmed),
                  var data = parsed.objectValue,
                  let ipVal = data["ip"]?.stringValue, !ipVal.isEmpty else {
                continue
            }
            if let iso = data["country_iso"], data["country"] == nil {
                data["country"] = iso
            }
            return data
        }
        return nil
    }

    public static func queryPhysicalIP(
        timeout: TimeInterval = 2.5,
        prober: BypassProbing? = nil,
        runner: CommandRunner = BoundedProcess()
    ) -> [String: JSONValue]? {
        let resolvedProber = prober ?? BypassProbeClient(runner: runner)
        let iface = resolvedProber.physicalDefaultInterface() ?? "en0"
        let procTimeout = max(5.0, timeout + 2.5)
        let res = runner.run(
            curlBin,
            ["-s", "--interface", iface, "--max-time", String(timeout), "https://ipinfo.io/json"],
            timeout: procTimeout
        )
        let trimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard res.succeeded, !trimmed.isEmpty,
              let parsed = try? JSONValue.parse(string: trimmed),
              let data = parsed.objectValue else {
            return nil
        }
        return data
    }
}
