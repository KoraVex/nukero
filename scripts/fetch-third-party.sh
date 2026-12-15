#!/bin/bash
# Prepare pinned upstream Xray-core (SHA-256 verified binary) and custom minimal sing-box
# (built reproducibly from Go module verified via GOSUMDB + pinned h1: hash, ADR 0006)
# for the VPNGuard release bundle:
#
#   <dest>/sing-box                            (Mach-O, custom minimal tags)
#   <dest>/xray                                (Mach-O)
#   <dest>/LICENSES/sing-box.LICENSE           (GPL-3.0-or-later)
#   <dest>/LICENSES/sing-box.THIRD_PARTY.txt   (Go dependencies notices)
#   <dest>/LICENSES/Xray-core.LICENSE
#   <dest>/LICENSES/rulesets.NOTICE.txt        (sources + licenses of the bundled rule-sets)
#   <dest>/rulesets/*.srs                      (pinned sing-box binary rule-sets, ADR 0007)
#   <dest>/VERSIONS                            (pinned versions + hashes + build tags)
#
# Usage: scripts/fetch-third-party.sh <dest-dir> [arch]
#   VPNGUARD_THIRD_PARTY_ARCHIVE_DIR=<dir>  use already-downloaded Xray archive from <dir> (offline / tests);
#                                           still verified against the pinned SHA-256.
# Any download, checksum, build, or architecture mismatch aborts with a non-zero exit code.
set -euo pipefail

SINGBOX_VERSION="1.14.4"
SINGBOX_MODULE_SUM="h1:KV6J8v1zMUu7BZA93nD9HGMmQnNC46VTuYaKEHkP+gA="
SINGBOX_BUILD_TAGS="with_gvisor,with_clash_api,badlinkname,tfogo_checklinkname0"
SINGBOX_SOURCE_URL="https://github.com/SagerNet/sing-box/tree/v${SINGBOX_VERSION}"

XRAY_VERSION="26.11.9"

# Bundled sing-box rule-sets (ADR 0007): pinned to an immutable commit of each upstream `rule-set`
# branch and verified by SHA-256. Bump the commit and the hashes together; never point at a branch.
GEOSITE_COMMIT="29e228229b5fa1a076f5bb02105788a294b3ddbb"
GEOIP_COMMIT="c948ee42f8a031c96bda72b172dc97a9906083d5"
RULESETS=(
    "geosite-ru.srs|https://raw.githubusercontent.com/SagerNet/sing-geosite/${GEOSITE_COMMIT}/geosite-category-ru.srs|db80c555ebd6caf61b01a663997e3dce14e79c18816394149cf474f31ff84960"
    "geoip-ru.srs|https://raw.githubusercontent.com/SagerNet/sing-geoip/${GEOIP_COMMIT}/geoip-ru.srs|77bc1d9328af24e5e79cac3e0c6e6964695a7049c4d65e4beea858f0845595eb"
    "geosite-category-ads-all.srs|https://raw.githubusercontent.com/SagerNet/sing-geosite/${GEOSITE_COMMIT}/geosite-category-ads-all.srs|09ee1b95769b26b8f7efc636f53026d9dc80ce22444221e848bc6602044f70c4"
)

DEST="${1:?usage: fetch-third-party.sh <dest-dir> [arch]}"
ARCH="${2:-${VPNGUARD_ARCH:-$(uname -m)}}"

case "${ARCH}" in
    arm64)
        XRAY_ASSET="Xray-macos-arm64-v8a.zip"
        XRAY_SHA256="233f0c66681cd0726f81a6b2b6ed6a5710869e312047b522e46ed53035bebd26"
        ;;
    *)
        echo "fetch-third-party: unsupported architecture '${ARCH}' (VPNGuard releases are Apple Silicon only)" >&2
        exit 2
        ;;
esac

XRAY_URL="https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/${XRAY_ASSET}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/backend-common.sh
source "${SCRIPT_DIR}/backend-common.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vpnguard-third-party.XXXXXX")"
trap 'rm -rf "${WORK}" "${DEST}.partial.$$"' EXIT

obtain() {
    local asset="$1" url="$2" expected="$3"
    local out="${WORK}/${asset}"
    if [[ -n "${VPNGUARD_THIRD_PARTY_ARCHIVE_DIR:-}" ]]; then
        cp "${VPNGUARD_THIRD_PARTY_ARCHIVE_DIR}/${asset}" "${out}"
    else
        curl --fail --location --silent --show-error --retry 3 --proto '=https' --tlsv1.2 -o "${out}" "${url}"
    fi
    local actual
    actual="$(shasum -a 256 "${out}" | awk '{print $1}')"
    if [[ "${actual}" != "${expected}" ]]; then
        echo "fetch-third-party: SHA-256 mismatch for ${asset}: expected ${expected}, got ${actual}" >&2
        exit 1
    fi
    echo "${out}"
}

require_macho_arch() {
    local bin="$1"
    if ! file -b "${bin}" | grep -q "Mach-O"; then
        echo "fetch-third-party: ${bin} is not a Mach-O binary" >&2
        exit 1
    fi
    if ! lipo -archs "${bin}" 2>/dev/null | tr ' ' '\n' | grep -qx "${ARCH}"; then
        echo "fetch-third-party: ${bin} does not contain architecture ${ARCH}" >&2
        exit 1
    fi
}

# Verify Xray archive first (fast fail-closed check before invoking Go build).
XRAY_ARCHIVE="$(obtain "${XRAY_ASSET}" "${XRAY_URL}" "${XRAY_SHA256}")"

mkdir -p "${WORK}/xray"
ditto -x -k "${XRAY_ARCHIVE}" "${WORK}/xray"
require_macho_arch "${WORK}/xray/xray"

STAGE="${DEST}.partial.$$"
rm -rf "${STAGE}"
mkdir -p "${STAGE}/LICENSES" "${STAGE}/rulesets"

# Verify the pinned rule-sets before the (slow) sing-box build.
RULESET_VERSIONS=""
for entry in "${RULESETS[@]}"; do
    IFS='|' read -r rs_name rs_url rs_sha <<< "${entry}"
    rs_file="$(obtain "${rs_name}" "${rs_url}" "${rs_sha}")"
    install -m 644 "${rs_file}" "${STAGE}/rulesets/${rs_name}"
    RULESET_VERSIONS+="rule-set ${rs_name} sha256:${rs_sha} ${rs_url}"$'\n'
done
cat > "${STAGE}/LICENSES/rulesets.NOTICE.txt" <<EOF
Bundled sing-box rule-sets (unmodified binary .srs files, ADR 0007):
- geosite-ru.srs, geosite-category-ads-all.srs: SagerNet/sing-geosite @ ${GEOSITE_COMMIT}
  (GPL-3.0 tooling; domain data from v2fly/domain-list-community, MIT).
- geoip-ru.srs: SagerNet/sing-geoip @ ${GEOIP_COMMIT}
  (GPL-3.0 tooling; IP data derived from MaxMind GeoLite2 via Dreamacro/maxmind-geoip, CC BY-SA 4.0).
  This product includes GeoLite2 data created by MaxMind, available from https://www.maxmind.com
EOF

VPNGUARD_ARCH="${ARCH}" vpnguard_build_singbox \
    "${REPO_ROOT}" \
    "${SINGBOX_VERSION}" \
    "${SINGBOX_MODULE_SUM}" \
    "${SINGBOX_BUILD_TAGS}" \
    "${STAGE}/sing-box" \
    "${STAGE}/LICENSES/sing-box.LICENSE" \
    "${STAGE}/LICENSES/sing-box.THIRD_PARTY.txt"

require_macho_arch "${STAGE}/sing-box"
install -m 755 "${WORK}/xray/xray" "${STAGE}/xray"
install -m 644 "${WORK}/xray/LICENSE" "${STAGE}/LICENSES/Xray-core.LICENSE"

SINGBOX_BIN_SHA256="$(shasum -a 256 "${STAGE}/sing-box" | awk '{print $1}')"
cat > "${STAGE}/VERSIONS" <<EOF
sing-box ${SINGBOX_VERSION} custom(${SINGBOX_BUILD_TAGS}) mod:${SINGBOX_MODULE_SUM} bin-sha256:${SINGBOX_BIN_SHA256} ${SINGBOX_SOURCE_URL}
Xray-core ${XRAY_VERSION} ${XRAY_ASSET} sha256:${XRAY_SHA256} ${XRAY_URL}
${RULESET_VERSIONS%$'\n'}
EOF
rm -rf "${DEST}"
mv "${STAGE}" "${DEST}"

echo "fetch-third-party: sing-box ${SINGBOX_VERSION} (custom minimal), Xray-core ${XRAY_VERSION} (${ARCH}) verified into ${DEST}"
