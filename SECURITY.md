# Security Policy

## Supported Versions

Security fixes are provided for the **latest published release** of Nukero (see [GitHub Releases](https://github.com/KoraVex/nukero/releases/latest)) and for `main`. Older releases are not patched — please update via the in-app updater or `install-app.sh`.

The project was renamed from VPNGuard to Nukero before its first public release under this name; any pre-rename build (`VPNGuard`, `v1.0.0`) is unsupported and does not update in place.

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues.**

Instead, report them privately using GitHub Security Advisories:
- **[Report a vulnerability](https://github.com/KoraVex/nukero/security/advisories/new)**

Include as much of the following as you can:
- Affected version (`Nukero.app` version or commit SHA) and macOS version.
- Steps to reproduce or proof-of-concept (e.g. PF ruleset state, `sudo nukero test --json` output, or exact CLI invocation).
- Impact assessment (IPv4/IPv6/DNS leak, privilege escalation in `nukero-exec` / `sudoers`, bypass of `nukero/egress`, secret exposure in logs/exports, etc.).

Never attach raw server links (`vless://`, `trojan://`, `vmess://`, `ss://`, `vpn://`), `.conf` private keys, or `api_secret`. If diagnostic output is helpful, use the built-in anonymized support report export in **Diagnostics → Support report…** («Диагностика и логи → Отчёт для поддержки…»).

## Security Model & Release Integrity

- **Fail-Closed Kernel Boundary**: outbound traffic outside `utun99` and `nukero/egress` is dropped by XNU `PF` (`/etc/pf.anchors/nukero`).
- **Triple-GID Isolation**: `GID 888` (sandbox), `GID 889` (upstream engine: Xray or AmneziaWG), `GID 890` (`sing-box` TUN & bypass probes).
- **Exact-Match `sudoers`**: `/etc/sudoers.d/nukero` allows only fixed commands with zero wildcards and validates with `visudo -cf`.
- **Signed Releases**: GitHub Release archives (`Nukero-macos-arm64.zip`) are verified by both **SHA-256** and **Ed25519** signatures (`.sig`) inside `scripts/install-app.sh` and `GitHubReleaseUpdater`.
