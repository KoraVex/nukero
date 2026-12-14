import CoreRuntime
import Darwin
import Foundation
import LanCore
import StateCore
import SysNetCore
import VPNGuardSchema

/// Validated launch plan produced by `SandboxRunner.prepareRun` / `prepareShell`.
public struct SandboxLaunchPlan: Equatable, Sendable {
    public let helperPath: String
    public let argv: [String]
    public let extraEnv: [String: String]
    public let infoMessages: [String]

    public init(helperPath: String, argv: [String], extraEnv: [String: String] = [:], infoMessages: [String] = []) {
        self.helperPath = helperPath
        self.argv = argv
        self.extraEnv = extraEnv
        self.infoMessages = infoMessages
    }
}

public enum SandboxError: Error, Equatable, CustomStringConvertible {
    case message(String)

    public var description: String {
        if case .message(let text) = self { return text }
        return "Sandbox error"
    }
}

/// Fail-closed GID 888 sandbox runner (`vpnguard run`, `shell`, `watch`).
/// Matches `src/vpnguard_core/sandbox.py` 1:1.
public enum SandboxRunner {
    public typealias PortChecker = (_ host: String, _ port: Int, _ timeout: TimeInterval) -> Bool
    public typealias SleepFn = (_ seconds: TimeInterval) -> Void

    public static let lanAllowMaxFileBytes = 4096
    public static let lanAllowVarDBFallbackPath = "/var/db/vpnguard/gid888_lan_allow.txt"

    /// Safely read single RFC1918 IPv4 hosts from `gid888_lan_allow.txt`.
    /// Enforces `O_NOFOLLOW`, regular file, root ownership (when `requireRootOwner` is true),
    /// non-writable by group/other (`mode & 0o022 == 0`), and size `<= 4096` bytes.
    public static func readValidatedLanAllowIPs(
        txtPath: String? = nil,
        paths: VPNGuardPaths = .system,
        requireRootOwner: Bool = true
    ) -> [String] {
        let candidates: [String] = txtPath.map { [$0] } ?? [paths.lanAllowTxtPath, lanAllowVarDBFallbackPath]
        var target: String? = nil
        for cand in candidates where !cand.isEmpty {
            var st = stat()
            if lstat(cand, &st) == 0 {
                target = cand
                break
            }
        }
        guard let target else { return [] }

        let fd = open(target, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { return [] }
        let isReg = (st.st_mode & S_IFMT) == S_IFREG
        if !isReg
            || (requireRootOwner && st.st_uid != 0)
            || (st.st_mode & 0o022) != 0
            || st.st_size <= 0
            || st.st_size > Int64(lanAllowMaxFileBytes) {
            return []
        }

        var data = Data()
        var buf = [UInt8](repeating: 0, count: lanAllowMaxFileBytes + 1)
        while data.count <= lanAllowMaxFileBytes {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, min(raw.count, lanAllowMaxFileBytes + 1 - data.count))
            }
            if n > 0 {
                data.append(contentsOf: buf[0..<n])
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return []
            }
        }
        guard data.count <= lanAllowMaxFileBytes else { return [] }

        let text = String(decoding: data, as: UTF8.self)
        var allowed: [String] = []
        var seen = Set<String>()
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, line.count < 64 else { continue }
            guard let canon = try? LanAllowStore.validateRFC1918HostIP(line) else { continue }
            if seen.insert(canon).inserted {
                allowed.append(canon)
            }
        }
        return allowed
    }

    /// Build Chromium/Electron `--proxy-bypass-list` and `--host-resolver-rules` flags preserving `127.0.0.1`.
    public static func buildChromiumLanBypassFlags(
        txtPath: String? = nil,
        paths: VPNGuardPaths = .system,
        requireRootOwner: Bool = true
    ) -> (proxyBypassFlag: String, hostResolverFlag: String) {
        let lanIPs = readValidatedLanAllowIPs(txtPath: txtPath, paths: paths, requireRootOwner: requireRootOwner)
        let bypassEntries = ["127.0.0.1", "localhost", "[::1]"] + lanIPs
        let excludeClauses = ["EXCLUDE 127.0.0.1"] + lanIPs.map { "EXCLUDE \($0)" }
        return (
            "--proxy-bypass-list=\(bypassEntries.joined(separator: ";"))",
            "--host-resolver-rules=MAP * ~NOTFOUND , \(excludeClauses.joined(separator: " , "))"
        )
    }

    /// Validate pre-flight invariants and assemble the `execv` launch plan for `vpnguard run`.
    public static func prepareRun(
        command: [String],
        noSocks: Bool = false,
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        isRoot: Bool = (geteuid() == 0),
        homeDir: String = NSHomeDirectory(),
        requireRootOwnerForLanTxt: Bool = true,
        portChecker: PortChecker = IPProbes.checkPortListening
    ) -> Result<SandboxLaunchPlan, SandboxError> {
        guard !isRoot else {
            return .failure(.message("[!] Security Error: Running 'vpnguard run' as root is prohibited for safety."))
        }
        guard !command.isEmpty else {
            return .failure(.message("Usage: vpnguard run <command> [args...]"))
        }

        let proxy = SandboxProxy.resolveActiveProxy()

        // 1. Fail-closed pre-flight check: proxy must be listening
        if !portChecker(proxy.host, proxy.socksPort, 0.5) && !portChecker(proxy.host, proxy.httpPort, 0.5) {
            return .failure(.message(
                "[!] VPNGuard Pre-Flight Failed: Dedicated upstream proxy is not listening on \(proxy.host):\(proxy.socksPort)/\(proxy.httpPort)!\n" +
                "[i] Please ensure the upstream engine LaunchDaemon (com.vpnguard.xray or com.vpnguard.awg) is running; run 'vpnguard on'."
            ))
        }

        // 2. Kernel PF fail-closed verification
        let pfInfo = PFControl.getStatus(paths: paths, runner: runner)
        guard pfInfo.anchorLoaded else {
            return .failure(.message(
                "[!] VPNGuard Pre-Flight Failed: Kernel Packet Filter anchor is not loaded!\n" +
                "[i] Run: sudo /usr/local/libexec/vpnguard-pf-boot.sh"
            ))
        }

        // 3. Locate setuid launcher
        let helperPath = paths.execHelperPath
        guard FileManager.default.fileExists(atPath: helperPath) else {
            return .failure(.message(
                "[!] Error: Setuid launcher not found at \(helperPath)!\n" +
                "[i] Please run: sudo ./install.sh"
            ))
        }

        // 4. Handle GUI / Electron apps (Cursor, Code)
        var targetCmd = command
        let cmdName = targetCmd[0].lowercased()
        var infoMessages: [String] = []

        if cmdName == "cursor" || cmdName == "code" || cmdName.hasSuffix("/cursor") || cmdName.hasSuffix("/code") {
            let directCursor = "/Applications/Cursor.app/Contents/MacOS/Cursor"
            let directCode = "/Applications/Visual Studio Code.app/Contents/MacOS/Electron"
            let userDataDir: String

            if cmdName.contains("cursor") {
                guard FileManager.default.fileExists(atPath: directCursor) else {
                    return .failure(.message("[!] Error: Cursor binary not found at \(directCursor)!"))
                }
                infoMessages.append("[i] Bypassing LaunchServices: Launching Cursor Mach-O binary directly...")
                targetCmd[0] = directCursor
                userDataDir = (homeDir as NSString).appendingPathComponent(".cursor-vpnguard-profile")
            } else {
                guard FileManager.default.fileExists(atPath: directCode) else {
                    return .failure(.message("[!] Error: VS Code binary not found at \(directCode)!"))
                }
                infoMessages.append("[i] Bypassing LaunchServices: Launching VS Code Mach-O binary directly...")
                targetCmd[0] = directCode
                userDataDir = (homeDir as NSString).appendingPathComponent(".vscode-vpnguard-profile")
            }

            let (proxyBypassFlag, hostResolverFlag) = buildChromiumLanBypassFlags(
                paths: paths,
                requireRootOwner: requireRootOwnerForLanTxt
            )
            let flags = [
                "--proxy-server=http://\(proxy.host):\(proxy.httpPort)",
                proxyBypassFlag,
                hostResolverFlag,
                "--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
                "--disable-quic",
                "--lang=en-US",
                "--user-data-dir=\(userDataDir)",
            ]
            targetCmd.insert(contentsOf: flags, at: 1)
        }

        var extraEnv: [String: String] = [:]
        if noSocks {
            extraEnv["VPNGUARD_NO_SOCKS"] = "1"
        }

        return .success(SandboxLaunchPlan(
            helperPath: helperPath,
            argv: [helperPath] + targetCmd,
            extraEnv: extraEnv,
            infoMessages: infoMessages
        ))
    }

    /// Validate pre-flight invariants and assemble the `execv` launch plan for `vpnguard shell`.
    public static func prepareShell(
        noSocks: Bool = false,
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        isRoot: Bool = (geteuid() == 0),
        env: [String: String] = ProcessInfo.processInfo.environment,
        portChecker: PortChecker = IPProbes.checkPortListening
    ) -> Result<SandboxLaunchPlan, SandboxError> {
        guard !isRoot else {
            return .failure(.message("[!] Security Error: Running 'vpnguard shell' as root is prohibited for safety."))
        }

        let userShell = env["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let oldPS1 = env["PS1"] ?? "%# "
        let customPS1 = "🛡️ [vpnguard] \(oldPS1)"

        switch prepareRun(
            command: [userShell, "-l"],
            noSocks: noSocks,
            paths: paths,
            runner: runner,
            isRoot: isRoot,
            portChecker: portChecker
        ) {
        case .failure(let err):
            return .failure(err)
        case .success(let plan):
            var extraEnv = plan.extraEnv
            extraEnv["PS1"] = customPS1
            let messages = [
                "🛡️  Entering VPNGuard Protected Shell Session (\(userShell))",
                "Type 'exit' to leave this session. All commands executed here are leak-proof.",
                "",
            ] + plan.infoMessages
            return .success(SandboxLaunchPlan(
                helperPath: plan.helperPath,
                argv: plan.argv,
                extraEnv: extraEnv,
                infoMessages: messages
            ))
        }
    }

    /// Replace the current process with `vpnguard-exec` via `execv`. Returns only on failure.
    public static func execPlan(_ plan: SandboxLaunchPlan) -> Int32 {
        for msg in plan.infoMessages {
            print(msg)
        }
        fflush(stdout)

        for (k, v) in plan.extraEnv {
            setenv(k, v, 1)
        }

        var cArgs: [UnsafeMutablePointer<CChar>?] = plan.argv.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs {
                if let ptr { free(ptr) }
            }
        }
        execv(plan.helperPath, &cArgs)
        return 127
    }

    /// Continuous fail-closed monitor for VPN drops and flaps (`vpnguard watch`).
    /// Pass `maxIterations` in unit tests to bound execution.
    public static func watch(
        interval rawInterval: TimeInterval = 5.0,
        runner: CommandRunner = BoundedProcess(),
        portChecker: PortChecker = IPProbes.checkPortListening,
        sleepFn: SleepFn = { if $0 > 0 { Thread.sleep(forTimeInterval: $0) } },
        output: (String) -> Void = { print($0); fflush(stdout) },
        maxIterations: Int? = nil
    ) -> Int32 {
        let proxy = SandboxProxy.resolveActiveProxy()
        let interval = max(0.5, rawInterval)
        output("=== 🛡️  VPNGuard Flap Monitor Active (Interval: \(interval)s) ===")
        output("Press Ctrl+C to stop monitoring.\n")

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        var wasConnected: Bool? = nil
        var iteration = 0

        while true {
            if let maxIterations, iteration >= maxIterations {
                break
            }
            iteration += 1

            let isConnected = portChecker(proxy.host, proxy.socksPort, 1.0)
                && portChecker(proxy.host, proxy.httpPort, 1.0)
            let nowStr = formatter.string(from: Date())

            if wasConnected == nil {
                wasConnected = isConnected
                let statusTxt = isConnected ? "CONNECTED" : "DISCONNECTED"
                output("[\(nowStr)] Initial State: \(statusTxt)")
            } else if isConnected != wasConnected {
                if !isConnected {
                    output("[\(nowStr)] ⚠️  VPN FLAP DETECTED: Proxy disconnected! Kill-switch active.")
                    UserNotify.send(
                        title: "🛡️ VPNGuard Alert",
                        message: "VPN disconnected! Fail-closed kill switch is blocking all leaks.",
                        runner: runner
                    )
                } else {
                    let info = IPProbes.querySocks5IP(host: proxy.host, port: proxy.socksPort, timeout: 2.0, runner: runner)
                    let country = info?["country"]?.stringValue ?? "Unknown"
                    output("[\(nowStr)] ✅ VPN RECONNECTED: Tunnel restored (\(country)).")
                    UserNotify.send(
                        title: "🛡️ VPNGuard Restored",
                        message: "VPN reconnected successfully (\(country)).",
                        runner: runner
                    )
                }
                wasConnected = isConnected
            }

            if let maxIterations, iteration >= maxIterations {
                break
            }
            sleepFn(interval)
        }
        return 0
    }
}
