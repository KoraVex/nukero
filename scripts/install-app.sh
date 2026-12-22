#!/bin/bash
# Nukero macOS Installer (Apple Silicon, macOS 14+)
# Downloads the latest signed GitHub Release, verifies SHA-256 and Ed25519 signature,
# and atomically installs /Applications/Nukero.app without sudo.

set -euo pipefail

# Must stay in sync with GitHubReleaseUpdater.trustedPublicKeysBase64
NUKERO_TRUSTED_PUBKEYS=(
    "0w4BgAN4QL+j4ta+NHSKL29yCpP+f7SLGhz2DhJyJ2E="
    "YqTMaFTozwgea2LGbnksoXbEps8kK0oafdmlut5i/Hg="
)

NUKERO_REPO="KoraVex/nukero"
NUKERO_APP_DEST="/Applications/Nukero.app"

usage() {
    cat <<'EOF'
Usage: install-app.sh [OPTIONS]

Options:
  --tag <vX.Y.Z>      Install a specific release tag instead of latest
  --verify-only       Verify local ZIP, .sha256 and .sig in the current directory and exit
  --no-open           Do not launch Nukero.app after installation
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

EOF
        return 1
    fi

    local keys_joined=""
    local key
    for key in "${NUKERO_TRUSTED_PUBKEYS[@]}"; do
        keys_joined+="${key},"
    done
    keys_joined="${keys_joined%,}"

    NUKERO_ZIP_PATH="${zip_path}" \
    NUKERO_SIG_PATH="${sig_path}" \
    NUKERO_PUBKEYS="${keys_joined}" \
    swift -e '
import Foundation
import CryptoKit

let env = ProcessInfo.processInfo.environment
guard let zipPath = env["NUKERO_ZIP_PATH"],
      let sigPath = env["NUKERO_SIG_PATH"],
      let keysRaw = env["NUKERO_PUBKEYS"] else {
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
    fputs("ERROR: Ed25519 signature verification FAILED against all trusted Nukero keys!\n", stderr)
    exit(1)
}
'
}

resolve_latest_tag() {
    local latest_url="https://github.com/${NUKERO_REPO}/releases/latest"
    local location
    location="$(
        curl -fsSI --proto '=https' --tlsv1.2 --retry 5 --retry-all-errors --connect-timeout 15 --speed-limit 1024 --speed-time 20 "${latest_url}" \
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

verify_archive() {
    local dir="$1" asset=Nukero-macos-arm64.zip
    (cd "$dir" && shasum -a 256 "$asset" | cmp - "$asset.sha256") || {
        echo "ERROR: SHA-256 mismatch or invalid digest file." >&2
        return 1
    }
    verify_ed25519_signature "$dir/$asset" "$dir/$asset.sig"
}

main() {
    local requested_tag=""
    local verify_only=0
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
            --verify-only)
                verify_only=1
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

    if (( verify_only )); then
        verify_archive "$PWD"
        return
    fi

    local os_name arch macos_ver macos_major
    os_name="$(uname -s)"
    if [[ "${os_name}" != "Darwin" ]]; then
        echo "ERROR: Nukero requires macOS (detected: ${os_name})." >&2
        exit 1
    fi

    arch="$(uname -m)"
    if [[ "${arch}" != "arm64" ]]; then
        echo "ERROR: Nukero supports Apple Silicon (arm64) only (detected: ${arch})." >&2
        exit 1
    fi

    macos_ver="$(sw_vers -productVersion)"
    macos_major="${macos_ver%%.*}"
    if [[ ! "${macos_major}" =~ ^[0-9]+$ ]] || (( macos_major < 14 )); then
        echo "ERROR: Nukero requires macOS 14.0 (Sonoma) or newer (detected: ${macos_ver})." >&2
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
        echo "Resolving latest Nukero release..."
        tag="$(resolve_latest_tag)"
    fi

    local expected_version="${tag#v}"
    local base_url="https://github.com/${NUKERO_REPO}/releases/download/${tag}"
    local asset_name="Nukero-macos-arm64.zip"

    local tmpdir
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/nukero-install.XXXXXX")"
    # EXIT runs after main returns and its local tmpdir has gone out of scope.
    readonly NUKERO_INSTALL_TMPDIR="$tmpdir"
    trap 'rm -rf -- "$NUKERO_INSTALL_TMPDIR"' EXIT

    echo "Downloading Nukero ${tag}..."
    curl --proto '=https' --tlsv1.2 --fail --location --retry 5 --retry-all-errors --connect-timeout 15 --speed-limit 1024 --speed-time 20 -sS \
        -o "${tmpdir}/${asset_name}" "${base_url}/${asset_name}"
    curl --proto '=https' --tlsv1.2 --fail --location --retry 5 --retry-all-errors --connect-timeout 15 --speed-limit 1024 --speed-time 20 -sS \
        -o "${tmpdir}/${asset_name}.sha256" "${base_url}/${asset_name}.sha256"
    curl --proto '=https' --tlsv1.2 --fail --location --retry 5 --retry-all-errors --connect-timeout 15 --speed-limit 1024 --speed-time 20 -sS \
        -o "${tmpdir}/${asset_name}.sig" "${base_url}/${asset_name}.sig"

    verify_archive "${tmpdir}"

    echo "Extracting Nukero.app..."
    local extract_dir="${tmpdir}/extracted"
    mkdir -p "${extract_dir}"
    ditto -x -k "${tmpdir}/${asset_name}" "${extract_dir}"

    local staged_app="${extract_dir}/Nukero.app"
    if [[ ! -d "${staged_app}" ]]; then
        echo "ERROR: Archive did not contain Nukero.app" >&2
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

    if pgrep -x NukeroApp >/dev/null 2>&1; then
        echo "Closing running Nukero..."
        osascript -e 'tell application "Nukero" to quit' >/dev/null 2>&1 || true
        local waited=0
        while pgrep -x NukeroApp >/dev/null 2>&1 && (( waited < 25 )); do
            sleep 0.2
            waited=$((waited + 1))
        done
    fi

    echo "Installing to ${NUKERO_APP_DEST}..."
    local backup_app=""
    if [[ -e "${NUKERO_APP_DEST}" ]]; then
        backup_app="/Applications/.Nukero.app.backup.$$"
        rm -rf "${backup_app}"
        mv "${NUKERO_APP_DEST}" "${backup_app}"
    fi

    if ! mv "${staged_app}" "${NUKERO_APP_DEST}"; then
        echo "ERROR: Failed to move Nukero.app into /Applications; restoring previous copy..." >&2
        if [[ -n "${backup_app}" && -e "${backup_app}" ]]; then
            mv "${backup_app}" "${NUKERO_APP_DEST}" || true
        fi
        exit 1
    fi

    if [[ -n "${backup_app}" && -e "${backup_app}" ]]; then
        rm -rf "${backup_app}"
    fi


    echo "Nukero ${tag} installed to ${NUKERO_APP_DEST}."
    if (( no_open == 0 )); then
        open -a "${NUKERO_APP_DEST}"
    fi
}

main "$@"
