import Foundation
import VPNGuardSchema

extension ServerProfile {
    /// One-line protocol summary: «AmneziaWG 3.1 · UDP», «WireGuard · UDP», «VLESS · XHTTP/TLS», «VLESS · Reality».
    public var protocolDisplay: String {
        if self.protocol.lowercased() == Self.wireGuardProtocol {
            return "WireGuard · UDP"
        }
        if isAmneziaWG {
            return "AmneziaWG 3.1 · UDP"
        }
        let proto = VGFormatters.formatProtocol(self.protocol)
        let transportKey = transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let securityKey = security.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var layers: [String] = []
        // Reality always rides on raw TCP, so naming the transport adds nothing.
        if !(securityKey == "reality" && (transportKey == "tcp" || transportKey == "raw" || transportKey.isEmpty)) {
            layers.append(VGFormatters.formatProtocol(transportKey.isEmpty ? "tcp" : transportKey))
        }
        if !securityKey.isEmpty, securityKey != "none" {
            layers.append(VGFormatters.formatProtocol(securityKey))
        }
        return layers.isEmpty ? proto : "\(proto) · \(layers.joined(separator: "/"))"
    }
}

extension ServerImportFormat {
    public var title: String {
        switch self {
        case .vless: return L("Ссылка VLESS")
        case .trojan: return L("Ссылка Trojan")
        case .vmess: return L("Ссылка VMess")
        case .shadowsocks: return L("Ссылка Shadowsocks")
        case .socks: return L("Прокси SOCKS5")
        case .httpProxy: return L("Прокси HTTP")
        case .hysteria2: return L("Ссылка Hysteria 2")
        case .amneziaKey: return L("Ключ Amnezia (vpn://)")
        case .amneziaWGConf: return L("Конфигурация WireGuard / AmneziaWG (.conf)")
        case .xrayJSON: return L("JSON-конфиг Xray")
        case .subscription: return L("Подписка (URL)")
        case .unknown: return L("Формат не распознан")
        }
    }

    /// Whether the text is worth sending: VLESS/JSON must pass the local preview,
    /// a `.conf` needs a `[Peer]` endpoint; `vpn://` keys and trojan/vmess/ss links are judged by the backend.
    public static func isSubmittable(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch detect(trimmed) {
        case .vless, .xrayJSON:
            if case .success = VlessPreviewParser.parse(uri: trimmed) { return true }
            return false
        case .amneziaWGConf:
            return AmneziaWGConfPreview.parse(trimmed) != nil
        case .amneziaKey:
            return trimmed.count > "vpn://".count
        case .trojan, .vmess, .shadowsocks, .socks, .httpProxy, .hysteria2:
            guard let scheme = trimmed.range(of: "://") else { return false }
            let body = trimmed[scheme.upperBound...]
            return !body.isEmpty && !body.contains(where: \.isWhitespace)
        case .subscription:
            guard !trimmed.contains(where: \.isWhitespace),
                  let url = URL(string: trimmed),
                  url.scheme?.lowercased() == "https",
                  let host = url.host, !host.isEmpty else { return false }
            return true
        case .unknown:
            return false
        }
    }
}

public enum VlessParseError: LocalizedError, Equatable {
    case invalid(String)

    public var errorDescription: String? {
        switch self {
        case .invalid(let msg): return msg
        }
    }
}

public enum VlessPreviewParser {
    public static func parse(uri: String) -> Result<VlessParsedPreview, VlessParseError> {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") {
            return parseJson(jsonString: trimmed)
        }
        guard trimmed.hasPrefix("vless://") else {
            return .failure(.invalid(L("Вставьте vless:// ссылку или JSON-конфиг сервера")))
        }

        // Split #remark
        let hashParts = trimmed.components(separatedBy: "#")
        let beforeHash = hashParts[0]
        let rawRemark = hashParts.count > 1 ? hashParts.dropFirst().joined(separator: "#") : ""
        let remark = rawRemark.removingPercentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // Split ?query
        let queryParts = beforeHash.components(separatedBy: "?")
        let mainPart = queryParts[0]
        let queryString = queryParts.count > 1 ? queryParts.dropFirst().joined(separator: "?") : ""

        // Parse query params
        var params: [String: String] = [:]
        for item in queryString.components(separatedBy: "&") {
            let pair = item.components(separatedBy: "=")
            if pair.count >= 2 {
                let key = pair[0].lowercased()
                let val = pair.dropFirst().joined(separator: "=").removingPercentEncoding ?? pair[1]
                params[key] = val
            }
        }

        // UUID & host:port
        guard mainPart.count > 8 else {
            return .failure(.invalid(L("Слишком короткая ссылка VLESS")))
        }
        let afterScheme = String(mainPart.dropFirst(8))
        let atParts = afterScheme.components(separatedBy: "@")
        guard atParts.count == 2 else {
            return .failure(.invalid(L("Отсутствует разделитель '@' между UUID и адресом")))
        }

        let uuidStr = atParts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard UUID(uuidString: uuidStr) != nil else {
            return .failure(.invalid(L("Некорректный UUID пользователя")))
        }

        let hostPortStr = atParts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        var host = ""
        var port = 443

        if hostPortStr.hasPrefix("[") {
            let closeBracket = hostPortStr.components(separatedBy: "]:")
            if closeBracket.count == 2 {
                host = String(closeBracket[0].dropFirst())
                guard let parsedPort = Int(closeBracket[1].trimmingCharacters(in: .whitespacesAndNewlines)),
                      (1...65535).contains(parsedPort) else {
                    return .failure(.invalid(L("Некорректный порт (допустимо 1–65535)")))
                }
                port = parsedPort
            } else {
                host = hostPortStr.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            }
        } else {
            let hpParts = hostPortStr.components(separatedBy: ":")
            host = hpParts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            if hpParts.count > 1 {
                guard let parsedPort = Int(hpParts[1].trimmingCharacters(in: .whitespacesAndNewlines)),
                      (1...65535).contains(parsedPort) else {
                    return .failure(.invalid(L("Некорректный порт (допустимо 1–65535)")))
                }
                port = parsedPort
            }
        }

        guard !host.isEmpty else {
            return .failure(.invalid(L("Адрес хоста не может быть пустым")))
        }

        let transport = (params["type"] ?? "tcp").lowercased()
        let security = (params["security"] ?? "none").lowercased()
        let sni = params["sni"] ?? params["servername"] ?? host
        let flow = params["flow"] ?? ""
        let insecureRequested = (security == "tls")
            && ["allowinsecure", "insecure"].contains { TLSPinning.isTruthy(params[$0] ?? "") }
        let pinned = (security == "tls") && ["pcs", "pinnedpeercertsha256"].contains { params[$0] != nil }
        let name = remark.isEmpty ? "\(host):\(port)" : remark

        if security == "reality" {
            guard let pbk = params["pbk"] ?? params["publickey"], !pbk.isEmpty else {
                return .failure(.invalid(L("Для Reality требуется публичный ключ (pbk)")))
            }
        }

        return .success(VlessParsedPreview(
            name: name,
            protocol: "vless",
            host: host,
            port: port,
            transport: transport,
            security: security,
            sni: sni,
            flow: flow,
            insecureRequested: insecureRequested,
            pinned: pinned
        ))
    }

    public static func parseJson(jsonString: String) -> Result<VlessParsedPreview, VlessParseError> {
        guard let data = jsonString.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(.invalid(L("Невалидный JSON формат")))
        }

        let name = (root["remarks"] as? String) ?? (root["name"] as? String) ?? L("Импортированный сервер")

        var outbounds = root["outbounds"] as? [[String: Any]] ?? []
        if outbounds.isEmpty, root["protocol"] != nil {
            outbounds = [root]
        }

        guard let proxyOut = outbounds.first(where: { out in
            let proto = (out["protocol"] as? String)?.lowercased() ?? ""
            let tag = (out["tag"] as? String)?.lowercased() ?? ""
            if proto == "freedom" || proto == "direct" || tag == "direct" { return false }
            return proto == "vless" || proto == "vmess" || proto == "trojan" || proto == "shadowsocks" || proto == "socks" || proto == "http" || tag == "proxy"
        }) else {
            return .failure(.invalid(L("Не найден outbound прокси (vless/vmess/trojan/shadowsocks)")))
        }

        let proto = ((proxyOut["protocol"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? "vless"
        var host = ""
        var rawPort: Any? = 443
        var flow = ""

        let settings = proxyOut["settings"] as? [String: Any] ?? [:]
        if let vnext = settings["vnext"] as? [[String: Any]], let firstV = vnext.first {
            host = (firstV["address"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            rawPort = firstV["port"] ?? 443
            if let users = firstV["users"] as? [[String: Any]], let u = users.first {
                flow = (u["flow"] as? String) ?? ""
            }
        } else if let servers = settings["servers"] as? [[String: Any]], let firstS = servers.first {
            host = (firstS["address"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            rawPort = firstS["port"] ?? 443
        }

        let parsedPort: Int?
        if let intPort = rawPort as? Int {
            parsedPort = intPort
        } else if let strPort = rawPort as? String {
            parsedPort = Int(strPort.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            parsedPort = nil
        }
        guard let port = parsedPort, (1...65535).contains(port) else {
            return .failure(.invalid(L("Некорректный порт (допустимо 1–65535)")))
        }

        guard !host.isEmpty else {
            return .failure(.invalid(L("В outbound отсутствует адрес сервера")))
        }

        let stream = proxyOut["streamSettings"] as? [String: Any] ?? [:]
        let transport = (stream["network"] as? String)?.lowercased() ?? "tcp"
        let security = (stream["security"] as? String)?.lowercased() ?? "none"

        var sni = host
        var insecureRequested = false
        var pinned = false
        if security == "reality", let r = stream["realitySettings"] as? [String: Any] {
            sni = (r["serverName"] as? String) ?? host
        } else if security == "tls", let t = stream["tlsSettings"] as? [String: Any] {
            sni = (t["serverName"] as? String) ?? host
            if let boolVal = t["allowInsecure"] as? Bool {
                insecureRequested = boolVal
            } else if let intVal = t["allowInsecure"] as? Int {
                insecureRequested = (intVal != 0)
            } else if let strVal = t["allowInsecure"] as? String {
                insecureRequested = TLSPinning.isTruthy(strVal)
            }
            pinned = (t["pinnedPeerCertSha256"] as? String)?.isEmpty == false
        }

        return .success(VlessParsedPreview(
            name: name,
            protocol: proto,
            host: host,
            port: port,
            transport: transport,
            security: security,
            sni: sni,
            flow: flow,
            insecureRequested: insecureRequested,
            pinned: pinned
        ))
    }
}
