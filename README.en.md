<p align="center">
  <img src="docs/assets/social-preview.png" alt="Nukero — a macOS VPN with a Packet Filter kill switch" width="840" />
</p>

<h1 align="center">Nukero</h1>

<p align="center">
  <strong>Free macOS VPN client with a kill switch · public beta</strong><br />
  While PF is active, it blocks VPN-routed traffic if the tunnel drops. Exceptions and pauses can allow direct connections. DNS follows separate rules. Public IPv6 is unsupported.
</p>

<p align="center">
  <a href="README.md">Русский</a> · <b>English</b>
</p>

<p align="center">
  <a href="https://github.com/KoraVex/nukero/releases/latest">
    <img src="https://img.shields.io/github/v/release/KoraVex/nukero?style=flat-square&color=CF2674&label=release" alt="Latest Release" />
  </a>
  <a href="https://github.com/KoraVex/nukero/actions/workflows/ci.yml">
    <img src="https://img.shields.io/github/actions/workflow/status/KoraVex/nukero/ci.yml?branch=main&style=flat-square&label=CI" alt="CI Status" />
  </a>
  <a href="https://koravex.github.io/nukero/">
    <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-1D1A4A?style=flat-square&logo=apple&logoColor=white" alt="macOS 14+ Apple Silicon" />
  </a>
  <a href="LICENSE">
    <img src="https://img.shields.io/github/license/KoraVex/nukero?style=flat-square&color=5A4FD8" alt="MIT License" />
  </a>
  <a href="https://github.com/KoraVex/nukero/releases/latest">
    <img src="https://img.shields.io/github/downloads/KoraVex/nukero/total?style=flat-square&color=8F8DF7&label=downloads" alt="Downloads" />
  </a>
</p>

### [Download Nukero for Mac](https://koravex.github.io/nukero/)

Apple Silicon · macOS 14+ · No Terminal or developer tools required. You need administrator access and your own VPN server or subscription.

1. Choose **Download for Apple Silicon** on the website. The site build verifies the release signature and SHA-256. The browser checks SHA-256 again before saving the ZIP.
2. Open the ZIP in Downloads if Safari did not unpack it. Drag Nukero into Applications and open it there.
3. This beta has no Developer ID or Apple notarization. If macOS cannot verify the developer and you trust the verified download, choose System Settings → Privacy & Security → Open Anyway for Nukero. Stop if macOS reports damage or malware, or the option is missing. See [Apple Support](https://support.apple.com/en-us/102445).
4. Choose **Install (Touch ID)** in Nukero and approve with Touch ID or an administrator password. Add a server or subscription and turn on protection.

See [manual verification](SECURITY.md#manual-downloads) for independent checks of [GitHub assets](https://github.com/KoraVex/nukero/releases/latest).

The 1.6.0 ZIP requires macOS 15. For macOS 14, use 1.6.1 or later.

### What you get

- **Protection during outages.** Packet Filter rules remain active when the app is closed. With protection enabled and no pause, a background service normally checks PF every 15 seconds. Recovery can take longer. If PF is disabled externally, direct traffic may escape before recovery.
- **Every popular protocol in one app.** VLESS Reality, Trojan, VMess, Shadowsocks, Hysteria 2 (Xray engine) and WireGuard / AmneziaWG 3.1 (own engine). Add a server with a link, a `vpn://` key, a `.conf` file, a QR code or a subscription URL.
- **Failover.** When enabled, the background service tries to repair the connection and can switch to an available backup even when the window is closed.
- **Split tunneling.** The initial rules enable direct routing for Russian services and VPN routing for AI services and UDP. Profiles and custom rules can change these decisions.
- Local rules accommodate AirDrop, Continuity and Xcode. Compatibility depends on your devices and macOS version.
- **One-click leak audit.** 16 network checks. Some results may be unknown. Review the redacted support report before sharing.
- **Free and open source.** MIT, a native SwiftUI app in English, Russian and Simplified Chinese, signature-verified updates.

### How protection works

While the main PF rules are active, they restrict outbound traffic if the tunnel drops. Local traffic, direct rules, captive portal pauses and service probes can use the physical network. If PF is disabled externally, protection can lapse until the rules are restored. Public IPv6 is unsupported.

See [the three process groups and their limits](docs/architecture/threat-model-and-zones.md) and [routing and DNS](docs/architecture/routing-and-dns.md) in Russian.

### Requirements

- macOS 14 (Sonoma) or later, **Apple Silicon only** (`arm64`).
- A VPN server or subscription of your own (Nukero is a client, not a VPN provider).

### Beta limitations

Review the [release checklist and protocol matrix](docs/development/release.md). If a status check fails, retry before relying on the tunnel. Export an encrypted backup before uninstalling. The automatic servers.json copy contains private keys. Keep it private, and never attach raw status JSON to a public issue. macOS may retain the service account after removal.

### Learn more

The full guide — CLI reference, Apple Shortcuts automation, building from source, tests and uninstalling — is in the [Russian README](README.md). See also [CHANGELOG.md](CHANGELOG.md), [SECURITY.md](SECURITY.md) and [CONTRIBUTING.md](CONTRIBUTING.md); questions and bug reports go to [Issues](https://github.com/KoraVex/nukero/issues).

### Third-party components

Release builds bundle the unmodified official [Xray-core](https://github.com/XTLS/Xray-core) binary (MPL-2.0) and [sing-box](https://github.com/SagerNet/sing-box) (GPL-3.0-or-later), built reproducibly from the unmodified upstream tag with a minimal set of build tags ([ADR 0006](docs/adr/0006-custom-singbox-build.md)); `nukero-awg` is built from `src/awg` (MIT) on top of [amneziawg-go](https://github.com/amnezia-vpn/amneziawg-go). Exact versions, SHA-256 hashes and license texts ship in `Contents/Resources/backend/third_party/`.
