import CoreRuntime
import Darwin
import Foundation
import VPNGuardSchema

/// Fail-closed URL and IP SSRF validator for subscription URLs (ADR 0005).
public enum SubscriptionSSRF {
    public enum ValidationError: Error, Equatable, CustomStringConvertible {
        case invalidURL(String)
        case forbiddenScheme
        case userinfoForbidden
        case forbiddenHost(String)
        case forbiddenIP(String)
        case dnsResolutionFailed(String)

        public var description: String {
            switch self {
            case .invalidURL(let msg): return msg
            case .forbiddenScheme: return "Only https:// subscription URLs are allowed"
            case .userinfoForbidden: return "Subscription URL must not contain userinfo (user:pass@)"
            case .forbiddenHost(let host): return "Subscription host '\(host)' is not allowed"
            case .forbiddenIP(let host): return "Subscription host '\(host)' resolved to a private or reserved IP address"
            case .dnsResolutionFailed(let host): return "Failed to resolve subscription host '\(host)'"
            }
        }
    }

    public static func validateURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let url = components.url else {
            throw ValidationError.invalidURL("Invalid subscription URL")
        }
        guard components.scheme?.lowercased() == "https" else {
            throw ValidationError.forbiddenScheme
        }
        if components.user != nil || components.password != nil {
            throw ValidationError.userinfoForbidden
        }
        guard let rawHost = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty else {
            throw ValidationError.invalidURL("Subscription URL is missing a host")
        }
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") {
            throw ValidationError.forbiddenHost(host)
        }
        if let port = components.port, !(1...65535).contains(port) {
            throw ValidationError.invalidURL("Subscription URL port out of range")
        }
        if isIPLiteral(host) && isForbiddenIP(host) {
            throw ValidationError.forbiddenIP(host)
        }
        return url
    }

    public static func isIPLiteral(_ value: String) -> Bool {
        let clean = value.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var v4 = in_addr()
        if inet_pton(AF_INET, clean, &v4) == 1 { return true }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, clean, &v6) == 1 { return true }
        return false
    }

    /// Returns `true` for any loopback, RFC1918, CGNAT, link-local, multicast, unspecified,
    /// reserved, ULA, or IPv4-mapped forbidden IP address.
    public static func isForbiddenIP(_ ip: String) -> Bool {
        let clean = ip.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        var v4 = in_addr()
        if inet_pton(AF_INET, clean, &v4) == 1 {
            return isForbiddenIPv4(UInt32(bigEndian: v4.s_addr))
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, clean, &v6) == 1 {
            return isForbiddenIPv6(v6)
        }
        return true
    }

    private static func isForbiddenIPv4(_ addr: UInt32) -> Bool {
        let b0 = (addr >> 24) & 0xFF
        let b1 = (addr >> 16) & 0xFF
        if b0 == 0 { return true }                              // 0.0.0.0/8
        if b0 == 10 { return true }                             // 10.0.0.0/8
        if b0 == 100 && (b1 >= 64 && b1 <= 127) { return true } // 100.64.0.0/10 (CGNAT)
        if b0 == 127 { return true }                            // 127.0.0.0/8 (loopback)
        if b0 == 169 && b1 == 254 { return true }               // 169.254.0.0/16 (link-local)
        if b0 == 172 && (b1 >= 16 && b1 <= 31) { return true }  // 172.16.0.0/12
        if b0 == 192 && b1 == 168 { return true }               // 192.168.0.0/16
        if b0 >= 224 { return true }                            // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
        return false
    }

    private static func isForbiddenIPv6(_ addr: in6_addr) -> Bool {
        let bytes: [UInt8] = withUnsafeBytes(of: addr) { Array($0) }
        guard bytes.count == 16 else { return true }

        // :: (unspecified) and ::1 (loopback)
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && (bytes[15] == 0 || bytes[15] == 1) {
            return true
        }
        // fe80::/10 (link-local)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
            return true
        }
        // fc00::/7 (ULA)
        if (bytes[0] & 0xFE) == 0xFC {
            return true
        }
        // ff00::/8 (multicast)
        if bytes[0] == 0xFF {
            return true
        }
        // ::ffff:0:0/96 (IPv4-mapped IPv6) -> validate embedded IPv4
        let isV4Mapped = bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isV4Mapped {
            let v4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isForbiddenIPv4(v4)
        }
        return false
    }
}

public struct SubscriptionFetchResult: Equatable, Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: String

    public init(statusCode: Int, headers: [String: String], body: String) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

/// Runs inside the unprivileged `nobody` worker (`vpnguard-gid890-exec --no-bypass` -> `vpnguard-probe`).
/// Pins every hop's resolved IP via `curl --resolve` to prevent DNS rebinding, enforces `https://`
/// only, SSRF filtering on all resolved IPs, max 3 redirects, 15s total budget, and 2 MiB body cap.
public enum SubscriptionFetcher {
    public static let maxBodyBytes: Int = 2 * 1024 * 1024
    public static let maxRedirects: Int = 3
    public static let defaultTimeoutSec: TimeInterval = 15.0

    public static func buildCurlConfig(
        url: String,
        userAgent: String,
        headers: [(String, String)] = []
    ) -> Data {
        func quote(_ value: String) -> String {
            let clean = value
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(clean)\""
        }

        var lines: [String] = []
        lines.append("user-agent = \(quote(userAgent))")
        for (name, value) in headers {
            let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanName.isEmpty else { continue }
            lines.append("header = \(quote("\(cleanName): \(value)"))")
        }
        lines.append("url = \(quote(url))")
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    public static func normalizedOrigin(of url: URL) -> String {
        let scheme = (url.scheme ?? "https").lowercased()
        let host = (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if let port = url.port, !((scheme == "https" && port == 443) || (scheme == "http" && port == 80)) {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    public static func fetch(
        urlString: String,
        userAgent: String = "VPNGuard/\(VPNGuardVersion.current)",
        extraHeaders: [(String, String)] = [],
        timeout: TimeInterval = defaultTimeoutSec,
        maxRedirects: Int = maxRedirects,
        maxBytes: Int = maxBodyBytes,
        runner: CommandRunner = BoundedProcess(),
        resolver: ((String) -> [String])? = nil
    ) -> Result<SubscriptionFetchResult, Error> {
        let resolve = resolver ?? Self.resolveAllIPs
        var currentURLString = urlString
        var currentHeaders = extraHeaders
        let start = Date()

        for hop in 0...maxRedirects {
            let remaining = timeout - Date().timeIntervalSince(start)
            if remaining <= 0.2 {
                let host = URL(string: currentURLString)?.host ?? "subscription"
                return .failure(NSError(
                    domain: "VPNGuard.Subscription",
                    code: 408,
                    userInfo: [NSLocalizedDescriptionKey: "Subscription request to \(host) timed out"]
                ))
            }

            let url: URL
            do {
                url = try SubscriptionSSRF.validateURL(currentURLString)
            } catch {
                return .failure(error)
            }

            guard let host = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
                  !host.isEmpty else {
                return .failure(SubscriptionSSRF.ValidationError.invalidURL("Missing host"))
            }
            let port = url.port ?? 443

            let resolvedIPs: [String]
            if SubscriptionSSRF.isIPLiteral(host) {
                resolvedIPs = [host]
            } else {
                resolvedIPs = resolve(host)
            }
            guard !resolvedIPs.isEmpty else {
                return .failure(SubscriptionSSRF.ValidationError.dnsResolutionFailed(host))
            }
            // Fail closed: EVERY resolved IP must pass the SSRF filter.
            for ip in resolvedIPs {
                if SubscriptionSSRF.isForbiddenIP(ip) {
                    return .failure(SubscriptionSSRF.ValidationError.forbiddenIP(host))
                }
            }
            // Prefer IPv4 for utun99 compatibility, fall back to first valid IP.
            let pinnedIP = resolvedIPs.first(where: { !($0.contains(":")) }) ?? resolvedIPs[0]
            let formattedResolveIP = pinnedIP.contains(":") ? "[\(pinnedIP)]" : pinnedIP

            let maxTimeArg = String(format: "%.1f", max(1.0, remaining))
            let args = [
                "--proto", "=https",
                "--tlsv1.2",
                "--max-redirs", "0",
                "--max-filesize", String(maxBytes),
                "--max-time", maxTimeArg,
                "--connect-timeout", "10",
                "--resolve", "\(host):\(port):\(formattedResolveIP)",
                "-sS",
                "-i",
                "--config", "-",
            ]
            let curlConfig = buildCurlConfig(
                url: url.absoluteString,
                userAgent: userAgent,
                headers: currentHeaders
            )

            let out = runner.run("/usr/bin/curl", args, stdin: curlConfig, timeout: remaining + 2.0)
            if out.timedOut {
                return .failure(NSError(
                    domain: "VPNGuard.Subscription",
                    code: 408,
                    userInfo: [NSLocalizedDescriptionKey: "Subscription request to \(host) timed out"]
                ))
            }
            guard out.succeeded else {
                let reason = out.status == 63
                    ? "Response exceeded 2 MiB limit"
                    : "HTTP fetch failed for \(host) (curl exit \(out.status))"
                return .failure(NSError(
                    domain: "VPNGuard.Subscription",
                    code: Int(out.status),
                    userInfo: [NSLocalizedDescriptionKey: reason]
                ))
            }

            guard let parsed = parseHTTPResponse(out.stdout, maxBodyBytes: maxBytes) else {
                return .failure(NSError(
                    domain: "VPNGuard.Subscription",
                    code: 502,
                    userInfo: [NSLocalizedDescriptionKey: "Malformed HTTP response or body exceeded 2 MiB from \(host)"]
                ))
            }

            if [301, 302, 303, 307, 308].contains(parsed.statusCode) {
                guard hop < maxRedirects,
                      let location = parsed.headers["location"],
                      !location.isEmpty,
                      let nextURL = URL(string: location, relativeTo: url)?.absoluteURL else {
                    return .failure(NSError(
                        domain: "VPNGuard.Subscription",
                        code: parsed.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "Too many or invalid redirects from \(host) (HTTP \(parsed.statusCode))"]
                    ))
                }
                if normalizedOrigin(of: nextURL) != normalizedOrigin(of: url) {
                    currentHeaders = currentHeaders.filter { $0.0.lowercased() != "x-hwid" }
                }
                currentURLString = nextURL.absoluteString
                continue
            }

            guard (200...299).contains(parsed.statusCode) else {
                return .failure(NSError(
                    domain: "VPNGuard.Subscription",
                    code: parsed.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "Subscription server \(host) returned HTTP \(parsed.statusCode)"]
                ))
            }

            return .success(parsed)
        }

        return .failure(NSError(
            domain: "VPNGuard.Subscription",
            code: 310,
            userInfo: [NSLocalizedDescriptionKey: "Exceeded maximum redirect hops (\(maxRedirects))"]
        ))
    }

    /// Parses raw `curl -i` output (handling optional 1xx interim headers) and enforces `maxBodyBytes`.
    public static func parseHTTPResponse(_ raw: String, maxBodyBytes: Int = maxBodyBytes) -> SubscriptionFetchResult? {
        var remainder = raw
        while true {
            let separatorRange: Range<String.Index>
            if let crlf = remainder.range(of: "\r\n\r\n") {
                separatorRange = crlf
            } else if let lf = remainder.range(of: "\n\n") {
                separatorRange = lf
            } else {
                return nil
            }
            let headerBlock = String(remainder[..<separatorRange.lowerBound])
            let bodyPart = String(remainder[separatorRange.upperBound...])
            let headerLines = headerBlock
                .replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)
            guard let statusLine = headerLines.first else { return nil }
            let statusParts = statusLine.split(separator: " ")
            guard statusParts.count >= 2, let code = Int(statusParts[1]) else { return nil }
            if (100...199).contains(code) {
                remainder = bodyPart
                continue
            }
            guard bodyPart.utf8.count <= maxBodyBytes else { return nil }
            var headers: [String: String] = [:]
            for line in headerLines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if !key.isEmpty {
                    headers[key] = value
                }
            }
            return SubscriptionFetchResult(statusCode: code, headers: headers, body: bodyPart)
        }
    }

    private static func resolveAllIPs(host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &resPtr) == 0, let first = resPtr else {
            return []
        }
        defer { freeaddrinfo(first) }

        var ips: [String] = []
        var seen: Set<String> = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            let family = current.pointee.ai_family
            if family == AF_INET, let sa = current.pointee.ai_addr {
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                if inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let s = String(cString: buf)
                    if seen.insert(s).inserted { ips.append(s) }
                }
            } else if family == AF_INET6, let sa = current.pointee.ai_addr {
                var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                var addr = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                if inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                    let s = String(cString: buf)
                    if seen.insert(s).inserted { ips.append(s) }
                }
            }
            cursor = current.pointee.ai_next
        }
        return ips
    }
}
