#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
APP_BUNDLE_NAME="Nukero.app"
BUILD_DIR="${SCRIPT_DIR}/.build/release"
STAGING_ROOT="$(mktemp -d "/tmp/nukero-build.XXXXXX")"
OUTPUT_APP="${STAGING_ROOT}/${APP_BUNDLE_NAME}"
TARGET_APP="/Applications/${APP_BUNDLE_NAME}"

source "${REPO_ROOT}/scripts/frontend-common.sh"
source "${REPO_ROOT}/scripts/backend-common.sh"

cleanup() {
    nukero_recover_app_swap
    rm -rf "${STAGING_ROOT}"
}
trap cleanup EXIT

VERSION="$(nukero_read_version "${REPO_ROOT}")"
NUKERO_BUILD_TOOLS_DIR="$(nukero_ensure_build_tools_dir "${REPO_ROOT}")"
export NUKERO_BUILD_TOOLS_DIR
NUKERO_THIRD_PARTY_DIR="$(nukero_ensure_third_party_dir "${REPO_ROOT}")"
export NUKERO_THIRD_PARTY_DIR
ARCH="$(nukero_resolve_arch)"

echo "==> Building NukeroApp v${VERSION} (Release ${ARCH})..."
cd "${SCRIPT_DIR}"
swift build -c release --arch "${ARCH}"

echo "==> Assembling & ad-hoc signing ${APP_BUNDLE_NAME} in ${STAGING_ROOT}..."
nukero_assemble_app_bundle "${REPO_ROOT}" "${BUILD_DIR}" "${OUTPUT_APP}" "${VERSION}"

echo "==> Installing atomically to ${TARGET_APP}..."
nukero_swap_app_bundle "${OUTPUT_APP}" "${TARGET_APP}"

echo "==> Nukero.app v${VERSION} build and installation completed successfully!"
echo "    (Auto-start at login is managed via ~/Library/LaunchAgents/com.nukero.app.plist inside the app)"
ls -ld "${TARGET_APP}"
