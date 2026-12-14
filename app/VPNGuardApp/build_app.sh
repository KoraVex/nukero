#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
APP_BUNDLE_NAME="VPNGuard.app"
BUILD_DIR="${SCRIPT_DIR}/.build/release"
STAGING_ROOT="$(mktemp -d "/tmp/vpnguard-build.XXXXXX")"
OUTPUT_APP="${STAGING_ROOT}/${APP_BUNDLE_NAME}"
TARGET_APP="/Applications/${APP_BUNDLE_NAME}"

VERSION="3.0.0"
if [[ -f "${REPO_ROOT}/VERSION" ]]; then
    VERSION="$(tr -d '[:space:]' < "${REPO_ROOT}/VERSION")"
fi

BACKUP_APP=""
STAGED_TARGET=""
SWAP_COMPLETED=0

cleanup() {
    if [[ "${SWAP_COMPLETED}" -eq 0 && -n "${BACKUP_APP}" && ! -d "${TARGET_APP}" && -d "${BACKUP_APP}" ]]; then
        mv "${BACKUP_APP}" "${TARGET_APP}" 2>/dev/null || true
    fi
    [[ -n "${STAGED_TARGET}" ]] && rm -rf "${STAGED_TARGET}" 2>/dev/null || true
    rm -rf "${STAGING_ROOT}"
}
trap cleanup EXIT

source "${REPO_ROOT}/scripts/frontend-common.sh"
source "${REPO_ROOT}/scripts/backend-common.sh"
VPNGUARD_BUILD_TOOLS_DIR="$(vpnguard_ensure_build_tools_dir "${REPO_ROOT}")"
export VPNGUARD_BUILD_TOOLS_DIR
VPNGUARD_THIRD_PARTY_DIR="$(vpnguard_ensure_third_party_dir "${REPO_ROOT}")"
export VPNGUARD_THIRD_PARTY_DIR
ARCH="$(vpnguard_resolve_arch)"

echo "==> Building VPNGuardApp v${VERSION} (Release ${ARCH})..."
cd "${SCRIPT_DIR}"
swift build -c release --arch "${ARCH}"

echo "==> Assembling & ad-hoc signing ${APP_BUNDLE_NAME} in ${STAGING_ROOT}..."
vpnguard_assemble_app_bundle "${REPO_ROOT}" "${BUILD_DIR}" "${OUTPUT_APP}" "${VERSION}"

echo "==> Installing atomically to ${TARGET_APP}..."
BACKUP_APP="/Applications/.${APP_BUNDLE_NAME}.old.$$"
STAGED_TARGET="/Applications/.${APP_BUNDLE_NAME}.new.$$"
rm -rf "${STAGED_TARGET}" "${BACKUP_APP}"
if ! cp -R "${OUTPUT_APP}" "${STAGED_TARGET}" || [[ ! -x "${STAGED_TARGET}/Contents/MacOS/VPNGuardApp" ]]; then
    echo "[!] Failed to stage ${APP_BUNDLE_NAME} into /Applications" >&2
    exit 1
fi

if [[ -d "${TARGET_APP}" ]]; then
    mv "${TARGET_APP}" "${BACKUP_APP}"
fi
if mv "${STAGED_TARGET}" "${TARGET_APP}"; then
    SWAP_COMPLETED=1
    STAGED_TARGET=""
    rm -rf "${BACKUP_APP}"
    BACKUP_APP=""
else
    echo "[!] Atomic swap failed; restoring previous ${TARGET_APP}..." >&2
    if [[ -d "${BACKUP_APP}" ]]; then
        mv "${BACKUP_APP}" "${TARGET_APP}" || true
        BACKUP_APP=""
    fi
    exit 1
fi

echo "==> VPNGuard.app v${VERSION} build and installation completed successfully!"
echo "    (Auto-start at login is managed via ~/Library/LaunchAgents/com.vpnguard.app.plist inside the app)"
ls -ld "${TARGET_APP}"
