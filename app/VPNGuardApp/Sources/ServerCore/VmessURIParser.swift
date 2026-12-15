import BypassProbeCore
import Foundation
import VPNGuardSchema

/// `vmess://` URI parser (v2rayN base64 JSON + URL form).
public enum VmessURIParser {
    public static let supportedSecurities: [String] = ["auto", "aes-128-gcm", "chacha20-poly1305", "none", "zero"]

    private static func decodeV2RayN(_ payload: String) throws -> [String: JSONValue] {
        guard let rawData = ShadowsocksURIParser.strictBase64Decode(payload),
              let text = String(data: rawData, encoding: .utf8),
              let parsed = try? JSONValue.parse(string: text) else {
            throw ServerCoreError.message("Invalid VMess URI: expected base64-encoded JSON or uuid@host:port")
        }
        guard let obj = parsed.objectValue else {
            throw ServerCoreError.message("Invalid VMess URI: the decoded payload is not a JSON object")
        }
        return obj
    }

    private struct V2RayNParams {
        let host: String
        let port: Int
        let userId: String
        let security: String
        let alterId: Int
        let remark: String
        let getParam: ShareLinkParser.ParamGetter
    }

    private static func mapV2RayNParams(_ data: [String: JSONValue]) throws -> V2RayNParams {
        let get = ShareLinkParser.dictGetter(data)
        let host = get("add", "")
        guard !host.isEmpty else {
            throw ServerCoreError.message("Invalid VMess URI: host cannot be empty")
        }
        let port = try ShareLinkParser.parsePort(get("port", "443"), label: "VMess")
        let net = get("net", "tcp").lowercased()
        let headerType = get("type", "none").lowercased()
        let tlsVal = get("tls", "none").lowercased()

        var mapped: [String: String] = [
            "type": net,
            "security": tlsVal.isEmpty ? "none" : tlsVal,
            "sni": get("sni", ""),
            "host": get("host", ""),
            "path": get("path", ""),
            "alpn": get("alpn", ""),
            "fp": get("fp", ""),
            "pbk": get("pbk", ""),
            "sid": get("sid", ""),
            "spx": get("spx", ""),
            "allowInsecure": get("allowInsecure", get("skip-cert-verify", "")),
            "pcs": get("pcs", get("pinSHA256", "")),
            "vcn": get("vcn", ""),
        ]
        if net == "grpc" {
            mapped["serviceName"] = get("path", "")
            mapped["path"] = ""
            mapped["mode"] = (headerType == "multi") ? "multi" : "gun"
        } else if net == "xhttp" && !headerType.isEmpty && headerType != "none" {
            mapped["mode"] = headerType
        }
        if (net == "tcp" || net == "raw") && headerType == "http" {
            mapped["headerType"] = "http"
        }
        var filtered: [String: JSONValue] = [:]
        for (k, v) in mapped where !v.isEmpty {
            filtered[k] = .string(v)
        }

        let aidRaw = get("aid", "0")
        let aidStr = aidRaw.isEmpty ? "0" : aidRaw
        guard let alterId = Int(aidStr) else {
            throw ServerCoreError.message("Invalid VMess URI: alterId must be a number")
        }
        return V2RayNParams(
            host: host,
            port: port,
            userId: get("id", ""),
            security: get("scy", "auto"),
            alterId: alterId,
            remark: get("ps", ""),
            getParam: ShareLinkParser.dictGetter(filtered)
        )
    }

    public static func parse(_ uri: String, prober: BypassProbing? = nil) throws -> [String: JSONValue] {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("vmess://") else {
            throw ServerCoreError.message("Invalid URI scheme: must begin with 'vmess://'")
        }

        let afterScheme = String(trimmed.dropFirst(8))
        let beforeHash = afterScheme.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? afterScheme
        let body = beforeHash.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? beforeHash

        let host: String
        let port: Int
        let userId: String
        var security: String
        let alterId: Int
        var remark: String
        let getParam: ShareLinkParser.ParamGetter

        if body.contains("@") {
            let link = try ShareLinkParser.splitShareURI(trimmed, scheme: "vmess", label: "VMess")
            host = link.host
            port = link.port
            remark = link.remark
            getParam = link.getParam
            userId = ShareLinkParser.percentUnquote(link.userinfo).trimmingCharacters(in: .whitespacesAndNewlines)
            security = getParam("encryption", getParam("scy", "auto"))
            let rawAid = getParam("aid", getParam("alterId", "0"))
            let aidStr = rawAid.isEmpty ? "0" : rawAid
            guard let parsedAid = Int(aidStr) else {
                throw ServerCoreError.message("Invalid VMess URI: alterId must be a number")
            }
            alterId = parsedAid
        } else {
            let decoded = try decodeV2RayN(beforeHash)
            let p = try mapV2RayNParams(decoded)
            host = p.host
            port = p.port
            userId = p.userId
            security = p.security
            alterId = p.alterId
            remark = p.remark.isEmpty ? "\(host):\(port)" : p.remark
            getParam = p.getParam
        }

        guard ShareLinkParser.isValidUUID(userId) else {
            throw ServerCoreError.message("Invalid UUID in VMess URI")
        }
        guard alterId == 0 else {
            throw ServerCoreError.message(
                "VMess with alterId > 0 (legacy MD5 authentication) is not supported by Xray; ask the provider for an AEAD link (alterId 0)"
            )
        }
        security = security.lowercased()
        if security.isEmpty { security = "auto" }
        guard supportedSecurities.contains(security) else {
            throw ServerCoreError.message(
                "VMess encryption '\(security)' is not supported (expected one of: \(supportedSecurities.joined(separator: ", ")))"
            )
        }

        var (streamSettings, stream) = try ShareLinkParser.buildStreamSettings(
            getParam: getParam,
            host: host,
            label: "VMess"
        )
        try ShareLinkParser.requireSupportedTransport(stream.transport, label: "VMess")
        if (security == "none" || security == "zero") && stream.security == "none" {
            throw ServerCoreError.message("VMess without encryption needs TLS or Reality underneath; refusing a plaintext tunnel")
        }
        if stream.transport == "tcp" && getParam("headerType", "none").lowercased() == "http" {
            let httpPath = getParam("path", "/")
            streamSettings["tcpSettings"] = .object([
                "header": .object([
                    "type": .string("http"),
                    "request": .object([
                        "path": .array([.string(httpPath.isEmpty ? "/" : httpPath)]),
                        "headers": .object([
                            "Host": .array([.string(getParam("host", host))]),
                        ]),
                    ]),
                ]),
            ])
        }

        let outbound: JSONValue = .object([
            "protocol": .string("vmess"),
            "settings": .object([
                "vnext": .array([
                    .object([
                        "address": .string(host),
                        "port": .int(Int64(port)),
                        "users": .array([
                            .object([
                                "id": .string(userId),
                                "alterId": .int(0),
                                "security": .string(security),
                                "level": .int(8),
                            ]),
                        ]),
                    ]),
                ]),
            ]),
            "streamSettings": .object(streamSettings),
        ])

        var profile = try ServerProfileBuilder.parseXrayServerJSON(
            ["remarks": .string(remark), "outbounds": .array([outbound])],
            prober: prober
        )
        profile["rawUri"] = .string(trimmed)
        TLSVerification.applyFlags(stream.tlsOutcome, to: &profile)
        return profile
    }
}
