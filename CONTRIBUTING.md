# Contributing to Nukero

Thanks for your interest in contributing to **Nukero**! Before opening a pull request, please read [ARCHITECTURE.md](ARCHITECTURE.md) for the system invariants and module boundaries that every change must preserve.

## Prerequisites

- **macOS 14.0+ (Sonoma or newer)** on **Apple Silicon (`arm64`)**
- **Xcode Command Line Tools** (`xcode-select --install`, Swift 5.9+)
- **System `python3`** (used only for repository contract tests; not bundled in the app)

Homebrew is **not** required. Pinned third-party binaries (`sing-box`, `Xray-core`) and the pinned Go toolchain for `nukero-awg` are fetched and verified by SHA-256 via `scripts/fetch-third-party.sh` and `scripts/fetch-build-tools.sh`.

## Local Setup & Build

```bash
git clone https://github.com/KoraVex/nukero.git
cd nukero

# Fetch pinned sing-box and Xray-core binaries (verified by SHA-256)
scripts/fetch-third-party.sh third_party arm64

# Build Nukero.app and nukero-awg
./app/NukeroApp/build_app.sh
```

## Verification Checklist

Run the full check suite before submitting a pull request (matches `.github/workflows/ci.yml`):

```bash
# 1. PF rules syntax
pfctl -n -v -f src/pf/nukero.pf.conf && pfctl -n -v -f src/pf/nukero-captive.pf.conf

# 2. Shell script syntax
for file in install.sh uninstall.sh update.sh scripts/*.sh src/pf/nukero-pf-boot.sh src/browser/nukero-browser app/NukeroApp/build_app.sh tests/live_test.sh wrappers/claude wrappers/zshrc_snippet.sh; do
    bash -n "$file" || exit 1
done

# 3. C helpers (strict warnings as errors)
clang -Wall -Wextra -Werror -o /tmp/nukero-exec-check src/nukero_exec.c && rm -f /tmp/nukero-exec-check
clang -Wall -Wextra -Werror -o /tmp/nukero-gid890-check src/nukero_gid890_exec.c && rm -f /tmp/nukero-gid890-check

# 4. AmneziaWG Go module (pinned Go toolchain)
(cd src/awg && T="$(source ../../scripts/backend-common.sh && nukero_ensure_build_tools_dir "$PWD/../..")" && export PATH="$T/go/bin:$PATH" GOTOOLCHAIN=local GOMODCACHE="$T/gomod" GOCACHE="$T/gocache" && test -z "$(gofmt -l .)" && go vet ./... && go test -race -count=1 ./... && go build -trimpath -o /tmp/nukero-awg-test ./cmd/nukero-awg)

# GeoIP rule generator
(cd src/geoip && T="$(source ../../scripts/backend-common.sh && nukero_ensure_build_tools_dir "$PWD/../..")" && export PATH="$T/go/bin:$PATH" GOTOOLCHAIN=local GOMODCACHE="$T/gomod" GOCACHE="$T/gocache" && test -z "$(gofmt -l .)" && go vet ./... && go test -race -count=1 ./...)

# 5. Shell, PF, sudoers, and installer contract tests
NUKERO_AWG_TEST_BIN=/tmp/nukero-awg-test python3 -m unittest discover -s tests -v

# 6. Swift unit, localization, and contract tests + release build
swift test --package-path app/NukeroApp
swift build --package-path app/NukeroApp -c release --arch arm64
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
