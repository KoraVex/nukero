import SwiftUI
import AppKit

// MARK: - Formatters & Sanitizers
public enum VGFormatters {
    public static func formatPID(_ pid: Int?) -> String {
        guard let pid else { return "—" }
        return String(pid)
    }

    public static func formatProtocol(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "vless": return "VLESS"
        case "vmess": return "VMess"
        case "trojan": return "Trojan"
        case "shadowsocks": return "Shadowsocks"
        case "socks", "socks5": return "SOCKS5"
        case "http": return "HTTP"
        case "hysteria", "hysteria2", "hy2": return "Hysteria 2"
        case "wireguard": return "WireGuard"
        case "amneziawg": return "AmneziaWG"
        case "httpupgrade": return "HTTPUpgrade"
        case "xhttp": return "XHTTP"
        case "tls": return "TLS"
        case "reality": return "Reality"
        case "doh": return "DoH"
        case "quic": return "QUIC"
        case "tcp": return "TCP"
        case "ws", "websocket": return "WS"
        case "grpc": return "gRPC"
        case "xtls-rprx-vision": return "Vision"
        case "": return "—"
        default: return raw.uppercased()
        }
    }

    /// «12 с назад», «3 мин назад», «2 ч назад»; negative ages (clock skew) read as «только что».
    public static func formatAgeAgo(seconds: Int) -> String {
        if seconds < 1 { return L("только что") }
        if seconds < 60 { return L("%@ с назад", "\(seconds)") }
        if seconds < 3600 { return L("%@ мин назад", "\(seconds / 60)") }
        return L("%@ ч назад", "\(seconds / 3600)")
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        let b = max(0, bytes)
        if b < 1024 {
            return L("%@ Б", "\(b)")
        }
        let kb = Double(b) / 1024.0
        if kb < 1024.0 {
            return String(format: L("%.1f КБ"), kb)
        }
        let mb = kb / 1024.0
        if mb < 1024.0 {
            return String(format: L("%.1f МБ"), mb)
        }
        let gb = mb / 1024.0
        return String(format: L("%.2f ГБ"), gb)
    }

    public static func formatSpeed(_ bytesPerSec: Int64) -> String {
        let b = max(0, bytesPerSec)
        if b == 0 {
            return L("0 Б/с")
        }
        return L("%@/с", "\(formatBytes(b))")
    }

    /// Megabits per second with one decimal (`51.9`) for the Overview's speed tiles.
    public static func formatMbps(_ bytesPerSec: Int64) -> String {
        String(format: "%.1f", Double(max(0, bytesPerSec)) * 8 / 1_000_000)
    }

    /// Compact ASCII speed string for the menu bar (e.g. `0K`, `42K`, `3.2M`).
    public static func formatSpeedCompact(_ bytesPerSec: Int64) -> String {
        let b = max(0, bytesPerSec)
        if b < 1024 { return "\(b)B" }
        let kb = Double(b) / 1024.0
        if kb < 1024.0 { return String(format: "%.0fK", kb) }
        let mb = kb / 1024.0
        if mb < 1024.0 { return String(format: "%.1fM", mb) }
        return String(format: "%.1fG", mb / 1024.0)
    }

    public static func stripANSI(_ text: String) -> String {
        text.replacingOccurrences(
            of: "\u{001B}\\[[0-9;]*[A-Za-z]",
            with: "",
            options: .regularExpression
        )
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public static func formatLocalTimeFromISO(_ isoString: String) -> String {
        guard let date = isoFractional.date(from: isoString) ?? isoStandard.date(from: isoString) else {
            return isoString
        }
        return formatLocalTime(date)
    }

    private static let localTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = L10n.locale
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    public static func formatLocalTime(_ date: Date) -> String {
        localTimeFormatter.string(from: date)
    }

    public static func formatCountdown(until endDate: Date, now: Date = Date()) -> String? {
        let remaining = Int(ceil(endDate.timeIntervalSince(now)))
        guard remaining > 0 else { return nil }
        let mins = remaining / 60
        let secs = remaining % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    /// Elapsed time as `H:MM:SS` (or `MM:SS` under an hour) for the protection session clock.
    public static func formatElapsed(since start: Date, now: Date = Date()) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        let h = total / 3600, m = (total / 60) % 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    /// Converts raw ANSI log text into clean AttributedString with semantic level highlighting
    public static func attributedLogs(from raw: String, searchQuery: String = "") -> AttributedString {
        let cleaned = stripANSI(raw)
        let lines = cleaned.components(separatedBy: .newlines)
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = AttributedString()

        for (idx, line) in lines.enumerated() {
            var attrLine = AttributedString(line)
            attrLine.font = VGTokens.Typography.logLine

            let upper = line.uppercased()
            if upper.contains("ERROR") || upper.contains("FATAL") || upper.contains("FAIL") {
                attrLine.foregroundColor = VGTokens.Colors.statusDanger
            } else if upper.contains("WARN") {
                attrLine.foregroundColor = VGTokens.Colors.statusWarning
            } else if upper.contains("DEBUG") {
                attrLine.foregroundColor = .secondary
            } else {
                attrLine.foregroundColor = .primary
            }

            if !trimmedQuery.isEmpty {
                var searchStart = attrLine.startIndex
                while searchStart < attrLine.endIndex,
                      let range = attrLine[searchStart...].range(of: trimmedQuery, options: .caseInsensitive) {
                    attrLine[range].backgroundColor = VGTokens.Colors.statusWarning.opacity(0.28)
                    searchStart = range.upperBound
                }
            }

            result.append(attrLine)
            if idx < lines.count - 1 {
                result.append(AttributedString("\n"))
            }
        }
        return result
    }
}
