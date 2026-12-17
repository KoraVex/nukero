<p align="center">
  <img src="docs/assets/social-preview.png" alt="Nukero — the macOS VPN that never blinks: a kernel kill-switch with no IP or DNS leaks" width="840" />
</p>

<h1 align="center">Nukero</h1>

<p align="center">
  <strong>The VPN for macOS that never blinks.</strong><br />
  If the tunnel drops, the internet stops. Your real IP, DNS and IPv6 never leak — not on sleep, not on a Wi-Fi switch, not on a crash.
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

### Install — one command

```bash
curl -fsSL https://github.com/KoraVex/nukero/releases/latest/download/install-app.sh | bash
```

No `sudo`, Homebrew or Python: the script fetches the latest release, verifies its **Ed25519** signature and **SHA-256**, and installs `Nukero.app` into `/Applications`. The app then walks you through setup: Touch ID → paste a server link or subscription → «Turn on». Verifying the signature needs the Apple Command Line Tools (`xcode-select --install`).

Prefer a download? Grab `Nukero-macos-arm64.zip` from [Releases](https://github.com/KoraVex/nukero/releases/latest), move `Nukero.app` to `/Applications`, then allow it once in **System Settings → Privacy & Security → «Open Anyway»** (the build is ad-hoc signed, without a paid Apple Developer ID).

### What you get

- **Zero leaks, not "almost zero".** The kill-switch lives in the macOS kernel (`Packet Filter`), not in the app: even if the VPN drops or a process hangs, nothing bypasses the tunnel. If another program disables PF, Nukero re-arms it within 15 seconds.
- **Every popular protocol in one app.** VLESS Reality, Trojan, VMess, Shadowsocks, Hysteria 2 (Xray engine) and WireGuard / AmneziaWG 3.1 (own engine). Add a server with a link, a `vpn://` key, a `.conf` file, a QR code or a subscription URL.
- **Self-healing failover.** A background service repairs the tunnel and switches to a backup server — even with the app window closed.
- **Split tunneling that just works.** Ready-made rule sets for sites and apps: local services direct, AI services only through the tunnel. Calls and games (UDP) go through the tunnel too.
- **Nothing breaks.** AirDrop, Continuity and Xcode ↔ iPhone keep working while protection is on.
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
| **Sleep / Wi-Fi switch / proxy crash** | Traffic leaks through `en0` for a split second | Kernel PF keeps a hard **fail-closed** barrier; a leak is impossible even if a daemon crashes |
| **IPv6 & DNS** | Browsers and `mDNSResponder` bypass the IPv4 tunnel | Public IPv6 and local DNS `:53/:853` blocked in PF; DoH through the tunnel |
| **Protocols & censorship** | One engine or hand-written configs | Two isolated engines: **Xray-core** (VLESS Reality, Trojan, VMess, SS, Hysteria 2 with port hopping) and **AmneziaWG 3.1 / WireGuard**; per-server DPI evasion (TLS Fragment, UDP Noise) |
| **Server failure** | You hunt for a working node by hand | `nukero-netwatch` repairs the tunnel and fails over to a backup, app open or not |
| **AirDrop & Xcode ↔ iPhone** | Often broken by a strict kill-switch | Only link-local `fe80::/10` and ULA `fd00::/8` are allowed — no DNS, no public IPv6 |
| **Install & updates** | Homebrew, Python or unsigned archives | One command; releases verified with **Ed25519** and **SHA-256**, downgrades refused |

### How it works

Three isolated zones, each with its own group ID, enforced by a PF anchor in the kernel:

- **`GID 890` — sing-box TUN** (`utun99`): every app's default route; split tunneling by domain, IP and process; DNS hijacked to DoH.
- **`GID 889` — upstream engine** (Xray or AmneziaWG, never both): the only process allowed to reach the internet, and only the pinned server `IP:port`.
- **`GID 888` — sandbox** for a hardened browser and CLI tools that must never leave the tunnel.

Everything else is dropped by the kernel. Details: [ARCHITECTURE.md](ARCHITECTURE.md) and [docs/architecture/](docs/architecture/) (in Russian).

### Requirements

- macOS 14 (Sonoma) or later, **Apple Silicon only** (`arm64`).
- A VPN server or subscription of your own (Nukero is a client, not a VPN provider).

### Learn more

The full guide — CLI reference, Apple Shortcuts automation, building from source, tests and uninstalling — is in the [Russian README](README.md). See also [CHANGELOG.md](CHANGELOG.md), [SECURITY.md](SECURITY.md) and [CONTRIBUTING.md](CONTRIBUTING.md); questions and bug reports go to [Issues](https://github.com/KoraVex/nukero/issues).

### Third-party components

Release builds bundle the unmodified official [Xray-core](https://github.com/XTLS/Xray-core) binary (MPL-2.0) and [sing-box](https://github.com/SagerNet/sing-box) (GPL-3.0-or-later), built reproducibly from the unmodified upstream tag with a minimal set of build tags ([ADR 0006](docs/adr/0006-custom-singbox-build.md)); `nukero-awg` is built from `src/awg` (MIT) on top of [amneziawg-go](https://github.com/amnezia-vpn/amneziawg-go). Exact versions, SHA-256 hashes and license texts ship in `Contents/Resources/backend/third_party/`.
