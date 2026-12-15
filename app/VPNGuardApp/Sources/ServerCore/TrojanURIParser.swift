import BypassProbeCore
import Foundation
import VPNGuardSchema

/// `trojan://` URI parser.
public enum TrojanURIParser {
    public static func parse(_ uri: String, prober: BypassProbing? = nil) throws -> [String: JSONValue] {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = try ShareLinkParser.splitShareURI(trimmed, scheme: "trojan", label: "Trojan")
        let password = ShareLinkParser.percentUnquote(link.userinfo)
        guard !password.isEmpty else {
            throw ServerCoreError.message("Invalid Trojan URI: password is empty")
        }
        guard !ShareLinkParser.containsControlChars(password) else {
            throw ServerCoreError.message("Invalid Trojan URI: password contains control characters")
        }

        let (streamSettings, stream) = try ShareLinkParser.buildStreamSettings(
            getParam: link.getParam,
            host: link.host,
            label: "Trojan",
            defaultSecurity: "tls"
        )
        try ShareLinkParser.requireSupportedTransport(stream.transport, label: "Trojan")
        guard stream.security != "none" else {
            throw ServerCoreError.message("Trojan without TLS or Reality is not supported: the password would travel in plaintext")
        }

        let outbound: JSONValue = .object([
            "protocol": .string("trojan"),
            "settings": .object([
                "servers": .array([
                    .object([
                        "address": .string(link.host),
                        "port": .int(Int64(link.port)),
                        "password": .string(password),
                        "level": .int(8),
                    ]),
                ]),
            ]),
            "streamSettings": .object(streamSettings),
        ])

        var profile = try ServerProfileBuilder.parseXrayServerJSON(
            ["remarks": .string(link.remark), "outbounds": .array([outbound])],
            prober: prober
        )
        profile["rawUri"] = .string(trimmed)
        TLSVerification.applyFlags(stream.tlsOutcome, to: &profile)
        return profile
    }
}
