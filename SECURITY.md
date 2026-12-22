# Security Policy

## Supported Versions

Security fixes are provided for the **latest published release** of Nukero (see [GitHub Releases](https://github.com/KoraVex/nukero/releases/latest)) and for `main`. Older releases are not patched — please update via the in-app updater or `install-app.sh`.

The project was renamed from VPNGuard to Nukero before its first public release under this name; any pre-rename build (`VPNGuard`, `v1.0.0`) is unsupported and does not update in place.

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues.**

[Report a vulnerability privately through GitHub](https://github.com/KoraVex/nukero/security/advisories/new). Include the affected version, macOS version, impact and steps to reproduce using dummy data. Remove credentials, subscription URLs, real server addresses and personal information from any attachments. Never attach raw `status --json` output. It can contain `clashApiSecret`.

If you cannot use GitHub, use the feedback form in Nukero to request a private follow-up. Include a reply address, the affected version and a brief description of the impact. Leave diagnostics off. Wait for a reply before sharing reproduction details.

Google Apps Script records feedback in a spreadsheet and attempts email delivery. Keep exploit details, raw logs, server addresses, subscription links, credentials and keys out of the form. Never post these in a public issue.

## Security Model & Release Integrity

- **Fail-Closed Kernel Boundary**: while protection is active, PF restricts outbound traffic. See the [packet filter rules](docs/architecture/packet-filter.md) for exceptions and the [routing policy](docs/architecture/routing-and-dns.md) for direct access.
- **Triple-GID Isolation**: `GID 888` (sandbox), `GID 889` (upstream engine: Xray or AmneziaWG), `GID 890` (`sing-box` TUN & bypass probes).
- **Exact-Match `sudoers`**: `/etc/sudoers.d/nukero` allows only fixed commands with zero wildcards and validates with `visudo -cf`.
- **Signed Releases**: GitHub Release archives (`Nukero-macos-arm64.zip`) are verified by both **SHA-256** and **Ed25519** signatures (`.sig`) inside `scripts/install-app.sh` and `GitHubReleaseUpdater`.

### Website downloads

Use the [Nukero site](https://koravex.github.io/nukero/) for installation through Finder. The Pages build checks the release ZIP with the trusted installer from main, validates the application bundle and verifies its version before deployment. The browser checks the downloaded bytes against the SHA-256 embedded in that page. This relies on the integrity of the website. For independent verification use the steps below.

The beta uses ad hoc signing without Apple notarization. Only consider [Apple’s Open Anyway option](https://support.apple.com/en-us/102445) if the warning is about an unidentified developer or missing notarization, verification succeeded and you trust the source. Stop for a damaged or malicious app warning. Do not disable Gatekeeper.

### Manual downloads

Use the ZIP, .sha256 and .sig from one release. Inspect the installer and compare it and its public keys against a trusted checkout before execution. A curl-to-shell pipeline runs downloaded code before verification. In the download directory run `bash install-app.sh --verify-only` with the reviewed script from this branch. It requires Swift and Apple Command Line Tools. The native app does not require developer tools. Source builds require Git, Swift and the macOS SDK. An ad hoc signature cannot establish publisher identity. Stop if verification fails.
