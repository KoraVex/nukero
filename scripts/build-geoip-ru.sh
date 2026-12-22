#!/bin/bash
# Build geoip-ru.srs from open RIR statistics (no third-party geolocation database):
#   1. download the DATED, pinned RIPE NCC "delegated-ripencc-extended" snapshot and verify its SHA-256;
#   2. aggregate the RU|ipv4|allocated/assigned records to minimal CIDRs (src/geoip, pinned Go toolchain);
#   3. compile with the pinned sing-box (`rule-set compile`) and verify the output's SHA-256.
# The result is byte-for-byte reproducible; moving to a newer snapshot means bumping RIR_* and
# GEOIP_RU_SRS_SHA256 together (ADR 0007).
#
# Usage: scripts/build-geoip-ru.sh <sing-box-binary> <output.srs>
#        scripts/build-geoip-ru.sh --print-pins     (asset name, snapshot SHA-256, rule-set SHA-256)
#   NUKERO_THIRD_PARTY_ARCHIVE_DIR=<dir>  use an already-downloaded snapshot from <dir> (offline / tests);
#                                           still verified against the pinned SHA-256.
set -euo pipefail

# RIPE NCC statistics (public registry data). A dated archive never changes after publication.
RIR_SNAPSHOT_DATE="20261215"
RIR_ASSET="delegated-ripencc-extended-${RIR_SNAPSHOT_DATE}.bz2"
RIR_URL="https://ftp.ripe.net/pub/stats/ripencc/2026/${RIR_ASSET}"
RIR_SHA256="59b34fe3de3f8a5fe0038b1ec5579296d5ecda348b0d8e8f90c975740798c97b"
RIR_COUNTRY="RU"
# SHA-256 of the compiled rule-set the snapshot above must produce.
GEOIP_RU_SRS_SHA256="4f6297a22fbaa811d87e0c592e2e7190f5e986f1b0d0539cbb3c9fd36a08e43f"

if [[ "${1:-}" == "--print-pins" ]]; then
    printf '%s %s %s %s\n' "${RIR_ASSET}" "${RIR_SHA256}" "${GEOIP_RU_SRS_SHA256}" "${RIR_SNAPSHOT_DATE}"
    exit 0
fi
SINGBOX="${1:?usage: build-geoip-ru.sh <sing-box-binary> <output.srs>}"
OUT="${2:?usage: build-geoip-ru.sh <sing-box-binary> <output.srs>}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/backend-common.sh
source "${SCRIPT_DIR}/backend-common.sh"

[[ -x "${SINGBOX}" ]] || { echo "build-geoip-ru: ${SINGBOX} is not executable" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/nukero-geoip.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT

SNAPSHOT="${WORK}/${RIR_ASSET}"
if [[ -n "${NUKERO_THIRD_PARTY_ARCHIVE_DIR:-}" ]]; then
    cp "${NUKERO_THIRD_PARTY_ARCHIVE_DIR}/${RIR_ASSET}" "${SNAPSHOT}"
else
    curl --fail --location --silent --show-error --retry 5 --retry-all-errors --connect-timeout 15 --speed-limit 1024 --speed-time 20 --proto '=https' --tlsv1.2 -o "${SNAPSHOT}" "${RIR_URL}"
fi
actual="$(shasum -a 256 "${SNAPSHOT}" | awk '{print $1}')"
if [[ "${actual}" != "${RIR_SHA256}" ]]; then
    echo "build-geoip-ru: SHA-256 mismatch for ${RIR_ASSET}: expected ${RIR_SHA256}, got ${actual}" >&2
    exit 1
fi

ARCH="${NUKERO_ARCH:-$(uname -m)}"
case "${ARCH}" in
    arm64) GOARCH="arm64" ;;
    *) echo "build-geoip-ru: unsupported architecture '${ARCH}'" >&2; exit 2 ;;
esac
TOOLS="$(nukero_ensure_build_tools_dir "${REPO_ROOT}")"
(cd "${REPO_ROOT}/src/geoip" && _nukero_awg_go "${TOOLS}" "${GOARCH}" build -ldflags="-s -w -buildid=" \
    -o "${WORK}/rir-geoip" ./cmd/rir-geoip) || { echo "build-geoip-ru: go build failed" >&2; exit 1; }

"${WORK}/rir-geoip" -in "${SNAPSHOT}" -cc "${RIR_COUNTRY}" -out "${WORK}/geoip-ru.json"
"${SINGBOX}" rule-set compile --output "${WORK}/geoip-ru.srs" "${WORK}/geoip-ru.json"

actual="$(shasum -a 256 "${WORK}/geoip-ru.srs" | awk '{print $1}')"
if [[ "${actual}" != "${GEOIP_RU_SRS_SHA256}" ]]; then
    echo "build-geoip-ru: compiled rule-set differs from the pin: expected ${GEOIP_RU_SRS_SHA256}, got ${actual}" >&2
    exit 1
fi
mkdir -p "$(dirname "${OUT}")"
install -m 644 "${WORK}/geoip-ru.srs" "${OUT}"
echo "build-geoip-ru: geoip-ru.srs built from RIPE NCC ${RIR_ASSET} (sha256 ${actual})"
