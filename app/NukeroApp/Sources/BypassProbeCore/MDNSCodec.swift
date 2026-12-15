import Darwin
import Foundation

/// Pure mDNS (RFC 6762) QU-bit query builder and response record parser.
///
/// Contains only wire-format encoding/decoding without RFC1918 filtering policy
/// (which lives in `LanCore`), keeping `BypassProbeCore` acyclic and policy-free.
public enum MDNSCodec {
    public static let defaultServices: [String] = [
        "_services._dns-sd._udp.local",
        "_googlecast._tcp.local",
        "_airplay._tcp.local",
        "_companion-link._tcp.local",
        "_http._tcp.local",
        "_ssh._tcp.local",
        "_smb._tcp.local",
        "_ipp._tcp.local",
        "_adb._tcp.local",
        "_workstation._tcp.local",
    ]

    public struct ARecord: Equatable, Sendable {
        public let ip: String
        public let hostname: String

        public init(ip: String, hostname: String) {
            self.ip = ip
            self.hostname = hostname
        }
    }

    public struct ParsedResponse: Equatable, Sendable {
        public let aRecords: [ARecord]
        public let srvTargets: [String]

        public init(aRecords: [ARecord] = [], srvTargets: [String] = []) {
            self.aRecords = aRecords
            self.srvTargets = srvTargets
        }
    }

    /// Build a standard mDNS query packet with the QU bit (`0x8000`) set in QCLASS for unicast replies.
    public static func buildQUQuery(qnames: [String] = defaultServices, qtype: UInt16 = 12) -> Data {
        var packet = Data()
        // Header: ID=0, Flags=0x0000, QDCOUNT=qnames.count, AN=0, NS=0, AR=0
        appendUInt16BE(&packet, 0)
        appendUInt16BE(&packet, 0x0000)
        appendUInt16BE(&packet, UInt16(clamping: qnames.count))
        appendUInt16BE(&packet, 0)
        appendUInt16BE(&packet, 0)
        appendUInt16BE(&packet, 0)

        for name in qnames {
            let trimmed = name.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let labels = trimmed.split(separator: ".").filter { !$0.isEmpty }
            for label in labels {
                let bytes = Array(label.utf8)
                guard bytes.count <= 63 else { continue }
                packet.append(UInt8(bytes.count))
                packet.append(contentsOf: bytes)
            }
            packet.append(0)
            appendUInt16BE(&packet, qtype)
            appendUInt16BE(&packet, 0x8001) // QCLASS = IN (1) | QU (0x8000)
        }
        return packet
    }

    /// Decode a DNS NAME (handling RFC 1035 compression pointers, `hops < 32`) and return `(name, nextOffset)`.
    public static func readDNSName(packet: Data, offset: Int) throws -> (name: String, nextOffset: Int) {
        var labels: [String] = []
        var cur = offset
        var nextOffset: Int? = nil
        var hops = 0
        let n = packet.count

        guard cur >= 0 else {
            throw DNSCodec.DNSError.malformedName
        }

        while cur < n && hops < 32 {
            let length = packet[cur]
            if length == 0 {
                let end = nextOffset ?? (cur + 1)
                return (labels.joined(separator: "."), end)
            }
            if (length & 0xC0) == 0xC0 {
                if cur + 1 >= n {
                    throw DNSCodec.DNSError.truncatedPointer
                }
                if nextOffset == nil {
                    nextOffset = cur + 2
                }
                let ptr = (Int(length & 0x3F) << 8) | Int(packet[cur + 1])
                cur = ptr
                hops += 1
                continue
            }
            cur += 1
            let (labelEnd, overflow) = cur.addingReportingOverflow(Int(length))
            if overflow || labelEnd > n {
                throw DNSCodec.DNSError.malformedName
            }
            let slice = packet[cur..<labelEnd]
            labels.append(String(decoding: slice, as: UTF8.self))
            cur = labelEnd
            hops += 1
        }
        throw DNSCodec.DNSError.malformedName
    }

    /// Parse A records and SRV target hostnames from a raw mDNS response packet.
    /// Does not filter IPs by RFC1918; callers apply their own address policy.
    public static func parseResponse(packet: Data) -> ParsedResponse {
        guard packet.count >= 12 else { return ParsedResponse() }
        let flags = readUInt16BE(packet, at: 2)
        guard (flags & 0x8000) != 0 else { return ParsedResponse() }

        let qdcount = Int(readUInt16BE(packet, at: 4))
        let ancount = Int(readUInt16BE(packet, at: 6))
        let nscount = Int(readUInt16BE(packet, at: 8))
        let arcount = Int(readUInt16BE(packet, at: 10))

        var offset = 12
        for _ in 0..<qdcount {
            guard let afterName = try? DNSCodec.skipDNSName(packet: packet, offset: offset) else {
                return ParsedResponse()
            }
            let (nextOff, ov) = afterName.addingReportingOverflow(4)
            if ov || nextOff > packet.count {
                return ParsedResponse()
            }
            offset = nextOff
        }

        let totalRRs = ancount + nscount + arcount
        var aRecords: [ARecord] = []
        var srvTargets: [String] = []

        for _ in 0..<totalRRs {
            guard let (rrName, afterName) = try? readDNSName(packet: packet, offset: offset) else {
                break
            }
            offset = afterName
            let (hdrEnd, hdrOv) = offset.addingReportingOverflow(10)
            if hdrOv || hdrEnd > packet.count {
                break
            }
            let rtype = readUInt16BE(packet, at: offset)
            let rdlength = Int(readUInt16BE(packet, at: offset + 8))
            let rdataStart = hdrEnd
            let (rdataEnd, rdOv) = rdataStart.addingReportingOverflow(rdlength)
            if rdOv || rdataEnd > packet.count {
                break
            }
            offset = rdataEnd

            if rtype == 1 && rdlength == 4 {
                if let ipStr = formatIPv4(packet, at: rdataStart) {
                    let clean = stripLocalSuffix(rrName)
                    if !clean.isEmpty {
                        aRecords.append(ARecord(ip: ipStr, hostname: clean))
                    }
                }
            } else if rtype == 33 && rdlength >= 6 {
                if let (target, _) = try? readDNSName(packet: packet, offset: rdataStart + 6) {
                    let cleanTarget = stripLocalSuffix(target)
                    if !cleanTarget.isEmpty {
                        srvTargets.append(cleanTarget)
                    }
                }
            }
        }

        return ParsedResponse(aRecords: aRecords, srvTargets: srvTargets)
    }

    private static func stripLocalSuffix(_ raw: String) -> String {
        var clean = raw
        while clean.hasSuffix(".") {
            clean.removeLast()
        }
        if clean.lowercased().hasSuffix(".local") {
            clean = String(clean.dropLast(6))
        }
        return clean
    }

    private static func formatIPv4(_ data: Data, at offset: Int) -> String? {
        guard offset + 4 <= data.count else { return nil }
        var addr = in_addr()
        let b0 = UInt32(data[offset])
        let b1 = UInt32(data[offset + 1])
        let b2 = UInt32(data[offset + 2])
        let b3 = UInt32(data[offset + 3])
        addr.s_addr = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil else {
            return nil
        }
        return String(cString: buf)
    }

    private static func appendUInt16BE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func readUInt16BE(_ data: Data, at offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }
}
