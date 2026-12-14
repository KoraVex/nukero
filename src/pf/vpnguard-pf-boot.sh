#!/bin/bash
set -euo pipefail

export PATH="/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"

RUN_DIR="/var/run/vpnguard"
TOKEN_FILE="${RUN_DIR}/pf.token"
DESIRED_STATE_FILE="/var/db/vpnguard/desired_state"
ANCHOR_FILE="/etc/pf.anchors/vpnguard"
CAPTIVE_ANCHOR_FILE="/etc/pf.anchors/vpnguard-captive"
EGRESS_FILE="/usr/local/etc/vpnguard/pf.egress.conf"
LAN_ALLOW_TXT="/usr/local/etc/vpnguard/gid888_lan_allow.txt"
XRAY_CONF="/usr/local/etc/vpnguard/xray.json"
LOG_FILE="/var/log/vpnguard.log"

ACTION="on"
SKIP_DNS_SYNC=0
PF_LOCKED=0
PF_LOCK_FILE="${RUN_DIR}/pf-boot.lock"
PF_LOCK_WAIT_SEC=10
for arg in "$@"; do
    case "${arg}" in
        --no-dns-sync) SKIP_DNS_SYNC=1 ;;
        --pf-locked) PF_LOCKED=1 ;;
        on|off|flush|stop|captive) ACTION="${arg}" ;;
    esac
done

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "${LOG_FILE}" 2>/dev/null || echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

mkdir -p "${RUN_DIR}"
chmod 755 "${RUN_DIR}"

# Respect persistent desired_state=off on system boot / LaunchDaemon load (only for normal 'on' boot)
if [[ "${ACTION}" == "on" && -f "${DESIRED_STATE_FILE}" ]]; then
    DESIRED_STATE=$(tr -d '[:space:]' < "${DESIRED_STATE_FILE}" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)
    if [[ "${DESIRED_STATE}" == "off" ]]; then
        log "Desired state is OFF; skipping PF bootstrap."
        echo "VPNGuard desired_state is OFF; skipping PF bootstrap."
        exit 0
    fi
fi

# Serialize every PF change. launchd (RunAtLoad), install.sh, `vpnguard on/off` and the captive pause can
# start this script at the same moment: concurrent `pfctl -a vpnguard -f` loads fail, and concurrent
# `pfctl -E` would overwrite pf.token and leak a PF reference. Only the PF work runs under the lock: the
# `vpnguard` calls below take the CLI state lock, and `vpnguard on` holds that lock while it runs this
# script, so taking it while holding the PF lock would invert the lock order.
if [[ "${PF_LOCKED}" -eq 0 ]]; then
    if [[ "${ACTION}" == "on" && ! -f "${EGRESS_FILE}" && -f "${XRAY_CONF}" && -x "/usr/local/bin/vpnguard" ]]; then
        /usr/local/bin/vpnguard server sync-pf >/dev/null 2>&1 || true
    fi
    PF_RC=0
    /usr/bin/lockf -k -s -t "${PF_LOCK_WAIT_SEC}" "${PF_LOCK_FILE}" "$0" "$@" --pf-locked || PF_RC=$?
    if [[ "${PF_RC}" -eq 75 ]]; then
        log "Error: another PF bootstrap held ${PF_LOCK_FILE} for more than ${PF_LOCK_WAIT_SEC}s (action=${ACTION})."
        echo "VPNGuard PF bootstrap is busy; try again." >&2
    fi
    if [[ "${PF_RC}" -ne 0 ]]; then
        exit "${PF_RC}"
    fi

    # On cold boot / LaunchDaemon start, ensure system DNS is synced to 1.1.1.1 (do not skip if sing-box is still starting)
    if [[ "${ACTION}" == "on" && "${SKIP_DNS_SYNC}" -eq 0 && -x "/usr/local/bin/vpnguard" ]]; then
        for _ in 1 2 3 4 5 6; do
            if ifconfig utun99 >/dev/null 2>&1; then
                break
            fi
            sleep 0.5
        done
        if DNS_OUT=$(/usr/local/bin/vpnguard dns-sync 2>&1); then
            log "Cold boot dns-sync: ${DNS_OUT}"
        else
            log "Warning: cold boot dns-sync failed: ${DNS_OUT}"
        fi
    fi
    exit 0
fi

if [[ "${ACTION}" == "off" || "${ACTION}" == "flush" || "${ACTION}" == "stop" ]]; then
    log "Flushing VPNGuard PF anchor rules (Kill-Switch OFF)..."
    # Flush anchors STRICTLY BEFORE releasing PF token so block rules never remain active under another service's PF token
    pfctl -a "vpnguard/egress" -F all 2>&1 | while read -r line; do log "pfctl egress flush: ${line}"; done || true
    pfctl -a vpnguard -F all 2>&1 | while read -r line; do log "pfctl flush: ${line}"; done || true
    if [[ -f "${TOKEN_FILE}" ]]; then
        TOKEN=$(tr -d '[:space:]' < "${TOKEN_FILE}" 2>/dev/null || true)
        if [[ -n "${TOKEN}" ]]; then
            pfctl -X "${TOKEN}" 2>/dev/null || true
        fi
        rm -f "${TOKEN_FILE}"
    fi
    echo "VPNGuard PF rules flushed (Kill-Switch OFF)."
    exit 0
fi

log "Starting VPNGuard PF bootstrap (action=${ACTION})..."

# 1. Enable PF using reference counting (-E); reuse existing token only if PF is currently Enabled
PF_ENABLED=0
if pfctl -s info 2>/dev/null | grep -q "Status: Enabled"; then
    PF_ENABLED=1
fi

EXISTING_TOKEN=""
if [[ -f "${TOKEN_FILE}" ]]; then
    EXISTING_TOKEN=$(tr -d '[:space:]' < "${TOKEN_FILE}" 2>/dev/null || true)
fi

if [[ "${PF_ENABLED}" -eq 1 && -n "${EXISTING_TOKEN}" ]]; then
    log "PF already Enabled; reusing existing reference token ${EXISTING_TOKEN}."
else
    ENABLE_OUT=$(pfctl -E 2>&1 || true)
    log "pfctl -E output: ${ENABLE_OUT}"
    TOKEN=$(echo "${ENABLE_OUT}" | grep -i "Token" | awk '{print $NF}' || true)
    if [[ -n "${TOKEN}" ]]; then
        echo "${TOKEN}" > "${TOKEN_FILE}"
        chmod 600 "${TOKEN_FILE}"
        log "Saved PF reference token: ${TOKEN}"
    fi
fi

# 2. Self-healing check: ensure anchor is in /etc/pf.conf strictly before anchor "com.apple/*"
PF_CONF="/etc/pf.conf"
if [[ -f "${PF_CONF}" ]]; then
    NEEDS_REORDER=$(awk '
        /^anchor "vpnguard"/ { vg_line = NR }
        /^anchor "com\.apple\/\*"/ { apple_line = NR }
        END {
            if (vg_line == 0 || apple_line == 0 || vg_line > apple_line) print "1";
            else print "0";
        }
    ' "${PF_CONF}")

    if [[ "${NEEDS_REORDER}" == "1" ]]; then
        log "Restoring and re-ordering anchor in ${PF_CONF}..."
        PF_CONF_TMP="$(mktemp "${PF_CONF}.XXXXXX")"
        awk '
        tolower($0) ~ /vpnguard/ { next }
        /^anchor "com\.apple\/\*"/ && !inserted {
            print "# VPNGuard anti-leak anchor"
            print "anchor \"vpnguard\""
            print "load anchor \"vpnguard\" from \"/etc/pf.anchors/vpnguard\""
            print ""
            inserted = 1
        }
        { print }
        END {
            if (!inserted) {
                print ""
                print "# VPNGuard anti-leak anchor"
                print "anchor \"vpnguard\""
                print "load anchor \"vpnguard\" from \"/etc/pf.anchors/vpnguard\""
            }
        }
        ' "${PF_CONF}" > "${PF_CONF_TMP}"
        if ! PF_CHECK_OUT="$(pfctl -n -f "${PF_CONF_TMP}" 2>&1)"; then
            log "Error: regenerated ${PF_CONF} failed pfctl -n (${PF_CHECK_OUT}); original left untouched."
            rm -f "${PF_CONF_TMP}"
            exit 1
        fi
        chmod 644 "${PF_CONF_TMP}"
        mv "${PF_CONF_TMP}" "${PF_CONF}"
        if ! PF_LOAD_OUT="$(pfctl -f "${PF_CONF}" 2>&1)"; then
            log "Error: pfctl -f ${PF_CONF} failed: ${PF_LOAD_OUT}"
            exit 1
        fi
        log "Reloaded ${PF_CONF}"
    fi
fi

if [[ "${ACTION}" == "captive" ]]; then
    # Flush Xray egress sub-anchor so GID 889 cannot send outbound traffic during Captive Portal
    pfctl -a "vpnguard/egress" -F all 2>&1 | while read -r line; do log "pfctl egress flush: ${line}"; done || true
    if [[ ! -f "${CAPTIVE_ANCHOR_FILE}" ]]; then
        log "Error: ${CAPTIVE_ANCHOR_FILE} not found; failing closed with ${ANCHOR_FILE}."
        [[ -f "${ANCHOR_FILE}" ]] && pfctl -a vpnguard -f "${ANCHOR_FILE}" >/dev/null 2>&1 || true
        exit 1
    fi
    if CAPTIVE_OUT=$(pfctl -a vpnguard -f "${CAPTIVE_ANCHOR_FILE}" 2>&1); then
        [[ -n "${CAPTIVE_OUT}" ]] && log "pfctl captive anchor: ${CAPTIVE_OUT}"
        pfctl -a vpnguard -t gid888_lan_allow -T flush 2>/dev/null || true
        log "Captive Portal anchor 'vpnguard-captive' loaded (GID 888/889/890 blocked, PF token preserved)."
        echo "VPNGuard Captive Portal PF rules initialized."
        exit 0
    else
        log "Error: failed to load ${CAPTIVE_ANCHOR_FILE}: ${CAPTIVE_OUT}; failing closed."
        [[ -f "${ANCHOR_FILE}" ]] && pfctl -a vpnguard -f "${ANCHOR_FILE}" >/dev/null 2>&1 || true
        exit 1
    fi
fi

if [[ ! -f "${ANCHOR_FILE}" ]]; then
    log "Error: ${ANCHOR_FILE} not found!"
    exit 1
fi

if ANCHOR_OUT=$(pfctl -a vpnguard -f "${ANCHOR_FILE}" 2>&1); then
    [[ -n "${ANCHOR_OUT}" ]] && log "pfctl anchor: ${ANCHOR_OUT}"
    log "Anchor 'vpnguard' successfully loaded."
else
    log "Error: failed to load anchor 'vpnguard': ${ANCHOR_OUT}"
    exit 1
fi

# 2b. Sync optional GID 888 LAN allowlist table (always flush if missing or empty)
if [[ -s "${LAN_ALLOW_TXT}" ]]; then
    if LAN_OUT=$(pfctl -a vpnguard -t gid888_lan_allow -T replace -f "${LAN_ALLOW_TXT}" 2>&1); then
        [[ -n "${LAN_OUT}" ]] && log "pfctl gid888_lan_allow: ${LAN_OUT}"
        log "Table 'gid888_lan_allow' loaded from ${LAN_ALLOW_TXT}."
    else
        log "Warning: failed to load gid888_lan_allow from ${LAN_ALLOW_TXT}: ${LAN_OUT}; flushing table."
        pfctl -a vpnguard -t gid888_lan_allow -T flush 2>/dev/null || true
    fi
else
    pfctl -a vpnguard -t gid888_lan_allow -T flush 2>/dev/null || true
    log "Table 'gid888_lan_allow' flushed (Zero-LAN)."
fi

# 3. Load dynamic egress sub-anchor (vpnguard/egress) for GID 889 (generated by `server sync-pf` before the lock)
if [[ -f "${EGRESS_FILE}" ]]; then
    if EGRESS_OUT=$(pfctl -a "vpnguard/egress" -f "${EGRESS_FILE}" 2>&1); then
        [[ -n "${EGRESS_OUT}" ]] && log "pfctl egress: ${EGRESS_OUT}"
        log "Sub-anchor 'vpnguard/egress' successfully loaded from ${EGRESS_FILE}."
    else
        log "Error: failed to load sub-anchor 'vpnguard/egress': ${EGRESS_OUT}"
        exit 1
    fi
else
    log "Warning: ${EGRESS_FILE} not found; Xray egress sub-anchor is empty."
fi

RULES_COUNT=$(pfctl -a vpnguard -s rules 2>/dev/null | wc -l | tr -d ' ')
log "Anchor 'vpnguard' has ${RULES_COUNT} active rules."

echo "VPNGuard PF rules initialized successfully."
