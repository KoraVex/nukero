#!/bin/bash
# Prepare pinned upstream Xray-core (SHA-256 verified binary) and custom minimal sing-box
# (built reproducibly from Go module verified via GOSUMDB + pinned h1: hash, ADR 0006)
# for the Nukero release bundle:
#
#   <dest>/sing-box                            (Mach-O, custom minimal tags)
#   <dest>/xray                                (Mach-O)
#   <dest>/LICENSES/sing-box.LICENSE           (GPL-3.0-or-later)
#   <dest>/LICENSES/sing-box.THIRD_PARTY.txt   (Go dependencies notices)
#   <dest>/LICENSES/Xray-core.LICENSE
#   <dest>/LICENSES/rulesets.NOTICE.txt        (sources + licenses of the bundled rule-sets)
#   <dest>/rulesets/*.srs                      (pinned sing-box binary rule-sets, ADR 0007; geoip-ru.srs is built
#                                               from the pinned RIPE NCC snapshot by build-geoip-ru.sh)
#   <dest>/VERSIONS                            (pinned versions + hashes + build tags)
#
# Usage: scripts/fetch-third-party.sh <dest-dir> [arch]
#   NUKERO_THIRD_PARTY_ARCHIVE_DIR=<dir>  use already-downloaded Xray archive from <dir> (offline / tests);
#                                           still verified against the pinned SHA-256.
# Any download, checksum, build, or architecture mismatch aborts with a non-zero exit code.
set -euo pipefail

SINGBOX_VERSION="1.14.10"
SINGBOX_MODULE_SUM="h1:+EvWcNH+p4hMNRlF0fV/nHEGWazL7EdiW6aUbrky8Sw="
SINGBOX_BUILD_TAGS="with_gvisor,with_clash_api,badlinkname,tfogo_checklinkname0"
SINGBOX_SOURCE_URL="https://github.com/SagerNet/sing-box/tree/v${SINGBOX_VERSION}"

XRAY_VERSION="26.11.9"

# Bundled sing-box rule-sets (ADR 0007): pinned to an immutable commit of each upstream `rule-set`
# branch and verified by SHA-256. Bump the commit and the hashes together; never point at a branch.
# geoip-ru.srs is NOT downloaded: scripts/build-geoip-ru.sh builds it from a pinned RIPE NCC snapshot.
GEOSITE_COMMIT="29e228229b5fa1a076f5bb02105788a294b3ddbb"
RULESETS=(
    "geosite-ru.srs|https://raw.githubusercontent.com/SagerNet/sing-geosite/${GEOSITE_COMMIT}/geosite-category-ru.srs|db80c555ebd6caf61b01a663997e3dce14e79c18816394149cf474f31ff84960"
    "geosite-category-ads-all.srs|https://raw.githubusercontent.com/SagerNet/sing-geosite/${GEOSITE_COMMIT}/geosite-category-ads-all.srs|09ee1b95769b26b8f7efc636f53026d9dc80ce22444221e848bc6602044f70c4"
)

DEST="${1:?usage: fetch-third-party.sh <dest-dir> [arch]}"
ARCH="${2:-${NUKERO_ARCH:-$(uname -m)}}"

case "${ARCH}" in
    arm64)
        XRAY_ASSET="Xray-macos-arm64-v8a.zip"
        XRAY_SHA256="233f0c66681cd0726f81a6b2b6ed6a5710869e312047b522e46ed53035bebd26"
        ;;
    *)
        echo "fetch-third-party: unsupported architecture '${ARCH}' (Nukero releases are Apple Silicon only)" >&2
        exit 2
        ;;
esac

XRAY_URL="https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/${XRAY_ASSET}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/backend-common.sh
source "${SCRIPT_DIR}/backend-common.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/nukero-third-party.XXXXXX")"
trap 'rm -rf "${WORK}" "${DEST}.partial.$$"' EXIT

obtain() {
    local asset="$1" url="$2" expected="$3"
    local out="${WORK}/${asset}"
    if [[ -n "${NUKERO_THIRD_PARTY_ARCHIVE_DIR:-}" ]]; then
        cp "${NUKERO_THIRD_PARTY_ARCHIVE_DIR}/${asset}" "${out}"
    else
        curl --fail --location --silent --show-error --retry 5 --retry-all-errors --connect-timeout 15 --speed-limit 1024 --speed-time 20 --proto '=https' --tlsv1.2 -o "${out}" "${url}"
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
read -r GEOIP_ASSET GEOIP_SNAPSHOT_SHA256 GEOIP_SRS_SHA256 GEOIP_SNAPSHOT_DATE < <("${SCRIPT_DIR}/build-geoip-ru.sh" --print-pins)
cat > "${STAGE}/LICENSES/rulesets.NOTICE.txt" <<NOTICE_EOF
Bundled sing-box rule-sets (binary .srs files, ADR 0007):
- geosite-ru.srs, geosite-category-ads-all.srs: SagerNet/sing-geosite @ ${GEOSITE_COMMIT}
  (GPL-3.0 tooling; domain data from v2fly/domain-list-community, MIT). Unmodified.
- geoip-ru.srs: built by Nukero (scripts/build-geoip-ru.sh) from the public delegated-extended
  statistics of the RIPE NCC, snapshot ${GEOIP_SNAPSHOT_DATE} (records RU|ipv4|allocated/assigned,
  aggregated to CIDR). Source: https://ftp.ripe.net/pub/stats/ripencc/ . No commercial geolocation
  database is used.
NOTICE_EOF

NUKERO_ARCH="${ARCH}" nukero_build_singbox \
    "${REPO_ROOT}" \
    "${SINGBOX_VERSION}" \
    "${SINGBOX_MODULE_SUM}" \
    "${SINGBOX_BUILD_TAGS}" \
    "${STAGE}/sing-box" \
    "${STAGE}/LICENSES/sing-box.LICENSE" \
    "${STAGE}/LICENSES/sing-box.THIRD_PARTY.txt"

require_macho_arch "${STAGE}/sing-box"
"${SCRIPT_DIR}/build-geoip-ru.sh" "${STAGE}/sing-box" "${STAGE}/rulesets/geoip-ru.srs"
RULESET_VERSIONS+="rule-set geoip-ru.srs sha256:${GEOIP_SRS_SHA256} built-from RIPE NCC ${GEOIP_ASSET} sha256:${GEOIP_SNAPSHOT_SHA256} https://ftp.ripe.net/pub/stats/ripencc/"$'\n'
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
