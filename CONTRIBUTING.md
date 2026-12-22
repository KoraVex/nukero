# Contributing to Nukero

Thanks for your interest in contributing to **Nukero**! Before opening a pull request, please read [ARCHITECTURE.md](ARCHITECTURE.md) for the system invariants and module boundaries that every change must preserve.

## Prerequisites

- **macOS 14.0+ (Sonoma or newer)** on **Apple Silicon (`arm64`)**
- **Xcode Command Line Tools** (`xcode-select --install`, Swift 5.9+)
- **Node.js** for site and feedback receiver tests
- **Python 3** for contract tests and maintenance scripts such as `scripts/check-updates.sh`. The app does not bundle Python.

Homebrew is **not** required. The build scripts verify SHA-256 for the Xray archive and the Go toolchain. They build sing-box from a pinned Go module with checksum verification. Go is used for sing-box, nukero-awg and the GeoIP builder.

## Local Setup & Build

```bash
git clone https://github.com/KoraVex/nukero.git
cd nukero

swift build --package-path app/NukeroApp -c release --arch arm64
```

This builds Swift products locally. For installation, follow the [README](README.md). **`build_app.sh` replaces `/Applications/Nukero.app`** and removes its temporary backup after success. It uses cached dependencies unless you supply `NUKERO_THIRD_PARTY_DIR`.

## Verification Checklist

Run these local checks from the repository root in Bash. See [CI](.github/workflows/ci.yml) for additional packaging, dependency and safety checks.

**Host access.** Python discovery includes `test_launcher.py` and `test_proxy.py`. They may exercise a live installation when available. Run the full suite on a test host. For isolated contract checks use `python3 -m unittest discover -s tests -p 'test_*contract.py' -v` instead of full discovery.

```bash
(
set -e
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# 1. PF rules syntax
pfctl -n -v -f src/pf/nukero.pf.conf
pfctl -n -v -f src/pf/nukero-captive.pf.conf

# 2. Shell script syntax
bash scripts/check-shell-syntax.sh
node services/feedback/test.cjs
bash -n .github/prepare-site.sh
node tests/site-download.cjs

# 3. C helpers (strict warnings as errors)
clang -Wall -Wextra -Werror -o "$work/nukero-exec-check" src/nukero_exec.c && rm -f "$work/nukero-exec-check"
clang -Wall -Wextra -Werror -o "$work/nukero-gid890-check" src/nukero_gid890_exec.c && rm -f "$work/nukero-gid890-check"

# 4. AmneziaWG Go module (pinned Go toolchain)
(cd src/awg && T="$(source ../../scripts/backend-common.sh && nukero_ensure_build_tools_dir "$PWD/../..")" && export PATH="$T/go/bin:$PATH" GOTOOLCHAIN=local GOMODCACHE="$T/gomod" GOCACHE="$T/gocache" && test -z "$(gofmt -l .)" && go vet ./... && go test -race -count=1 -timeout 600s ./... && go test -count=1 -timeout 600s ./... && go build -trimpath -o "$work/nukero-awg-test" ./cmd/nukero-awg)

# GeoIP rule generator
(cd src/geoip && T="$(source ../../scripts/backend-common.sh && nukero_ensure_build_tools_dir "$PWD/../..")" && export PATH="$T/go/bin:$PATH" GOTOOLCHAIN=local GOMODCACHE="$T/gomod" GOCACHE="$T/gocache" && test -z "$(gofmt -l .)" && go vet ./... && go test -race -count=1 ./...)

# 5. Shell, PF, sudoers, and installer contract tests
NUKERO_AWG_TEST_BIN="$work/nukero-awg-test" python3 -m unittest discover -s tests -v

# 6. Swift unit, localization, and contract tests + release build
swift test --package-path app/NukeroApp
swift build --package-path app/NukeroApp -c release --arch arm64
)
```

## Key Guidelines

- **Preserve Fail-Closed Invariants**: never add a `direct` catch-all route in `sing-box.json`, never add `freedom`/`direct` outbounds to `xray.json`, and never introduce wildcards (`*`) into `/etc/sudoers.d/nukero`.
- **Backend Core Safety**: `*Core` targets, `nukero-cli`, and `NukeroNetWatch` forbid `Process()`, `try!`, `fatalError()`, and `as!` (enforced by `ContractTests`). Use `BoundedProcess` for all subprocesses.
- **Localization**: any new UI string via `L(...)` must include `en` and `zh-Hans` entries in `Localizable.xcstrings` (enforced by `LocalizationTests`).
- **No Real Secrets in Tests**: use RFC 5737 test IPs (`203.0.113.0/24`), dummy UUIDs, and `example.com`.

## Before publishing

Review the staged diff and filenames. Keep server profiles, subscription URLs, signing keys, support archives and personal network traces outside the checkout. Use synthetic data for examples. Check screenshots for account names, server addresses and Wi-Fi names.

For changes to routing or recovery, document which protocols and network transitions you tested. Record limitations without including personal infrastructure details.

## Security Issues

If you found a security vulnerability, please follow [SECURITY.md](SECURITY.md) instead of opening a public issue.
