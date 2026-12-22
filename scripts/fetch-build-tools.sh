#!/bin/bash
# Download the pinned Go toolchain that builds nukero-awg (src/awg), verify the archive against its
# pinned SHA-256 (taken from https://go.dev/dl/?mode=json), and lay it out as:
#
#   <dest>/go/        (GOROOT: bin/go, src, pkg)
#   <dest>/VERSIONS   (pinned version + archive hash)
#
# The toolchain is a build-time tool only: it lives in a cache (see nukero_ensure_build_tools_dir in
# scripts/backend-common.sh) and is never copied into the app bundle or third_party/.
#
# Usage: scripts/fetch-build-tools.sh <dest-dir> [arch]
#   NUKERO_BUILD_TOOLS_ARCHIVE_DIR=<dir>  use an already-downloaded archive from <dir> (offline / tests);
#                                           it is still verified against the pinned hash.
# Any download, checksum, extraction, or version mismatch aborts with a non-zero exit code.
set -euo pipefail

GO_VERSION="1.27.5"

DEST="${1:?usage: fetch-build-tools.sh <dest-dir> [arch]}"
ARCH="${2:-${NUKERO_ARCH:-$(uname -m)}}"

case "${ARCH}" in
    arm64)
        GO_ASSET="go${GO_VERSION}.darwin-arm64.tar.gz"
        GO_SHA256="fc3e42ad253316ca380b8c79650e5949a2070035240bcba14020400eef19d2b0"
        ;;
    *)
        echo "fetch-build-tools: unsupported architecture '${ARCH}' (Nukero releases are Apple Silicon only)" >&2
        exit 2
        ;;
esac

GO_URL="https://go.dev/dl/${GO_ASSET}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/nukero-build-tools.XXXXXX")"
trap 'rm -rf "${WORK}" "${DEST}.partial.$$"' EXIT

ARCHIVE="${WORK}/${GO_ASSET}"
if [[ -n "${NUKERO_BUILD_TOOLS_ARCHIVE_DIR:-}" ]]; then
    cp "${NUKERO_BUILD_TOOLS_ARCHIVE_DIR}/${GO_ASSET}" "${ARCHIVE}"
else
    curl --fail --location --silent --show-error --retry 5 --retry-all-errors --connect-timeout 15 --speed-limit 1024 --speed-time 20 --proto '=https' --tlsv1.2 -o "${ARCHIVE}" "${GO_URL}"
fi
ACTUAL="$(shasum -a 256 "${ARCHIVE}" | awk '{print $1}')"
if [[ "${ACTUAL}" != "${GO_SHA256}" ]]; then
    echo "fetch-build-tools: SHA-256 mismatch for ${GO_ASSET}: expected ${GO_SHA256}, got ${ACTUAL}" >&2
    exit 1
fi

PARTIAL="${DEST}.partial.$$"
rm -rf "${PARTIAL}"
mkdir -p "${PARTIAL}"
tar -xzf "${ARCHIVE}" -C "${PARTIAL}"
if [[ ! -x "${PARTIAL}/go/bin/go" ]]; then
    echo "fetch-build-tools: archive did not contain go/bin/go" >&2
    exit 1
fi
GOT_VERSION="$(GOTOOLCHAIN=local "${PARTIAL}/go/bin/go" env GOVERSION)"
if [[ "${GOT_VERSION}" != "go${GO_VERSION}" ]]; then
    echo "fetch-build-tools: toolchain reports ${GOT_VERSION}, pinned go${GO_VERSION}" >&2
    exit 1
fi
printf 'go %s %s\n' "${GO_VERSION}" "${GO_SHA256}" > "${PARTIAL}/VERSIONS"

# Replace atomically, keeping module/build caches that live next to the toolchain.
mkdir -p "${DEST}"
rm -rf "${DEST}/go.old.$$"
if [[ -d "${DEST}/go" ]]; then
    mv "${DEST}/go" "${DEST}/go.old.$$"
fi
mv "${PARTIAL}/go" "${DEST}/go"
mv "${PARTIAL}/VERSIONS" "${DEST}/VERSIONS"
rm -rf "${DEST}/go.old.$$"

echo "fetch-build-tools: Go ${GO_VERSION} (${ARCH}) verified into ${DEST}"
