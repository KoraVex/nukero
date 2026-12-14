# Security Policy

## Supported Versions

Security fixes are provided for the latest minor release on `main`:

| Version | Supported |
|---|---|
| `1.0.x` | Yes |
| `< 1.0` | No — please upgrade via in-app update or [GitHub Releases](https://github.com/KoraVex/vpnguard/releases/latest) |

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues.**

Instead, report them privately using GitHub Security Advisories:
- **[Report a vulnerability](https://github.com/KoraVex/vpnguard/security/advisories/new)**

Include as much of the following as you can:
- Affected version (`VPNGuard.app` version or commit SHA) and macOS version.
- Steps to reproduce or proof-of-concept (e.g. PF ruleset state, `sudo vpnguard test --json` output, or exact CLI invocation).
- Impact assessment (IPv4/IPv6/DNS leak, privilege escalation in `vpnguard-exec` / `sudoers`, bypass of `vpnguard/egress`, secret exposure in logs/exports, etc.).

Never attach raw server links (`vless://`, `trojan://`, `vmess://`, `ss://`, `vpn://`), `.conf` private keys, or `api_secret`. If diagnostic output is helpful, use the built-in anonymized support report export in **Diagnostics → Export Support Report**.

## Security Model & Release Integrity

- **Fail-Closed Kernel Boundary**: outbound traffic outside `utun99` and `vpnguard/egress` is dropped by XNU `PF` (`/etc/pf.anchors/vpnguard`).
- **Triple-GID Isolation**: `GID 888` (sandbox), `GID 889` (upstream engine: Xray or AmneziaWG), `GID 890` (`sing-box` TUN & bypass probes).
- **Exact-Match `sudoers`**: `/etc/sudoers.d/vpnguard` allows only fixed commands with zero wildcards and validates with `visudo -cf`.
- **Signed Releases**: GitHub Release archives (`VPNGuard-macos-arm64.zip`) are verified by both **SHA-256** and **Ed25519** signatures (`.sig`) inside `scripts/install-app.sh` and `GitHubReleaseUpdater`.
