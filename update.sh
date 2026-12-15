#!/bin/bash
# ==============================================================================
# update.sh - Native Two-Stage Updater for VPNGuard (User Build + Touch ID Backend)
# ==============================================================================
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "[!] Do not run update.sh as root/sudo. Run it as your regular user; Touch ID will be requested only if backend files changed." >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_PKG_DIR="${SCRIPT_DIR}/app/VPNGuardApp"
APP_BUNDLE_NAME="VPNGuard.app"
TARGET_APP="/Applications/${APP_BUNDLE_NAME}"
INSTALLED_BACKEND_HASH_FILE="/usr/local/etc/vpnguard/backend.sha256"
INSTALLED_FRONTEND_HASH_FILE="${TARGET_APP}/Contents/Resources/frontend.sha256"

DO_PULL=1
FORCE_APP=0
FORCE_BACKEND=0
CHECK_ONLY=0
FROM_APP_PID=""
RELAUNCH=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check)
            CHECK_ONLY=1
            shift
            ;;
        --no-pull)
            DO_PULL=0
            shift
            ;;
        --force)
            FORCE_APP=1
            FORCE_BACKEND=1
            shift
            ;;
        --force-app)
            FORCE_APP=1
            shift
            ;;
        --force-backend)
            FORCE_BACKEND=1
            shift
            ;;
        --from-app-pid)
            FROM_APP_PID="${2:-}"
            RELAUNCH=1
            shift 2
            ;;
        --relaunch)
            RELAUNCH=1
            shift
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

source "${SCRIPT_DIR}/scripts/backend-common.sh"
source "${SCRIPT_DIR}/scripts/frontend-common.sh"
ARCH="$(vpnguard_resolve_arch)"

compute_backend_hash() {
    vpnguard_compute_backend_hash "${SCRIPT_DIR}"
}

compute_frontend_hash() {
    vpnguard_compute_frontend_hash "${SCRIPT_DIR}"
}

read_trimmed_file() {
    local f="$1"
    if [[ -f "${f}" ]]; then
        tr -d '[:space:]' < "${f}" 2>/dev/null || true
    fi
}

run_with_timeout() {
    local timeout_sec="$1"
    shift
    local ticks=$(( timeout_sec * 5 ))
    "$@" &
    local pid=$!
    local i=0
    while kill -0 "${pid}" 2>/dev/null; do
        if (( i >= ticks )); then
            kill -TERM "${pid}" 2>/dev/null || true
            sleep 0.2
            kill -KILL "${pid}" 2>/dev/null || true
            wait "${pid}" 2>/dev/null || true
            return 124
        fi
        sleep 0.2
        (( i += 1 ))
    done
    local rc=0
    wait "${pid}" || rc=$?
    return "${rc}"
}

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "${s}"
}

REMOTE_AHEAD_COUNT=0
LOCAL_DIRTY=0
GIT_HEAD_SHORT=""
FETCH_FAILED=0

if [[ -d "${SCRIPT_DIR}/.git" ]]; then
    cd "${SCRIPT_DIR}"
    GIT_HEAD_SHORT="$(git rev-parse --short HEAD 2>/dev/null || true)"
    if [[ -n "$(git status --porcelain 2>/dev/null || true)" ]]; then
        LOCAL_DIRTY=1
    fi
    if [[ "${DO_PULL}" -eq 1 ]] && git remote get-url origin &>/dev/null; then
        if [[ "${CHECK_ONLY}" -eq 1 ]]; then
            if ! GIT_TERMINAL_PROMPT=0 run_with_timeout 5 git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=5 fetch --quiet origin >/dev/null 2>&1; then
                FETCH_FAILED=1
            fi
            if git rev-parse --abbrev-ref '@{u}' &>/dev/null; then
                REMOTE_AHEAD_COUNT="$(git rev-list --count 'HEAD..@{u}' 2>/dev/null || echo 0)"
            fi
        else
            echo "==> [1/4] Checking repository updates..."
            if [[ "${LOCAL_DIRTY}" -eq 0 ]]; then
                echo "    Pulling latest changes from origin (10s timeout)..."
                if GIT_TERMINAL_PROMPT=0 run_with_timeout 10 git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=5 pull --ff-only; then
                    GIT_HEAD_SHORT="$(git rev-parse --short HEAD 2>/dev/null || true)"
                else
                    echo "    [!] git pull timed out or failed (network?); continuing with local workspace."
                fi
            else
                echo "    [i] Local uncommitted changes detected; skipping git pull and checking local workspace hashes."
            fi
        fi
    elif [[ "${CHECK_ONLY}" -eq 0 ]]; then
        echo "==> [1/4] Skipping git pull; checking local workspace hashes."
    fi
fi

CURRENT_BACKEND_HASH="$(compute_backend_hash)"
INSTALLED_BACKEND_HASH="$(read_trimmed_file "${INSTALLED_BACKEND_HASH_FILE}")"
CURRENT_FRONTEND_HASH="$(compute_frontend_hash)"
INSTALLED_FRONTEND_HASH="$(read_trimmed_file "${INSTALLED_FRONTEND_HASH_FILE}")"

NEEDS_BACKEND_UPDATE=0
if [[ "${FORCE_BACKEND}" -eq 1 || -z "${INSTALLED_BACKEND_HASH}" || "${CURRENT_BACKEND_HASH}" != "${INSTALLED_BACKEND_HASH}" ]]; then
    NEEDS_BACKEND_UPDATE=1
fi

NEEDS_FRONTEND_UPDATE=0
if [[ "${FORCE_APP}" -eq 1 || ! -d "${TARGET_APP}" || -z "${INSTALLED_FRONTEND_HASH}" || "${CURRENT_FRONTEND_HASH}" != "${INSTALLED_FRONTEND_HASH}" ]]; then
    NEEDS_FRONTEND_UPDATE=1
fi

if [[ ! -x /usr/local/libexec/vpnguard-netwatch || ! -x /usr/local/bin/vpnguard || ! -x /usr/local/libexec/vpnguard-probe || ! -x /usr/local/libexec/vpnguard-gid890-exec ]]; then
    NEEDS_BACKEND_UPDATE=1
elif ! file -b /usr/local/bin/vpnguard 2>/dev/null | grep -q "Mach-O"; then
    NEEDS_BACKEND_UPDATE=1
fi

if [[ "${CHECK_ONLY}" -eq 1 ]]; then
    UPDATE_AVAILABLE=false
    if [[ "${NEEDS_BACKEND_UPDATE}" -eq 1 || "${NEEDS_FRONTEND_UPDATE}" -eq 1 || "${REMOTE_AHEAD_COUNT}" -gt 0 ]]; then
        UPDATE_AVAILABLE=true
    fi
    BACKEND_BOOL="false"; [[ "${NEEDS_BACKEND_UPDATE}" -eq 1 ]] && BACKEND_BOOL="true"
    FRONTEND_BOOL="false"; [[ "${NEEDS_FRONTEND_UPDATE}" -eq 1 ]] && FRONTEND_BOOL="true"
    DIRTY_BOOL="false"; [[ "${LOCAL_DIRTY}" -eq 1 ]] && DIRTY_BOOL="true"
    FETCH_BOOL="false"; [[ "${FETCH_FAILED}" -eq 1 ]] && FETCH_BOOL="true"
    printf '{\n  "updateAvailable": %s,\n  "backendUpdateNeeded": %s,\n  "frontendUpdateNeeded": %s,\n  "remoteAheadCount": %d,\n  "localDirty": %s,\n  "headCommit": "%s",\n  "installedBackendHash": "%s",\n  "currentBackendHash": "%s",\n  "installedFrontendHash": "%s",\n  "currentFrontendHash": "%s",\n  "fetchFailed": %s\n}\n' \
        "${UPDATE_AVAILABLE}" \
        "${BACKEND_BOOL}" \
        "${FRONTEND_BOOL}" \
        "${REMOTE_AHEAD_COUNT}" \
        "${DIRTY_BOOL}" \
        "$(json_escape "${GIT_HEAD_SHORT}")" \
        "$(json_escape "${INSTALLED_BACKEND_HASH:0:12}")" \
        "$(json_escape "${CURRENT_BACKEND_HASH:0:12}")" \
        "$(json_escape "${INSTALLED_FRONTEND_HASH:0:12}")" \
        "$(json_escape "${CURRENT_FRONTEND_HASH:0:12}")" \
        "${FETCH_BOOL}"
    exit 0
fi

echo "==> [2/4] Comparing installed version vs workspace..."
if [[ "${NEEDS_BACKEND_UPDATE}" -eq 0 && "${NEEDS_FRONTEND_UPDATE}" -eq 0 ]]; then
    echo "    ✓ VPNGuard is already up to date (backend: ${CURRENT_BACKEND_HASH:0:12}, app: ${CURRENT_FRONTEND_HASH:0:12})."
    echo "VPNGUARD_UP_TO_DATE"
    exit 0
fi

echo "==> [2.5/4] Resolving pinned Go toolchain, custom sing-box, and Xray (cached per pin)..."
# When launched from an already-running VPNGuard.app, never trust inherited build-cache env vars:
# an older app launched by a previous update.sh may still carry a stale pin in its environment.
if [[ -n "${FROM_APP_PID}" ]]; then
    unset VPNGUARD_BUILD_TOOLS_DIR VPNGUARD_THIRD_PARTY_DIR VPNGUARD_RULESETS_DIR
fi
# Pinned Go toolchain for vpnguard-awg and custom sing-box (build-only cache, fetched once per pin; never bundled).
if ! VPNGUARD_BUILD_TOOLS_DIR="$(vpnguard_ensure_build_tools_dir "${SCRIPT_DIR}")"; then
    echo "[!] Could not fetch the pinned Go toolchain (network?). Nothing was changed." >&2
    exit 1
fi
export VPNGUARD_BUILD_TOOLS_DIR
if ! VPNGUARD_THIRD_PARTY_DIR="$(vpnguard_ensure_third_party_dir "${SCRIPT_DIR}")"; then
    echo "[!] Could not fetch pinned third-party components (network?). Nothing was changed." >&2
    exit 1
fi
export VPNGUARD_THIRD_PARTY_DIR

STAGING_ROOT=""
STAGED_APP=""
BACKEND_STAGE_ROOT=""
SYNC_BACKUP_APP=""
SYNC_NEW_APP=""
SYNC_SWAP_COMPLETED=0

cleanup() {
    if [[ "${SYNC_SWAP_COMPLETED}" -eq 0 && -n "${SYNC_BACKUP_APP}" && ! -d "${TARGET_APP}" && -d "${SYNC_BACKUP_APP}" ]]; then
        mv "${SYNC_BACKUP_APP}" "${TARGET_APP}" 2>/dev/null || true
    fi
    [[ -n "${SYNC_NEW_APP}" ]] && rm -rf "${SYNC_NEW_APP}" 2>/dev/null || true
    [[ -n "${BACKEND_STAGE_ROOT}" ]] && rm -rf "${BACKEND_STAGE_ROOT}" || true
    [[ -n "${STAGING_ROOT}" ]] && rm -rf "${STAGING_ROOT}" || true
}
trap cleanup EXIT

if [[ "${NEEDS_FRONTEND_UPDATE}" -eq 1 ]]; then
    echo "==> [3/4] Building ${APP_BUNDLE_NAME} (${ARCH}) as user $(id -un)..."
    STAGING_ROOT="$(mktemp -d "/tmp/vpnguard-update.XXXXXX")"
    STAGED_APP="${STAGING_ROOT}/${APP_BUNDLE_NAME}"

    cd "${APP_PKG_DIR}"
    swift build -c release --arch "${ARCH}"

    vpnguard_assemble_app_bundle "${SCRIPT_DIR}" "${APP_PKG_DIR}/.build/release" "${STAGED_APP}"
else
    echo "==> [3/4] App bundle unchanged (${CURRENT_FRONTEND_HASH:0:12}); skipping Swift build."
fi

if [[ "${NEEDS_BACKEND_UPDATE}" -eq 1 ]]; then
    echo "==> [3.5/4] Updating system backend via macOS Authorization (Touch ID / Password)..."
    if [[ -n "${STAGED_APP}" && -x "${STAGED_APP}/Contents/Resources/backend/install.sh" ]]; then
        BACKEND_INSTALLER="${STAGED_APP}/Contents/Resources/backend/install.sh"
    else
        # Build native Swift backend binaries as the regular user when only the backend changed.
        echo "    Building Swift backend products (vpnguard-netwatch, vpnguard-cli, vpnguard-probe) for ${ARCH}..."
        (
            cd "${APP_PKG_DIR}"
            swift build -c release --arch "${ARCH}" --product vpnguard-netwatch
            swift build -c release --arch "${ARCH}" --product vpnguard-cli
            swift build -c release --arch "${ARCH}" --product vpnguard-probe
        )
        # Stage outside TCC-protected folders (e.g. ~/Desktop) so osascript administrator shell can read it
        BACKEND_STAGE_ROOT="$(mktemp -d "/tmp/vpnguard-backend.XXXXXX")"
        vpnguard_stage_backend_payload "${SCRIPT_DIR}" "${BACKEND_STAGE_ROOT}" \
            "${APP_PKG_DIR}/.build/release/vpnguard-netwatch" \
            "${APP_PKG_DIR}/.build/release/vpnguard-cli" \
            "${APP_PKG_DIR}/.build/release/vpnguard-probe"
        BACKEND_INSTALLER="${BACKEND_STAGE_ROOT}/install.sh"
    fi

    if ! (cd / && osascript - "${BACKEND_INSTALLER}" <<'APPLESCRIPT'
on run argv
    set installerPath to item 1 of argv
    do shell script "cd / && " & (quoted form of installerPath) & " --backend-only" with administrator privileges
end run
APPLESCRIPT
    )
    then
        echo "[!] Backend installation cancelled or failed." >&2
        exit 1
    fi
    if [[ -n "${BACKEND_STAGE_ROOT}" ]]; then
        rm -rf "${BACKEND_STAGE_ROOT}"
        BACKEND_STAGE_ROOT=""
    fi

    if pgrep -x vpnguard-xray >/dev/null 2>&1 || pgrep -x vpnguard-singbox >/dev/null 2>&1 || ifconfig utun99 >/dev/null 2>&1; then
        echo "    [i] Active VPN detected: reconnect VPNGuard (Off -> On) to apply updated backend binaries/configs cleanly."
    fi
else
    echo "    ✓ Backend files unchanged (${CURRENT_BACKEND_HASH:0:12}); Touch ID elevation skipped."
fi

if [[ "${NEEDS_FRONTEND_UPDATE}" -eq 1 ]]; then
    echo "==> [4/4] Installing ${APP_BUNDLE_NAME} atomically..."
    if [[ -n "${FROM_APP_PID}" ]]; then
        RELAUNCH_LOG_DIR="${HOME}/Library/Logs/VPNGuard"
        mkdir -p "${RELAUNCH_LOG_DIR}"
        RELAUNCH_LOG_FILE="${RELAUNCH_LOG_DIR}/update-relaunch.log"

        nohup /bin/bash -c '
            set -euo pipefail
            OLD_PID="$1"
            STAGING_ROOT="$2"
            STAGED_APP="$3"
            TARGET_APP="$4"
            BACKUP_APP="/Applications/.VPNGuard.app.old.$$"
            NEW_APP="/Applications/.VPNGuard.app.new.$$"
            SWAP_COMPLETED=0

            relaunch_cleanup() {
                if [[ "${SWAP_COMPLETED}" -eq 0 && ! -d "${TARGET_APP}" && -d "${BACKUP_APP}" ]]; then
                    mv "${BACKUP_APP}" "${TARGET_APP}" 2>/dev/null || true
                fi
                rm -rf "${NEW_APP}" "${STAGING_ROOT}" 2>/dev/null || true
            }
            trap relaunch_cleanup EXIT

            # Wait up to 10s for graceful exit, then SIGTERM (3s), then SIGKILL (0.5s)
            for _ in $(seq 1 50); do
                if ! kill -0 "${OLD_PID}" 2>/dev/null; then
                    break
                fi
                sleep 0.2
            done
            if kill -0 "${OLD_PID}" 2>/dev/null; then
                kill -TERM "${OLD_PID}" 2>/dev/null || true
                for _ in $(seq 1 15); do
                    if ! kill -0 "${OLD_PID}" 2>/dev/null; then
                        break
                    fi
                    sleep 0.2
                done
            fi
            if kill -0 "${OLD_PID}" 2>/dev/null; then
                kill -KILL "${OLD_PID}" 2>/dev/null || true
                sleep 0.5
            fi

            rm -rf "${NEW_APP}" "${BACKUP_APP}"
            if ! cp -R "${STAGED_APP}" "${NEW_APP}" || [[ ! -x "${NEW_APP}/Contents/MacOS/VPNGuardApp" ]]; then
                echo "[!] Failed to copy staged app bundle into ${NEW_APP}; keeping existing ${TARGET_APP}." >&2
                exit 1
            fi
            if [[ -d "${TARGET_APP}" ]]; then
                mv "${TARGET_APP}" "${BACKUP_APP}"
            fi
            if mv "${NEW_APP}" "${TARGET_APP}"; then
                SWAP_COMPLETED=1
                rm -rf "${BACKUP_APP}"
            else
                if [[ -d "${BACKUP_APP}" ]]; then
                    mv "${BACKUP_APP}" "${TARGET_APP}" || true
                fi
                exit 1
            fi
            env -u VPNGUARD_THIRD_PARTY_DIR -u VPNGUARD_BUILD_TOOLS_DIR -u VPNGUARD_RULESETS_DIR open -a "${TARGET_APP}"
        ' _ "${FROM_APP_PID}" "${STAGING_ROOT}" "${STAGED_APP}" "${TARGET_APP}" </dev/null >"${RELAUNCH_LOG_FILE}" 2>&1 &
        # Hand off STAGING_ROOT cleanup to the detached relaunch script
        STAGING_ROOT=""
        echo "VPNGUARD_RELAUNCH_SCHEDULED"
    else
        SYNC_BACKUP_APP="/Applications/.VPNGuard.app.old.$$"
        SYNC_NEW_APP="/Applications/.VPNGuard.app.new.$$"
        rm -rf "${SYNC_NEW_APP}" "${SYNC_BACKUP_APP}"
        if ! cp -R "${STAGED_APP}" "${SYNC_NEW_APP}" || [[ ! -x "${SYNC_NEW_APP}/Contents/MacOS/VPNGuardApp" ]]; then
            echo "[!] Failed to copy staged app bundle into ${SYNC_NEW_APP}; keeping existing ${TARGET_APP}." >&2
            exit 1
        fi
        if [[ -d "${TARGET_APP}" ]]; then
            mv "${TARGET_APP}" "${SYNC_BACKUP_APP}"
        fi
        if mv "${SYNC_NEW_APP}" "${TARGET_APP}"; then
            SYNC_SWAP_COMPLETED=1
            SYNC_NEW_APP=""
            rm -rf "${SYNC_BACKUP_APP}"
            SYNC_BACKUP_APP=""
        else
            if [[ -d "${SYNC_BACKUP_APP}" ]]; then
                mv "${SYNC_BACKUP_APP}" "${TARGET_APP}" || true
                SYNC_BACKUP_APP=""
            fi
            exit 1
        fi
        # A running app keeps its launch-time version in memory: left alone, it would compare GitHub
        # releases against that stale version (and could offer a rollback), so restart it as well.
        if [[ "${RELAUNCH}" -eq 1 ]] || pgrep -x VPNGuardApp >/dev/null 2>&1; then
            echo "    ↻ Restarting ${APP_BUNDLE_NAME} so the running app matches the installed bundle..."
            killall VPNGuardApp 2>/dev/null || true
            sleep 0.5
            env -u VPNGUARD_THIRD_PARTY_DIR -u VPNGUARD_BUILD_TOOLS_DIR -u VPNGUARD_RULESETS_DIR open -a "${TARGET_APP}"
        fi
        echo "==> Update completed successfully!"
    fi
else
    echo "==> [4/4] Backend updated; app restart not required."
fi
