#!/bin/bash
# VPNGuard macOS Installer (Apple Silicon, macOS 14+)
# Downloads the latest signed GitHub Release, verifies SHA-256 and Ed25519 signature,
# and atomically installs /Applications/VPNGuard.app without sudo.

set -euo pipefail

# Must stay in sync with GitHubReleaseUpdater.trustedPublicKeysBase64
VPNGUARD_TRUSTED_PUBKEYS=(
    "0w4BgAN4QL+j4ta+NHSKL29yCpP+f7SLGhz2DhJyJ2E="
    "YqTMaFTozwgea2LGbnksoXbEps8kK0oafdmlut5i/Hg="
)

VPNGUARD_REPO="KoraVex/vpnguard"
VPNGUARD_APP_DEST="/Applications/VPNGuard.app"

usage() {
    cat <<'EOF'
Usage: install-app.sh [OPTIONS]

Options:
  --tag <vX.Y.Z>      Install a specific release tag instead of latest
  --skip-signature    Skip Ed25519 signature verification (NOT recommended; relies only on GitHub TLS)
  --no-open           Do not launch VPNGuard.app after installation
  -h, --help          Show this help message
EOF
}

verify_ed25519_signature() {
    local zip_path="$1"
    local sig_path="$2"

    if ! command -v swift >/dev/null 2>&1 || ! swift --version >/dev/null 2>&1; then
        cat >&2 <<'EOF'
ERROR: Swift (Apple Command Line Tools) is required to verify the Ed25519 release signature.
macOS LibreSSL does not support Ed25519, so verification is fail-closed.

Install Command Line Tools first:
  xcode-select --install

Then re-run this installer.
(If you explicitly accept relying only on GitHub TLS without signature verification, pass --skip-signature.)
EOF
        return 1
    fi

    local keys_joined=""
    local key
    for key in "${VPNGUARD_TRUSTED_PUBKEYS[@]}"; do
        keys_joined+="${key},"
    done
    keys_joined="${keys_joined%,}"

    VPNGUARD_ZIP_PATH="${zip_path}" \
    VPNGUARD_SIG_PATH="${sig_path}" \
    VPNGUARD_PUBKEYS="${keys_joined}" \
    swift -e '
import Foundation
import CryptoKit

let env = ProcessInfo.processInfo.environment
guard let zipPath = env["VPNGUARD_ZIP_PATH"],
      let sigPath = env["VPNGUARD_SIG_PATH"],
      let keysRaw = env["VPNGUARD_PUBKEYS"] else {
    fputs("ERROR: Missing verification environment variables.\n", stderr)
    exit(1)
}

let sigText = try String(contentsOfFile: sigPath, encoding: .utf8)
    .trimmingCharacters(in: .whitespacesAndNewlines)
guard let sigData = Data(base64Encoded: sigText), sigData.count == 64 else {
    fputs("ERROR: Invalid Ed25519 signature format.\n", stderr)
    exit(1)
}

let zipData = try Data(contentsOf: URL(fileURLWithPath: zipPath))
let pubKeys = keysRaw.split(separator: ",").map(String.init)
var verified = false
for keyB64 in pubKeys {
    guard let keyData = Data(base64Encoded: keyB64),
          let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else {
        continue
    }
    if pubKey.isValidSignature(sigData, for: zipData) {
        verified = true
        break
    }
}

if !verified {
    fputs("ERROR: Ed25519 signature verification FAILED against all trusted VPNGuard keys!\n", stderr)
    exit(1)
}
'
}

resolve_latest_tag() {
    local latest_url="https://github.com/${VPNGUARD_REPO}/releases/latest"
    local location
    location="$(
        curl -fsSI --proto '=https' --tlsv1.2 --retry 3 "${latest_url}" \
        | awk 'tolower($1) == "location:" { sub(/\r$/, "", $2); print $2; exit }'
    )"
    if [[ -z "${location}" ]]; then
        echo "ERROR: Could not resolve latest release tag from ${latest_url}" >&2
        return 1
    fi
    local tag="${location##*/}"
    if [[ ! "${tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
        echo "ERROR: Unexpected release tag '${tag}' resolved from ${location}" >&2
        return 1
    fi
    printf '%s\n' "${tag}"
}

main() {
    local requested_tag=""
    local skip_signature=0
    local no_open=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --tag|--version)
                if [[ $# -lt 2 ]]; then
                    echo "ERROR: $1 requires a value" >&2
                    exit 2
                fi
                requested_tag="v${2#v}"
                shift 2
                ;;
            --skip-signature)
                skip_signature=1
                shift
                ;;
            --no-open)
                no_open=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "ERROR: Unknown option: $1" >&2
                usage >&2
                exit 2
                ;;
        esac
    done

    local os_name arch macos_ver macos_major
    os_name="$(uname -s)"
    if [[ "${os_name}" != "Darwin" ]]; then
        echo "ERROR: VPNGuard requires macOS (detected: ${os_name})." >&2
        exit 1
    fi

    arch="$(uname -m)"
    if [[ "${arch}" != "arm64" ]]; then
        echo "ERROR: VPNGuard supports Apple Silicon (arm64) only (detected: ${arch})." >&2
        exit 1
    fi

    macos_ver="$(sw_vers -productVersion)"
    macos_major="${macos_ver%%.*}"
    if [[ ! "${macos_major}" =~ ^[0-9]+$ ]] || (( macos_major < 14 )); then
        echo "ERROR: VPNGuard requires macOS 14.0 (Sonoma) or newer (detected: ${macos_ver})." >&2
        exit 1
    fi

    local tag
    if [[ -n "${requested_tag}" ]]; then
        if [[ ! "${requested_tag}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
            echo "ERROR: Invalid release tag '${requested_tag}'" >&2
            exit 2
        fi
        tag="${requested_tag}"
    else
        echo "Resolving latest VPNGuard release..."
        tag="$(resolve_latest_tag)"
    fi

    local expected_version="${tag#v}"
    local base_url="https://github.com/${VPNGUARD_REPO}/releases/download/${tag}"
    local asset_name="VPNGuard-macos-arm64.zip"

    local tmpdir
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/vpnguard-install.XXXXXX")"
    trap 'rm -rf "${tmpdir:-}"' EXIT

    echo "Downloading VPNGuard ${tag}..."
    curl --proto '=https' --tlsv1.2 --fail --location --retry 3 -sS \
        -o "${tmpdir}/${asset_name}" "${base_url}/${asset_name}"
    curl --proto '=https' --tlsv1.2 --fail --location --retry 3 -sS \
        -o "${tmpdir}/${asset_name}.sha256" "${base_url}/${asset_name}.sha256"
    curl --proto '=https' --tlsv1.2 --fail --location --retry 3 -sS \
        -o "${tmpdir}/${asset_name}.sig" "${base_url}/${asset_name}.sig"

    echo "Verifying SHA-256 checksum..."
    (cd "${tmpdir}" && shasum -a 256 -c "${asset_name}.sha256")

    if (( skip_signature == 1 )); then
        echo "WARNING: --skip-signature set. Skipping Ed25519 signature check; trust relies ONLY on GitHub TLS (.sha256 is hosted alongside the archive and does not prove authenticity)." >&2
    else
        echo "Verifying Ed25519 signature..."
        verify_ed25519_signature "${tmpdir}/${asset_name}" "${tmpdir}/${asset_name}.sig"
    fi

    echo "Extracting VPNGuard.app..."
    local extract_dir="${tmpdir}/extracted"
    mkdir -p "${extract_dir}"
    ditto -x -k "${tmpdir}/${asset_name}" "${extract_dir}"

    local staged_app="${extract_dir}/VPNGuard.app"
    if [[ ! -d "${staged_app}" ]]; then
        echo "ERROR: Archive did not contain VPNGuard.app" >&2
        exit 1
    fi

    echo "Verifying bundle integrity and version..."
    codesign --verify --deep --strict "${staged_app}"
    local bundle_ver
    bundle_ver="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "${staged_app}/Contents/Info.plist")"
    if [[ "${bundle_ver}" != "${expected_version}" ]]; then
        echo "ERROR: Bundle version '${bundle_ver}' does not match release tag '${expected_version}'." >&2
        exit 1
    fi

    if pgrep -x VPNGuardApp >/dev/null 2>&1; then
        echo "Closing running VPNGuard..."
        osascript -e 'tell application "VPNGuard" to quit' >/dev/null 2>&1 || true
        local waited=0
        while pgrep -x VPNGuardApp >/dev/null 2>&1 && (( waited < 25 )); do
            sleep 0.2
            waited=$((waited + 1))
        done
    fi

    echo "Installing to ${VPNGUARD_APP_DEST}..."
    local backup_app=""
    if [[ -e "${VPNGUARD_APP_DEST}" ]]; then
        backup_app="/Applications/.VPNGuard.app.backup.$$"
        rm -rf "${backup_app}"
        mv "${VPNGUARD_APP_DEST}" "${backup_app}"
    fi

    if ! mv "${staged_app}" "${VPNGUARD_APP_DEST}"; then
        echo "ERROR: Failed to move VPNGuard.app into /Applications; restoring previous copy..." >&2
        if [[ -n "${backup_app}" && -e "${backup_app}" ]]; then
            mv "${backup_app}" "${VPNGUARD_APP_DEST}" || true
        fi
        exit 1
    fi

    if [[ -n "${backup_app}" && -e "${backup_app}" ]]; then
        rm -rf "${backup_app}"
    fi

    xattr -dr com.apple.quarantine "${VPNGUARD_APP_DEST}" 2>/dev/null || true

    echo "VPNGuard ${tag} installed to ${VPNGUARD_APP_DEST}."
    if (( no_open == 0 )); then
        open -a "${VPNGUARD_APP_DEST}"
    fi
}

main "$@"
