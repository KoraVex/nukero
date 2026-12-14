import Darwin
import Foundation

/// RFC 1035 DNS A-record query builder and response parser matching `gid890_worker.py`.
public enum DNSCodec {
    public enum DNSError: Error, Equatable, CustomStringConvertible {
        case emptyHostname
        case invalidLabel
        case truncatedPointer
        case malformedName

        public var description: String {
            switch self {
            case .emptyHostname: return "Empty hostname"
            case .invalidLabel: return "Invalid DNS label"
            case .truncatedPointer: return "Truncated DNS compression pointer"
            case .malformedName: return "Malformed DNS name"
            }
        }
    }

    /// Build a standard RFC 1035 UDP DNS A-record query packet (RD=1, QTYPE=A, QCLASS=IN).
    public static func buildAQuery(hostname: String, txId: UInt16) throws -> Data {
        let labels: [[UInt8]]
        do {
            labels = try IDNA.encodeLabels(hostname)
        } catch IDNA.IDNAError.emptyHostname {
            throw DNSError.emptyHostname
        } catch {
            throw DNSError.invalidLabel
        }

        var packet = Data()
        packet.reserveCapacity(12 + hostname.utf8.count + 6)

        // Header: ID, Flags(0x0100 = RD), QDCOUNT=1, ANCOUNT=0, NSCOUNT=0, ARCOUNT=0
        appendUInt16BE(&packet, txId)
        appendUInt16BE(&packet, 0x0100)
        appendUInt16BE(&packet, 1)
        appendUInt16BE(&packet, 0)
        appendUInt16BE(&packet, 0)
        appendUInt16BE(&packet, 0)

        // QNAME
        for label in labels {
            guard (1...63).contains(label.count) else {
                throw DNSError.invalidLabel
            }
            packet.append(UInt8(label.count))
            packet.append(contentsOf: label)
        }
        packet.append(0)

        // QTYPE=A (1), QCLASS=IN (1)
        appendUInt16BE(&packet, 1)
        appendUInt16BE(&packet, 1)

        return packet
    }

    /// Advance past a DNS QNAME/NAME handling compression pointers safely (`hops < 32`).
    public static func skipDNSName(packet: Data, offset: Int) throws -> Int {
        var hops = 0
        var cur = offset
        let n = packet.count
        guard cur >= 0 else {
            throw DNSError.malformedName
        }
        while cur < n && hops < 32 {
            let length = packet[cur]
            if length == 0 {
                return cur + 1
            }
            let topBits = length & 0xC0
            if topBits == 0xC0 {
                if cur + 1 >= n {
                    throw DNSError.truncatedPointer
                }
                return cur + 2
            }
            if topBits != 0 {
                throw DNSError.malformedName
            }
            let (nextCur, overflow) = cur.addingReportingOverflow(1 + Int(length))
            if overflow || nextCur > n {
                throw DNSError.malformedName
            }
            cur = nextCur
            hops += 1
        }
        throw DNSError.malformedName
    }

    /// Parse deduplicated IPv4 A records from a raw DNS UDP response packet.
    public static func parseAResponse(packet: Data, expectedTxId: UInt16) -> [String] {
        guard packet.count >= 12 else { return [] }
        let txId = readUInt16BE(packet, at: 0)
        let flags = readUInt16BE(packet, at: 2)
        let qdcount = Int(readUInt16BE(packet, at: 4))
        let ancount = Int(readUInt16BE(packet, at: 6))

        guard txId == expectedTxId else { return [] }
        // RCODE (lower 4 bits) must be 0 (NOERROR).
        guard (flags & 0x000F) == 0 else { return [] }

        var offset = 12
        for _ in 0..<qdcount {
            guard let afterName = try? skipDNSName(packet: packet, offset: offset) else {
                return []
            }
            let (nextOff, ov) = afterName.addingReportingOverflow(4)
            if ov || nextOff > packet.count {
                return []
            }
            offset = nextOff
        }

        var ips: [String] = []
        for _ in 0..<ancount {
            guard let afterName = try? skipDNSName(packet: packet, offset: offset) else {
                break
            }
            offset = afterName
            let (hdrEnd, hdrOv) = offset.addingReportingOverflow(10)
            if hdrOv || hdrEnd > packet.count {
                break
            }
            let rtype = readUInt16BE(packet, at: offset)
            let rclass = readUInt16BE(packet, at: offset + 2)
            let rdlength = Int(readUInt16BE(packet, at: offset + 8))
            offset = hdrEnd
            let (rdataEnd, rdOv) = offset.addingReportingOverflow(rdlength)
            if rdOv || rdataEnd > packet.count {
                break
            }
            if rtype == 1 && rclass == 1 && rdlength == 4 {
                var addr = in_addr()
                let b0 = UInt32(packet[offset])
                let b1 = UInt32(packet[offset + 1])
                let b2 = UInt32(packet[offset + 2])
                let b3 = UInt32(packet[offset + 3])
                addr.s_addr = ((b0) | (b1 << 8) | (b2 << 16) | (b3 << 24))
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil {
                    let ipStr = String(cString: buf)
                    if !ips.contains(ipStr) {
                        ips.append(ipStr)
                    }
                }
            }
            offset = rdataEnd
        }

        return ips
    }

    private static func appendUInt16BE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func readUInt16BE(_ data: Data, at offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }
}
