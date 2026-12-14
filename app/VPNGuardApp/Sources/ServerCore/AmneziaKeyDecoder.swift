import CZlib
import Foundation
import VPNGuardSchema

/// Decoder/encoder for Amnezia `vpn://` share keys (Qt `qCompress` = 4-byte BE length + zlib stream).
/// Matches `src/vpnguard_core/amnezia_key.py` 1:1. Errors never quote key material.
public enum AmneziaKeyDecoder {
    public static let prefix = "vpn://"
    public static let maxDecodedBytes = 1024 * 1024
    public static let defaultPrimaryDNS = "1.1.1.1"
    public static let defaultSecondaryDNS = "1.0.0.1"

    private static let awgContainerPrefixes = ["amnezia-awg", "amnezia-wireguard"]
    private static let xrayContainerPrefixes = ["amnezia-xray"]

    public struct ExtractedConfig: Equatable {
        public let kind: String // "awg" or "xray"
        public let container: String
        public let name: String
        public let awgText: String?
        public let xrayJSON: [String: JSONValue]?
        public let skipped: [String]
        public let dnsSubstitutions: [String: String]
    }

    /// Decode unpadded base64url (ignoring whitespace, matching `amnezia_key.py::_b64url_decode`).
    private static func b64urlDecode(_ payload: String) throws -> Data {
        let compact = payload.components(separatedBy: .whitespacesAndNewlines).joined()
        guard let data = ShadowsocksURIParser.strictBase64Decode(compact) else {
            throw ServerCoreError.message("vpn:// key is not valid base64url")
        }
        return data
    }

    /// Bounded RFC 1950 zlib inflate capped at `maxDecodedBytes` (1 MiB) using `CZlib` (`inflateInit_`).
    private static func inflateBounded(_ data: Data) throws -> Data {
        guard !data.isEmpty else {
            throw ServerCoreError.message("vpn:// key payload is not a valid compressed document")
        }

        var stream = z_stream()
        let initRc = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initRc == Z_OK else {
            throw ServerCoreError.message("vpn:// key payload is not a valid compressed document")
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 16 * 1024
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        let inflateStatus: Int32 = data.withUnsafeBytes { rawIn -> Int32 in
            guard let inBase = rawIn.bindMemory(to: Bytef.self).baseAddress else {
                return Z_DATA_ERROR
            }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: inBase)
            stream.avail_in = uInt(data.count)

            while true {
                let status: Int32 = chunk.withUnsafeMutableBufferPointer { outBuf in
                    stream.next_out = outBuf.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    if output.count + produced > maxDecodedBytes {
                        return Z_BUF_ERROR
                    }
                    output.append(contentsOf: chunk[0..<produced])
                }
                if status == Z_STREAM_END {
                    return Z_STREAM_END
                }
                if status != Z_OK {
                    return status
                }
                if stream.avail_in == 0 && produced == 0 {
                    return Z_DATA_ERROR
                }
            }
        }

        if inflateStatus == Z_BUF_ERROR && output.count >= maxDecodedBytes {
            throw ServerCoreError.message("vpn:// key payload exceeds the 1 MiB limit")
        }
        if inflateStatus != Z_STREAM_END {
            if output.count > maxDecodedBytes {
                throw ServerCoreError.message("vpn:// key payload exceeds the 1 MiB limit")
            }
            throw ServerCoreError.message("vpn:// key payload is not a valid compressed document")
        }
        if output.count > maxDecodedBytes || stream.avail_in > 0 {
            throw ServerCoreError.message("vpn:// key payload exceeds the 1 MiB limit")
        }
        return output
    }

    private static func deflateZlib(_ data: Data) throws -> Data {
        var stream = z_stream()
        let initRc = deflateInit_(&stream, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initRc == Z_OK else {
            throw ServerCoreError.message("Failed to initialize zlib compressor")
        }
        defer { deflateEnd(&stream) }

        var output = Data()
        let chunkSize = 16 * 1024
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        let status: Int32 = data.withUnsafeBytes { rawIn -> Int32 in
            if let inBase = rawIn.bindMemory(to: Bytef.self).baseAddress {
                stream.next_in = UnsafeMutablePointer<Bytef>(mutating: inBase)
                stream.avail_in = uInt(data.count)
            } else {
                stream.next_in = nil
                stream.avail_in = 0
            }
            while true {
                let rc: Int32 = chunk.withUnsafeMutableBufferPointer { outBuf in
                    stream.next_out = outBuf.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return deflate(&stream, Z_FINISH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    output.append(contentsOf: chunk[0..<produced])
                }
                if rc == Z_STREAM_END {
                    return Z_STREAM_END
                }
                if rc != Z_OK {
                    return rc
                }
            }
        }

        guard status == Z_STREAM_END else {
            throw ServerCoreError.message("Failed compressing vpn:// payload")
        }
        return output
    }

    /// Decode a `vpn://` key into its top-level JSON object.
    public static func decodeDocument(_ key: String) throws -> [String: JSONValue] {
        let text = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix(prefix) else {
            throw ServerCoreError.message("Not a vpn:// key")
        }
        let raw = try b64urlDecode(String(text.dropFirst(prefix.count)))
        let body: Data
        if let first = raw.first, first == UInt8(ascii: "{") || first == UInt8(ascii: "[") {
            guard raw.count <= maxDecodedBytes else {
                throw ServerCoreError.message("vpn:// key payload exceeds the 1 MiB limit")
            }
            body = raw
        } else {
            guard raw.count >= 5 else {
                throw ServerCoreError.message("vpn:// key payload is truncated")
            }
            let b0 = UInt32(raw[raw.startIndex])
            let b1 = UInt32(raw[raw.startIndex + 1])
            let b2 = UInt32(raw[raw.startIndex + 2])
            let b3 = UInt32(raw[raw.startIndex + 3])
            let declared = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
            guard declared <= UInt32(maxDecodedBytes) else {
                throw ServerCoreError.message("vpn:// key payload exceeds the 1 MiB limit")
            }
            body = try inflateBounded(raw.subdata(in: 4..<raw.count))
        }

        guard let utf8 = String(data: body, encoding: .utf8),
              let parsed = try? JSONValue.parse(string: utf8) else {
            throw ServerCoreError.message("vpn:// key payload is not a JSON document")
        }
        guard let obj = parsed.objectValue else {
            throw ServerCoreError.message("vpn:// key payload is not a JSON object")
        }
        return obj
    }

    private static func containerKind(_ name: String) -> String? {
        let lowered = name.lowercased()
        if awgContainerPrefixes.contains(where: { lowered.hasPrefix($0) }) {
            return "awg"
        }
        if xrayContainerPrefixes.contains(where: { lowered.hasPrefix($0) }) {
            return "xray"
        }
        return nil
    }

    private static func lastConfig(of container: [String: JSONValue]) throws -> [String: JSONValue]? {
        for key in container.keys.sorted() {
            if key == "container" { continue }
            guard let block = container[key]?.objectValue else { continue }
            if let lastStr = block["last_config"]?.stringValue {
                guard let parsed = try? JSONValue.parse(string: lastStr) else {
                    throw ServerCoreError.message("vpn:// key has a malformed last_config")
                }
                if let obj = parsed.objectValue {
                    return obj
                }
            } else if let lastObj = block["last_config"]?.objectValue {
                return lastObj
            }
        }
        return nil
    }

    /// Pick the best config from a `vpn://` key (preferring AmneziaWG over Xray, then `defaultContainer`).
    public static func extractConfig(_ key: String) throws -> ExtractedConfig {
        let doc = try decodeDocument(key)
        guard let containers = doc["containers"]?.arrayValue, !containers.isEmpty else {
            throw ServerCoreError.message("vpn:// key contains no server containers")
        }

        struct Candidate {
            let kind: String
            let name: String
            let container: [String: JSONValue]
            let index: Int
        }

        var candidates: [Candidate] = []
        var names: [String] = []
        for (idx, item) in containers.enumerated() {
            guard let container = item.objectValue else { continue }
            let name = container["container"]?.stringValue ?? ""
            names.append(name.isEmpty ? "unknown" : name)
            if let kind = containerKind(name) {
                candidates.append(Candidate(kind: kind, name: name, container: container, index: idx))
            }
        }

        guard !candidates.isEmpty else {
            let listed = Array(Set(names)).sorted().joined(separator: ", ")
            throw ServerCoreError.message(
                "vpn:// key has no supported container (found: \(listed.isEmpty ? "none" : listed)); AmneziaWG or Xray is required"
            )
        }

        let defaultContainer = doc["defaultContainer"]?.stringValue ?? ""
        candidates.sort { lhs, rhs in
            let lAwg = (lhs.kind == "awg") ? 0 : 1
            let rAwg = (rhs.kind == "awg") ? 0 : 1
            if lAwg != rAwg { return lAwg < rAwg }
            let lDef = (lhs.name == defaultContainer) ? 0 : 1
            let rDef = (rhs.name == defaultContainer) ? 0 : 1
            if lDef != rDef { return lDef < rDef }
            return lhs.index < rhs.index
        }

        let chosen = candidates[0]
        guard let last = try lastConfig(of: chosen.container) else {
            throw ServerCoreError.message("vpn:// container '\(chosen.name)' carries no client config")
        }

        let dns1Raw = doc["dns1"]?.stringValue ?? ""
        let dns2Raw = doc["dns2"]?.stringValue ?? ""
        let primary = dns1Raw.isEmpty ? defaultPrimaryDNS : dns1Raw
        let secondary = dns2Raw.isEmpty ? defaultSecondaryDNS : dns2Raw

        var awgText: String? = nil
        var xrayJSON: [String: JSONValue]? = nil
        if chosen.kind == "awg" {
            guard let cfg = last["config"]?.stringValue, !cfg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ServerCoreError.message("vpn:// container '\(chosen.name)' has no AmneziaWG config")
            }
            awgText = cfg
        } else {
            xrayJSON = last
        }

        let descRaw = doc["description"]?.stringValue
        let nameRaw = doc["name"]?.stringValue
        let description: String
        if let d = descRaw, !d.isEmpty {
            description = d.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let n = nameRaw, !n.isEmpty {
            description = n.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            description = ""
        }

        return ExtractedConfig(
            kind: chosen.kind,
            container: chosen.name,
            name: description,
            awgText: awgText,
            xrayJSON: xrayJSON,
            skipped: names.filter { $0 != chosen.name },
            dnsSubstitutions: ["$PRIMARY_DNS": primary, "$SECONDARY_DNS": secondary]
        )
    }

    /// Encode a JSON document into a `vpn://` key (used by tests and fixtures).
    public static func encodeKey(_ document: [String: JSONValue], compress: Bool = true) throws -> String {
        let jsonBody = try JSONValue.object(document).encodeData(pretty: false, sortedKeys: true)
        let payload: Data
        if compress {
            let compressed = try deflateZlib(jsonBody)
            var lenBE = UInt32(jsonBody.count).bigEndian
            var combined = Data(bytes: &lenBE, count: 4)
            combined.append(compressed)
            payload = combined
        } else {
            payload = jsonBody
        }
        let b64 = payload.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return prefix + b64
    }
}
