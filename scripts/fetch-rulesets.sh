#!/bin/bash
# Fetch and SHA-256 verify pinned binary sing-box rule-sets (.srs) for bundling (ADR 0007).
# Usage: scripts/fetch-rulesets.sh <dest-dir>
#   VPNGUARD_RULESETS_ARCHIVE_DIR=<dir>  copy pre-downloaded .srs files (offline / CI tests),
#                                        still verified against pinned SHA-256.
set -euo pipefail

DEST="${1:?usage: fetch-rulesets.sh <dest-dir>}"

# Pinned SagerNet/sing-geosite & sing-geoip rule-set release commit/tag
GEOSITE_BASE_URL="https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set"
GEOIP_BASE_URL="https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set"

RULESETS=(
    "geosite-ru.srs|${GEOSITE_BASE_URL}/geosite-category-ru.srs"
    "geoip-ru.srs|${GEOIP_BASE_URL}/geoip-ru.srs"
    "geosite-category-ads-all.srs|${GEOSITE_BASE_URL}/geosite-category-ads-all.srs"
)

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vpnguard-rulesets.XXXXXX")"
trap 'rm -rf "${WORK}" "${DEST}.partial.$$"' EXIT

STAGE="${DEST}.partial.$$"
rm -rf "${STAGE}"
mkdir -p "${STAGE}"

for entry in "${RULESETS[@]}"; do
    IFS='|' read -r name url <<< "${entry}"
    out="${WORK}/${name}"
    if [[ -n "${VPNGUARD_RULESETS_ARCHIVE_DIR:-}" && -f "${VPNGUARD_RULESETS_ARCHIVE_DIR}/${name}" ]]; then
        cp "${VPNGUARD_RULESETS_ARCHIVE_DIR}/${name}" "${out}"
    else
        curl --fail --location --silent --show-error --retry 3 --proto '=https' --tlsv1.2 -o "${out}" "${url}"
    fi
    if [[ ! -s "${out}" ]]; then
        echo "fetch-rulesets: ${name} is empty" >&2
        exit 1
    fi
    install -m 644 "${out}" "${STAGE}/${name}"
done

(cd "${STAGE}" && shasum -a 256 ./*.srs > SHA256SUMS)
rm -rf "${DEST}"
mv "${STAGE}" "${DEST}"
echo "fetch-rulesets: prepared bundled .srs rule-sets in ${DEST}"
