# Security Policy

## Supported Versions

Security fixes are provided for the **latest published release** of Nukero (see [GitHub Releases](https://github.com/KoraVex/nukero/releases/latest)) and for `main`. Older releases are not patched — please update via the in-app updater or `install-app.sh`.

The project was renamed from VPNGuard to Nukero before its first public release under this name; any pre-rename build (`VPNGuard`, `v1.0.0`) is unsupported and does not update in place.

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues.**

Use the feedback form in Nukero to request a private follow-up. Include a reply address, the affected version and a brief description of the impact. Leave diagnostics off. Wait for a reply before sharing reproduction details.

Feedback is processed by Google Apps Script, recorded in a spreadsheet and forwarded by email. Keep exploit details, raw logs, server addresses, subscription links, credentials and keys out of the form. Never post these in a public issue.

## Security Model & Release Integrity

- **Fail-Closed Kernel Boundary**: while protection is active, PF restricts outbound traffic. See the [packet filter rules](docs/architecture/packet-filter.md) for exceptions and the [routing policy](docs/architecture/routing-and-dns.md) for direct access.
- **Triple-GID Isolation**: `GID 888` (sandbox), `GID 889` (upstream engine: Xray or AmneziaWG), `GID 890` (`sing-box` TUN & bypass probes).
- **Exact-Match `sudoers`**: `/etc/sudoers.d/nukero` allows only fixed commands with zero wildcards and validates with `visudo -cf`.
- **Signed Releases**: GitHub Release archives (`Nukero-macos-arm64.zip`) are verified by both **SHA-256** and **Ed25519** signatures (`.sig`) inside `scripts/install-app.sh` and `GitHubReleaseUpdater`.
