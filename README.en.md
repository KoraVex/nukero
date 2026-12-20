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

### [Download ZIP for Apple Silicon](https://github.com/KoraVex/nukero/releases/latest/download/Nukero-macos-arm64.zip)

macOS 14+ · [Version, signature and checksum](https://github.com/KoraVex/nukero/releases/latest). First setup needs admin access and your own VPN server or subscription.

Download the matching ZIP, .sha256 and .sig files. Compare install-app.sh and its keys with a trusted source checkout. Piping curl into bash executes code before ZIP verification. Use the reviewed script from this branch with `bash install-app.sh --verify-only` in the download directory to check SHA-256 and Ed25519. This requires Swift and Apple Command Line Tools. After success extract Nukero.app into /Applications. The build is ad hoc signed. Stop if Gatekeeper blocks launch.

The installed app runs without developer tools. Source builds require Git, Swift and the macOS SDK.

### What you get

- **Protection during outages.** Packet Filter rules remain active when the app is closed. A background service checks protection every 15 seconds and attempts to restore it if needed.
- **Every popular protocol in one app.** VLESS Reality, Trojan, VMess, Shadowsocks, Hysteria 2 (Xray engine) and WireGuard / AmneziaWG 3.1 (own engine). Add a server with a link, a `vpn://` key, a `.conf` file, a QR code or a subscription URL.
- **Self-healing failover.** A background service repairs the tunnel and switches to a backup server — even with the app window closed.
- **Split tunneling that just works.** Ready-made rule sets for sites and apps: local services direct, AI services only through the tunnel. Calls and games (UDP) go through the tunnel too.
- Local rules accommodate AirDrop, Continuity and Xcode. Compatibility depends on your devices and macOS version.
- **One-click leak audit.** 16 checks explained in plain words, plus an anonymized support report.
- **Free and open source.** MIT, a native SwiftUI app in English, Russian and Simplified Chinese, signature-verified updates.

### The problem: VPN "blinking"

1. **Micro-drops.** On reconnect, wake from sleep or a network change (`Wi-Fi ↔ USB modem`) the tunnel goes down for a moment.
2. **Instant fallback.** macOS moves the default route back to the physical interface (`en0`/`en5`).
3. **IPv6 and DNS leaks.** `mDNSResponder` asks the router's DNS, and browsers bypass an IPv4-only tunnel over IPv6 (Happy Eyeballs).
4. **Result.** Your real IP shows up: sessions get flagged, OAuth resets, AI-service accounts get blocked.

### Why Nukero

| Scenario | Typical VPN client | Nukero |
|---|---|---|
| **Sleep / Wi-Fi switch / proxy crash** | Direct routes may return | Active PF rules restrict traffic during tunnel recovery |
| **IPv6 & DNS** | Browsers and `mDNSResponder` bypass the IPv4 tunnel | Public IPv6 and local DNS `:53/:853` blocked in PF; DoH through the tunnel |
| **Protocols & censorship** | One engine or hand-written configs | Two isolated engines: **Xray-core** (VLESS Reality, Trojan, VMess, SS, Hysteria 2 with port hopping) and **AmneziaWG 3.1 / WireGuard**; per-server DPI evasion (TLS Fragment, UDP Noise) |
| **Server failure** | You hunt for a working node by hand | `nukero-netwatch` repairs the tunnel and fails over to a backup, app open or not |
| **AirDrop & Xcode ↔ iPhone** | Often broken by a strict kill-switch | Only link-local `fe80::/10` and ULA `fd00::/8` are allowed — no DNS, no public IPv6 |
| **Install & updates** | Homebrew, Python or unsigned archives | Release ZIP verified with **Ed25519** and **SHA-256**, downgrades refused |

### How it works

Three isolated zones, each with its own group ID, enforced by a PF anchor in the kernel:

- **`GID 890` — sing-box TUN** (`utun99`): every app's default route; split tunneling by domain, IP and process; DNS hijacked to DoH.
- **`GID 889` — upstream engine** (Xray or AmneziaWG, never both): restricted to the pinned server `IP:port`.
- **`GID 888` — sandbox** for a hardened browser and CLI tools that must never leave the tunnel.

PF exceptions include local networking and selected direct traffic. Details: [ARCHITECTURE.md](ARCHITECTURE.md) and [docs/architecture/](docs/architecture/) (in Russian).

### Requirements

- macOS 14 (Sonoma) or later, **Apple Silicon only** (`arm64`).
- A VPN server or subscription of your own (Nukero is a client, not a VPN provider).

### Beta limitations

Review the [release checklist and protocol matrix](docs/development/release.md). If a status check fails, retry before relying on the tunnel. Export an encrypted backup before uninstalling. The automatic servers.json copy contains private keys. Keep it private, and never attach raw status JSON to a public issue. macOS may retain the service account after removal.

### Learn more

The full guide — CLI reference, Apple Shortcuts automation, building from source, tests and uninstalling — is in the [Russian README](README.md). See also [CHANGELOG.md](CHANGELOG.md), [SECURITY.md](SECURITY.md) and [CONTRIBUTING.md](CONTRIBUTING.md); questions and bug reports go to [Issues](https://github.com/KoraVex/nukero/issues).

### Third-party components

Release builds bundle the unmodified official [Xray-core](https://github.com/XTLS/Xray-core) binary (MPL-2.0) and [sing-box](https://github.com/SagerNet/sing-box) (GPL-3.0-or-later), built reproducibly from the unmodified upstream tag with a minimal set of build tags ([ADR 0006](docs/adr/0006-custom-singbox-build.md)); `nukero-awg` is built from `src/awg` (MIT) on top of [amneziawg-go](https://github.com/amnezia-vpn/amneziawg-go). Exact versions, SHA-256 hashes and license texts ship in `Contents/Resources/backend/third_party/`.
