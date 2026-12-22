#!/bin/bash
set -euo pipefail

export PATH="/usr/bin:/bin:/usr/sbin:/sbin"

RUN_DIR="/var/run/nukero"
TOKEN_FILE="${RUN_DIR}/pf.token"
DESIRED_STATE_FILE="/var/db/nukero/desired_state"
ANCHOR_FILE="/etc/pf.anchors/nukero"
CAPTIVE_ANCHOR_FILE="/etc/pf.anchors/nukero-captive"
EGRESS_FILE="/usr/local/etc/nukero/pf.egress.conf"
LAN_ALLOW_TXT="/usr/local/etc/nukero/gid888_lan_allow.txt"
XRAY_CONF="/usr/local/etc/nukero/xray.json"
LOG_FILE="/var/log/nukero.log"

ACTION="on"
SKIP_DNS_SYNC=0
PF_LOCKED=0
PF_LOCK_FILE="${RUN_DIR}/pf-boot.lock"
PF_LOCK_WAIT_SEC=10
for arg in "$@"; do
    case "${arg}" in
        --no-dns-sync) SKIP_DNS_SYNC=1 ;;
        --pf-locked) PF_LOCKED=1 ;;
        on|off|flush|stop|captive|unlink) ACTION="${arg}" ;;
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
        echo "Nukero desired_state is OFF; skipping PF bootstrap."
        exit 0
    fi
fi

# Serialize every PF change. launchd (RunAtLoad), install.sh, `nukero on/off` and the captive pause can
# start this script at the same moment: concurrent `pfctl -a nukero -f` loads fail, and concurrent
# `pfctl -E` would overwrite pf.token and leak a PF reference. Only the PF work runs under the lock: the
# `nukero` calls below take the CLI state lock, and `nukero on` holds that lock while it runs this
# script, so taking it while holding the PF lock would invert the lock order.
if [[ "${PF_LOCKED}" -eq 0 ]]; then
    if [[ "${ACTION}" == "on" && ! -f "${EGRESS_FILE}" && -f "${XRAY_CONF}" && -x "/usr/local/bin/nukero" ]]; then
        /usr/local/bin/nukero server sync-pf >/dev/null 2>&1 || true
    fi
    PF_RC=0
    /usr/bin/lockf -k -s -t "${PF_LOCK_WAIT_SEC}" "${PF_LOCK_FILE}" "$0" "$@" --pf-locked || PF_RC=$?
    if [[ "${PF_RC}" -eq 75 ]]; then
        log "Error: another PF bootstrap held ${PF_LOCK_FILE} for more than ${PF_LOCK_WAIT_SEC}s (action=${ACTION})."
        echo "Nukero PF bootstrap is busy; try again." >&2
    fi
    if [[ "${PF_RC}" -ne 0 ]]; then
        exit "${PF_RC}"
    fi

    # On cold boot / LaunchDaemon start, ensure system DNS is synced to 1.1.1.1 (do not skip if sing-box is still starting)
    if [[ "${ACTION}" == "on" && "${SKIP_DNS_SYNC}" -eq 0 && -x "/usr/local/bin/nukero" ]]; then
        for _ in 1 2 3 4 5 6; do
            if ifconfig utun99 >/dev/null 2>&1; then
                break
            fi
            sleep 0.5
        done
        if DNS_OUT=$(/usr/local/bin/nukero dns-sync 2>&1); then
            log "Cold boot dns-sync: ${DNS_OUT}"
        else
            log "Warning: cold boot dns-sync failed: ${DNS_OUT}"
        fi
    fi
    exit 0
fi

# The caller holds pf-boot.lock. Preserve all unrelated anchors, including similarly named ones.
nukero_edit_pf() (
    set -euo pipefail
    local conf="$1" action="$2" saved="" staged="" expected="" loaded="" inode=""
    [[ -f "$conf" && ! -L "$conf" ]] || exit 1

    matches_loaded() {
        loaded="$(pfctl -sr)" || return 1
        if grep -Eq '^anchor "nukero"( |$)' <<<"$loaded"; then
            [[ "$action" == link ]]
        else
            [[ "$action" == unlink ]]
        fi
    }

    render_pf_conf() {
        awk -v mode="$action" '
        BEGIN {
            begin = "# BEGIN Nukero managed anchor"
            endmark = "# END Nukero managed anchor"
            jump = "anchor \"nukero\""
            load = "load anchor \"nukero\" from \"/etc/pf.anchors/nukero\""
        }
        function insert_block() {
            print begin; print jump; print load; print endmark
            inserted = 1
        }
        { lines[NR] = $0 }
        END {
            for (i=1; i<=NR; ++i) {
                if (lines[i] == begin && lines[i+1] == jump && lines[i+2] == load && lines[i+3] == endmark) {
                    i += 3; continue
                }
                if (lines[i] == "# Nukero anti-leak anchor" && lines[i+1] == jump && lines[i+2] == load) {
                    i += 2; continue
                }
                # Refuse ambiguous ownership instead of duplicating or deleting a custom rule.
                if (lines[i] == begin || lines[i] == endmark || lines[i] == jump || lines[i] == load) exit 2
                if (mode == "link" && !inserted && lines[i] ~ /^anchor "com\.apple\/\*"/) insert_block()
                print lines[i]
            }
            if (mode == "link" && !inserted) insert_block()
        }' "$1"
    }

    # Fast path: if conf already matches the desired render and the kernel ruleset matches,
    # avoid creating any temporary files in /etc or reloading /etc/pf.conf.
    local rendered_out
    rendered_out="$(render_pf_conf "$conf" && printf x)" || exit 1
    if printf '%s' "${rendered_out%x}" | cmp -s "$conf" - && matches_loaded; then
        exit 0
    fi

    saved="$(mktemp "$conf.saved.XXXXXX")"
    staged="$(mktemp "$conf.staged.XXXXXX")"
    trap 'rm -f "${staged:-}"' EXIT
    cp -p "$conf" "$saved"
    cp -p "$saved" "$staged"
    render_pf_conf "$saved" > "$staged" || { rm -f "$saved"; exit 1; }

    if cmp -s "$saved" "$staged" && matches_loaded; then
        rm -f "$saved"
        exit 0
    fi
    if ! pfctl -n -f "$staged" >/dev/null 2>&1 || ! cmp -s "$conf" "$saved"; then
        rm -f "$saved"
        exit 1
    fi
    expected="$(shasum -a 256 < "$staged")"
    inode="$(stat -f %i "$staged")"
    mv -f "$staged" "$conf"
    if pfctl -f "$conf" >/dev/null 2>&1 && matches_loaded; then
        rm -f "$saved"
        exit 0
    fi
    # Another tool may have edited pf.conf during the reload. Never roll back its changes.
    if [[ "$(stat -f %i "$conf")" == "$inode" && "$(shasum -a 256 < "$conf")" == "$expected" ]]; then
        mv -f "$saved" "$conf"
        pfctl -f "$conf" >/dev/null 2>&1 || echo "PF rollback reload failed" >&2
        if [[ "$action" == unlink ]]; then
            # Reloading the previous file can re-populate the now disarmed anchor.
            pfctl -a nukero -F all >/dev/null 2>&1 || echo "PF anchor cleanup failed" >&2
        fi
    else
        echo "PF changed concurrently. Previous configuration saved at $saved" >&2
    fi
    exit 1
)
# End PF editor

if [[ "$ACTION" == unlink ]]; then
    nukero_edit_pf /etc/pf.conf unlink
    exit 0
fi

if [[ "${ACTION}" == "off" || "${ACTION}" == "flush" || "${ACTION}" == "stop" ]]; then
    log "Flushing Nukero PF anchor rules (Kill-Switch OFF)..."
    # Flush anchors STRICTLY BEFORE releasing PF token so block rules never remain active under another service's PF token
    pfctl -a "nukero/egress" -F all 2>&1 | while read -r line; do log "pfctl egress flush: ${line}"; done || true
    pfctl -a nukero -F all 2>&1 | while read -r line; do log "pfctl flush: ${line}"; done || true
    if [[ -f "${TOKEN_FILE}" ]]; then
        TOKEN=$(tr -d '[:space:]' < "${TOKEN_FILE}" 2>/dev/null || true)
        if [[ -n "${TOKEN}" ]]; then
            pfctl -X "${TOKEN}" 2>/dev/null || { log "PF token release failed"; exit 1; }
        fi
        rm -f "${TOKEN_FILE}"
    fi
    echo "Nukero PF rules flushed (Kill-Switch OFF)."
    exit 0
fi

log "Starting Nukero PF bootstrap (action=${ACTION})..."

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

# 2. Ensure the kernel evaluates our anchor before Apple's wildcard.
nukero_edit_pf /etc/pf.conf link

if [[ "${ACTION}" == "captive" ]]; then
    # Flush Xray egress sub-anchor so GID 889 cannot send outbound traffic during Captive Portal
    pfctl -a "nukero/egress" -F all 2>&1 | while read -r line; do log "pfctl egress flush: ${line}"; done || true
    if [[ ! -f "${CAPTIVE_ANCHOR_FILE}" ]]; then
        log "Error: ${CAPTIVE_ANCHOR_FILE} not found; failing closed with ${ANCHOR_FILE}."
        [[ -f "${ANCHOR_FILE}" ]] && pfctl -a nukero -f "${ANCHOR_FILE}" >/dev/null 2>&1 || true
        exit 1
    fi
    if CAPTIVE_OUT=$(pfctl -a nukero -f "${CAPTIVE_ANCHOR_FILE}" 2>&1); then
        [[ -n "${CAPTIVE_OUT}" ]] && log "pfctl captive anchor: ${CAPTIVE_OUT}"
        pfctl -a nukero -t gid888_lan_allow -T flush 2>/dev/null || true
        log "Captive Portal anchor 'nukero-captive' loaded (GID 888/889/890 blocked, PF token preserved)."
        echo "Nukero Captive Portal PF rules initialized."
        exit 0
    else
        log "Error: failed to load ${CAPTIVE_ANCHOR_FILE}: ${CAPTIVE_OUT}; failing closed."
        [[ -f "${ANCHOR_FILE}" ]] && pfctl -a nukero -f "${ANCHOR_FILE}" >/dev/null 2>&1 || true
        exit 1
    fi
fi

if [[ ! -f "${ANCHOR_FILE}" ]]; then
    log "Error: ${ANCHOR_FILE} not found!"
    exit 1
fi

if ANCHOR_OUT=$(pfctl -a nukero -f "${ANCHOR_FILE}" 2>&1); then
    [[ -n "${ANCHOR_OUT}" ]] && log "pfctl anchor: ${ANCHOR_OUT}"
    log "Anchor 'nukero' successfully loaded."
else
    log "Error: failed to load anchor 'nukero': ${ANCHOR_OUT}"
    exit 1
fi

# 2b. Sync optional GID 888 LAN allowlist table (always flush if missing or empty)
if [[ -s "${LAN_ALLOW_TXT}" ]]; then
    if LAN_OUT=$(pfctl -a nukero -t gid888_lan_allow -T replace -f "${LAN_ALLOW_TXT}" 2>&1); then
        [[ -n "${LAN_OUT}" ]] && log "pfctl gid888_lan_allow: ${LAN_OUT}"
        log "Table 'gid888_lan_allow' loaded from ${LAN_ALLOW_TXT}."
    else
        log "Warning: failed to load gid888_lan_allow from ${LAN_ALLOW_TXT}: ${LAN_OUT}; flushing table."
        pfctl -a nukero -t gid888_lan_allow -T flush 2>/dev/null || true
    fi
else
    pfctl -a nukero -t gid888_lan_allow -T flush 2>/dev/null || true
    log "Table 'gid888_lan_allow' flushed (Zero-LAN)."
fi

# 3. Load dynamic egress sub-anchor (nukero/egress) for GID 889 (generated by `server sync-pf` before the lock)
if [[ -f "${EGRESS_FILE}" ]]; then
    if EGRESS_OUT=$(pfctl -a "nukero/egress" -f "${EGRESS_FILE}" 2>&1); then
        [[ -n "${EGRESS_OUT}" ]] && log "pfctl egress: ${EGRESS_OUT}"
        log "Sub-anchor 'nukero/egress' successfully loaded from ${EGRESS_FILE}."
    else
        log "Error: failed to load sub-anchor 'nukero/egress': ${EGRESS_OUT}"
        exit 1
    fi
else
    log "Warning: ${EGRESS_FILE} not found; Xray egress sub-anchor is empty."
fi

echo "Nukero PF rules initialized successfully."
