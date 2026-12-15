import Darwin
import Foundation

/// Last-line filter for text that leaves the Mac (support report, feedback, crash/error digests):
/// every IPv4/IPv6 literal that is not private/loopback/link-local/unspecified becomes `<ip>`.
/// Documentation ranges (203.0.113.0/24, 2001:db8::/32) are masked like any other public address.
public enum PublicIPMasker {
    private static let v4 = try? NSRegularExpression(pattern: #"(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?![\d.]*\d)"#)
    private static let v6 = try? NSRegularExpression(pattern: #"(?<![0-9A-Fa-f:])(?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}(?![0-9A-Fa-f:])"#)

    public static let placeholder = "<ip>"

    public static func isKeptIPv4(_ s: String) -> Bool {
        var a = in_addr()
        guard inet_pton(AF_INET, s, &a) == 1 else { return true } // not an address: leave alone
        let v = UInt32(bigEndian: a.s_addr)
        let o1 = Int(v >> 24), o2 = Int((v >> 16) & 0xff)
        if o1 == 0 || o1 == 10 || o1 == 127 { return true }
        if o1 == 169 && o2 == 254 { return true }
        if o1 == 172 && (16...31).contains(o2) { return true }
        if o1 == 192 && o2 == 168 { return true }
        if v == 0xFFFF_FFFF { return true }
        return false
    }

    public static func isKeptIPv6(_ s: String) -> Bool {
        var a = in6_addr()
        guard inet_pton(AF_INET6, s, &a) == 1 else { return true } // time, MAC, ratio…: not an address
        let b = withUnsafeBytes(of: a) { Array($0) }
        if b.allSatisfy({ $0 == 0 }) { return true }                       // ::
        if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return true } // ::1
        if b[0] == 0xfe && (b[1] & 0xc0) == 0x80 { return true }           // fe80::/10
        if (b[0] & 0xfe) == 0xfc { return true }                           // fc00::/7 (ULA)
        return false
    }

    public static func mask(_ text: String) -> String {
        var out = text
        for (regex, keep) in [(v4, isKeptIPv4), (v6, isKeptIPv6)] as [(NSRegularExpression?, (String) -> Bool)] {
            guard let regex else { continue }
            let ns = out as NSString
            let matches = regex.matches(in: out, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() {
                let literal = ns.substring(with: m.range)
                if !keep(literal) {
                    out = (out as NSString).replacingCharacters(in: m.range, with: placeholder)
                }
            }
        }
        return out
    }
}
