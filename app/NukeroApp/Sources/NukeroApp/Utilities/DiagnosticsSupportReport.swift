import Foundation
import NukeroSchema

/// Builds a sanitized, support-ready Markdown diagnostic report.
/// Strips `clashApiSecret`, all share/subscription secrets via `SecretRedactor`,
/// masks every server host/address/resolved IP as `<server-N>`, and masks local
/// physical interface IPs and Wi-Fi SSIDs.
public enum DiagnosticsSupportReport {
    public struct Input {
        public let appVersion: String
        public let macOSVersion: String
        public let architecture: String
        public let transportKind: String
        public let generatedAt: String
        public let isProtectionActive: Bool
        public let status: SystemStatus
        public let servers: [ServerProfile]
        public let auditReport: AuditReport?
        public let logsSnapshot: DiagnosticsLogsSnapshot?
        public let extraSensitiveTokens: [String]

        public init(
            appVersion: String,
            macOSVersion: String,
            architecture: String,
            transportKind: String,
            generatedAt: String,
            isProtectionActive: Bool,
            status: SystemStatus,
            servers: [ServerProfile],
            auditReport: AuditReport?,
            logsSnapshot: DiagnosticsLogsSnapshot?,
            extraSensitiveTokens: [String] = []
        ) {
            self.appVersion = appVersion
            self.macOSVersion = macOSVersion
            self.architecture = architecture
            self.transportKind = transportKind
            self.generatedAt = generatedAt
            self.isProtectionActive = isProtectionActive
            self.status = status
            self.servers = servers
            self.auditReport = auditReport
            self.logsSnapshot = logsSnapshot
            self.extraSensitiveTokens = extraSensitiveTokens
        }
    }

    private static let localInetRegex = try? NSRegularExpression(
        pattern: #"\binet\s+(?:10\.\d{1,3}\.\d{1,3}\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3})\b"#,
        options: []
    )
    private static let ssidRegex = try? NSRegularExpression(
        pattern: #"(?i)(\bSSID\s*[:=]\s*)[^\r\n]+"#,
        options: []
    )

    public static func build(_ input: Input) -> String {
        // Map every distinct server host/address/resolved IP to a stable `<server-N>` placeholder.
        var serverAliases: [(literal: String, alias: String)] = []
        var seenLiterals: Set<String> = []
        var serverIndex = 0

        func registerServerAddress(_ raw: String?, alias: String) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  trimmed != "127.0.0.1",
                  trimmed != "localhost",
                  !seenLiterals.contains(trimmed) else { return }
            seenLiterals.insert(trimmed)
            serverAliases.append((trimmed, alias))
        }

        for server in input.servers {
            serverIndex += 1
            let alias = "<server-\(serverIndex)>"
            registerServerAddress(server.name, alias: alias)
            registerServerAddress(server.host, alias: alias)
            registerServerAddress(server.sni, alias: alias)
        }
        registerServerAddress(input.status.activeServerName, alias: "<server>")
        if let relayIp = input.status.relayIp, !relayIp.isEmpty {
            let alias = serverAliases.first?.alias ?? "<server-1>"
            registerServerAddress(relayIp, alias: alias)
        }
        if let exitIp = input.status.exitIp, !exitIp.isEmpty, !seenLiterals.contains(exitIp) {
            serverIndex += 1
            registerServerAddress(exitIp, alias: "<server-\(serverIndex)>")
        }

        // Longest literals first so hostnames/IPs are never partially replaced.
        serverAliases.sort { $0.literal.count > $1.literal.count }

        var extraSecrets: [String] = input.extraSensitiveTokens
        if let clashSecret = input.status.clashApiSecret, !clashSecret.isEmpty {
            extraSecrets.append(clashSecret)
        }

        // Summarize servers strictly by count and protocol (never names, hosts, or URLs).
        var protocolCounts: [String: Int] = [:]
        for srv in input.servers {
            let key = srv.protocol.lowercased()
            protocolCounts[key, default: 0] += 1
        }
        let protocolSummary = protocolCounts
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ", ")

        let status = input.status
        let upstream = status.upstreamProcess

        var lines: [String] = []
        lines.append("# Nukero Support Report")
        lines.append("")
        lines.append("## Environment")
        lines.append("- **Nukero.app:** \(input.appVersion)")
        lines.append("- **macOS:** \(input.macOSVersion)")
        lines.append("- **Architecture:** \(input.architecture)")
        lines.append("- **Backend Transport:** \(input.transportKind)")
        lines.append("- **Generated:** \(input.generatedAt)")
        lines.append("")

        lines.append("## System Status (Sanitized)")
        lines.append("- **Protection Active:** \(input.isProtectionActive)")
        lines.append("- **PF Enabled:** \(status.pfEnabled) (Rules: \(status.pfRulesCount), Blocked packets: \(status.pfBlockedPackets))")
        lines.append("- **Upstream Engine:** \(status.upstream?.summary ?? status.upstreamEngine.title), running=\(upstream.running), pid=\(upstream.pid.map(String.init) ?? "none")")
        lines.append("- **Xray:** running=\(status.xrayRunning.running), pid=\(status.xrayRunning.pid.map(String.init) ?? "none")")
        lines.append("- **sing-box:** running=\(status.singboxRunning.running), pid=\(status.singboxRunning.pid.map(String.init) ?? "none"), utun=\(status.utunInterface ?? "none")")
        lines.append("- **Captive Pause:** \(status.captivePauseActive == true ? "active" : "inactive")")
        lines.append("- **Configured Servers:** \(input.servers.count)\(protocolSummary.isEmpty ? "" : " (\(protocolSummary))")")
        if let relayIp = status.relayIp, !relayIp.isEmpty {
            lines.append("- **Active Relay Endpoint:** \(relayIp)")
        }
        lines.append("")

        if let report = input.auditReport {
            lines.append("## \(report.total)-Point Leak Audit (\(report.passedCount)/\(report.total))")
            for item in report.tests {
                // Structured status only: free-form details may carry addresses and are never exported.
                lines.append("- [\(item.passed ? "x" : " ")] **\(item.name)** — \(item.status.rawValue.uppercased())")
            }
            lines.append("")
        }

        if let snap = input.logsSnapshot {
            lines.append("## sing-box Log (tail)")
            lines.append("```")
            lines.append(snap.logs.singbox)
            lines.append("```")
            lines.append("")
            lines.append("## Xray Log (tail)")
            lines.append("```")
            lines.append(snap.logs.xray)
            lines.append("```")
            lines.append("")
            if let awgLog = snap.logs.awg, !awgLog.isEmpty {
                lines.append("## AmneziaWG Log (tail)")
                lines.append("```")
                lines.append(awgLog)
                lines.append("```")
                lines.append("")
            }
            lines.append("## PF / Boot Log (tail)")
            lines.append("```")
            lines.append(snap.logs.pf)
            lines.append("```")
            lines.append("")
            if let netwatchLog = snap.logs.netwatch, !netwatchLog.isEmpty {
                lines.append("## NetWatch Log (tail)")
                lines.append("```")
                lines.append(netwatchLog)
                lines.append("```")
                lines.append("")
            }
            lines.append("## PF Rules")
            lines.append("```")
            lines.append(snap.system.pfRules)
            lines.append("```")
            lines.append("")
            lines.append("## utun99")
            lines.append("```")
            lines.append(snap.system.utun)
            lines.append("```")
            lines.append("")
            lines.append("## DNS (scutil --dns)")
            lines.append("```")
            lines.append(snap.system.dns)
            lines.append("```")
        }

        // 0. Terminal colour codes from sing-box make the log unreadable for a human reader.
        var output = LogParser.stripANSI(lines.joined(separator: "\n"))

        // 1. Redact all known secret patterns + clashApiSecret + extra tokens
        output = SecretRedactor.redact(output, extraSecrets: extraSecrets)

        // 2. Mask every server host / address / resolved IP with `<server-N>`
        for entry in serverAliases {
            output = output.replacingOccurrences(of: entry.literal, with: entry.alias, options: [.literal, .caseInsensitive])
        }

        // 3. Mask local physical interface RFC1918 IPs and SSIDs
        guard let localInetRegex, let ssidRegex else { return "# Nukero Support Report" }
        do {
            let range = NSRange(location: 0, length: (output as NSString).length)
            output = localInetRegex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "inet <local-ip>")
        }
        do {
            let range = NSRange(location: 0, length: (output as NSString).length)
            output = ssidRegex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "$1<redacted-ssid>")
        }

        // DNS and peer addresses also occur without an "inet" prefix.
        output = output.replacingOccurrences(
            of: #"\b(?:10|172\.(?:1[6-9]|2\d|3[01])|192\.168)\.(?:\d{1,3}\.){1,2}\d{1,3}\b"#,
            with: "<local-ip>", options: .regularExpression)
        output = output.replacingOccurrences(
            of: #"(?i)/Users/[^/\r\n]+"#, with: "~", options: .regularExpression)

        // 4. Final pass: any remaining public IPv4/IPv6 literal, wherever it came from
        return PublicIPMasker.mask(output)
    }

    public static func defaultFilename(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return "nukero-support-\(formatter.string(from: date)).md"
    }
}
