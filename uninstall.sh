#!/bin/bash
# ==============================================================================
# uninstall.sh - Clean uninstaller for Nukero on macOS
# ==============================================================================
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

C_RESET="\033[0m"
C_BOLD="\033[1m"
C_RED="\033[31m"
C_GREEN="\033[32m"
C_YELLOW="\033[33m"
C_CYAN="\033[36m"

# --from-app: started by Nukero.app itself (Settings → Данные → «Удалить Nukero…»), which waits for
# the result and quits on its own. The app and its login agent are then left running, never killed
# here: killing the app mid-run would hide the outcome from the user.
FROM_APP=0
for arg in "$@"; do
    case "${arg}" in
        --from-app) FROM_APP=1 ;;
        *)
            echo "Usage: sudo ./uninstall.sh [--from-app]" >&2
            exit 2
            ;;
    esac
done

echo -e "\n${C_BOLD}${C_CYAN}=== 🛡️  Uninstalling Nukero ===${C_RESET}\n"

if [[ $EUID -ne 0 ]]; then
    echo -e "${C_RED}[!] Error: This uninstaller must be run as root.${C_RESET}"
    echo -e "${C_YELLOW}[i] Please run: sudo ./uninstall.sh${C_RESET}\n"
    exit 1
fi

TARGET_USER="${SUDO_USER:-}"
if [[ -z "${TARGET_USER}" || "${TARGET_USER}" == "root" ]]; then
    CONSOLE_USER="$(stat -f '%Su' /dev/console 2>/dev/null || true)"
    if [[ -n "${CONSOLE_USER}" && "${CONSOLE_USER}" != "root" ]]; then
        TARGET_USER="${CONSOLE_USER}"
    else
        TARGET_USER="$(id -un)"
    fi
fi
TARGET_UID="$(id -u "${TARGET_USER}" 2>/dev/null || true)"
TARGET_HOME=$(dscl . -read "/Users/${TARGET_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || echo "/Users/${TARGET_USER}")

# Stop desktop app and any running pause watcher before unloading daemons
if [[ "${FROM_APP}" -eq 0 ]]; then
    pkill -x "NukeroApp" 2>/dev/null || true
fi
if [[ -f "/var/run/nukero/pause_watcher.pid" ]]; then
    PW_PID="$(tr -d '[:space:]' < /var/run/nukero/pause_watcher.pid 2>/dev/null || true)"
    if [[ "${PW_PID}" =~ ^[0-9]+$ ]] && ps -p "${PW_PID}" -o command= 2>/dev/null | grep -q "pause-watcher"; then
        kill -9 "${PW_PID}" 2>/dev/null || true
    fi
fi

# 0. Recovery must succeed while the CLI, DNS backup and PF helper still exist.
recovery_failed() {
    echo "[!] Uninstall stopped: $1. Recovery files retained. Retry after restoring the network." >&2
    exit 1
}
echo -e "${C_BOLD}[1/7] Restoring system DNS settings (if managed)...${C_RESET}"
if [[ -x "/usr/local/bin/nukero" ]]; then
    /usr/local/bin/nukero off >/dev/null 2>&1 || recovery_failed "off / DNS"
fi
[[ ! -e /usr/local/etc/nukero/dns_backup.json && ! -L /usr/local/etc/nukero/dns_backup.json ]] || recovery_failed "DNS backup still pending"
[[ ! -e /var/run/nukero/pf.token ]] || recovery_failed "PF token still active"

# 1. Unload and remove LaunchDaemons & LaunchAgent
echo -e "${C_BOLD}[2/7] Stopping and removing LaunchDaemons & LaunchAgent...${C_RESET}"
launchctl bootout system/com.nukero.xray 2>/dev/null || true
launchctl unload /Library/LaunchDaemons/com.nukero.xray.plist 2>/dev/null || true
launchctl bootout system/com.nukero.awg 2>/dev/null || true
launchctl unload /Library/LaunchDaemons/com.nukero.awg.plist 2>/dev/null || true
launchctl bootout system/com.nukero.singbox 2>/dev/null || true
launchctl unload /Library/LaunchDaemons/com.nukero.singbox.plist 2>/dev/null || true
launchctl bootout system/com.nukero.pf 2>/dev/null || true
launchctl unload /Library/LaunchDaemons/com.nukero.pf.plist 2>/dev/null || true
launchctl bootout system/com.nukero.netwatch 2>/dev/null || true
launchctl unload /Library/LaunchDaemons/com.nukero.netwatch.plist 2>/dev/null || true

for label in xray awg singbox pf netwatch; do
    rc=0
    launchctl print "system/com.nukero.$label" >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 113 ]] || recovery_failed "launchd $label"
done
for process in nukero-xray nukero-awg nukero-singbox nukero-netwatch; do
    rc=0
    pgrep -x "$process" >/dev/null 2>&1 || rc=$?
    [[ "$rc" == 1 ]] || recovery_failed "$process"
done
for anchor in nukero nukero/egress; do
    rules="$(pfctl -a "$anchor" -s rules 2>/dev/null)" || recovery_failed "PF inspection"
    [[ -z "$rules" ]] || recovery_failed "PF rules still loaded"
done
"$SCRIPT_DIR/src/pf/nukero-pf-boot.sh" unlink || recovery_failed "PF configuration"

rm -f /Library/LaunchDaemons/com.nukero.xray.plist
rm -f /Library/LaunchDaemons/com.nukero.awg.plist
rm -f /Library/LaunchDaemons/com.nukero.singbox.plist
rm -f /Library/LaunchDaemons/com.nukero.pf.plist
rm -f /Library/LaunchDaemons/com.nukero.netwatch.plist

rm -f /usr/local/libexec/nukero-pf-boot.sh
rm -f /usr/local/libexec/nukero-xray
rm -f /usr/local/libexec/nukero-awg /usr/local/libexec/.nukero-awg.*
rm -f /usr/local/libexec/nukero-singbox
rm -f /usr/local/libexec/nukero-netwatch
rm -f /usr/local/libexec/nukero-cli /usr/local/libexec/.nukero-cli.*
rm -f /usr/local/libexec/nukero-probe /usr/local/libexec/.nukero-probe.*
rm -f /usr/local/libexec/nukero-gid890-exec /usr/local/libexec/.nukero-gid890-exec.*
rm -rf /usr/local/libexec/nukero-python /usr/local/libexec/nukero-python.new.* /usr/local/libexec/nukero-python.old.*

if [[ -n "${TARGET_HOME}" && "${TARGET_USER}" != "root" && -f "${TARGET_HOME}/Library/LaunchAgents/com.nukero.app.plist" ]]; then
    # Booting the agent out would kill the app that runs this script; its plist is gone, so the
    # agent is not loaded again at the next login either way.
    if [[ "${FROM_APP}" -eq 0 && -n "${TARGET_UID}" && "${TARGET_UID}" != "0" ]]; then
        launchctl bootout "gui/${TARGET_UID}/com.nukero.app" 2>/dev/null || true
    fi
    rm -f "${TARGET_HOME}/Library/LaunchAgents/com.nukero.app.plist"
fi
echo -e "    ${C_GREEN}✓ LaunchDaemons stopped and removed${C_RESET}"

# PF was verified and unlinked before any recovery tool was removed.
rm -f /etc/pf.anchors/nukero
rm -f /etc/pf.anchors/nukero-captive
rm -rf /var/run/nukero
rm -rf /var/db/nukero

# 4. Backup servers.json if present, then remove binaries, configs, logs and app
echo -e "${C_BOLD}[5/7] Removing installed binaries, configs, and logs...${C_RESET}"
if [[ -f "/usr/local/etc/nukero/servers.json" && -n "${TARGET_HOME}" ]]; then
    BACKUP_DIR="${TARGET_HOME}/.nukero-backup"
    mkdir -p "${BACKUP_DIR}"
    chmod 700 "${BACKUP_DIR}"
    BACKUP_FILE="${BACKUP_DIR}/servers_$(date '+%Y%m%d_%H%M%S').json"
    cp "/usr/local/etc/nukero/servers.json" "${BACKUP_FILE}"
    chown -R "${TARGET_USER}":staff "${BACKUP_DIR}"
    chmod 600 "${BACKUP_FILE}"
    echo -e "    ${C_YELLOW}[i] Backed up servers.json to ${BACKUP_FILE}${C_RESET}"
fi

rm -f /usr/local/bin/nukero-exec
rm -f /usr/local/bin/nukero /usr/local/bin/.nukero.*
rm -f /usr/local/bin/nukero-browser
rm -rf /usr/local/share/nukero
rm -rf /usr/local/etc/nukero
rm -f /var/log/nukero.log /var/log/nukero.log.1 \
      /var/log/nukero-cli.log /var/log/nukero-cli.log.1 \
      /var/log/nukero-xray.log /var/log/nukero-xray.log.1 \
      /var/log/nukero-awg.log /var/log/nukero-awg.log.1 \
      /var/log/nukero-singbox.log /var/log/nukero-singbox.log.1 \
      /var/log/nukero-netwatch.log /var/log/nukero-netwatch.log.1
rm -rf /Applications/Nukero.app
echo -e "    ${C_GREEN}✓ Binaries, configs, logs, and app removed${C_RESET}"

# 5. Remove sudoers rule
echo -e "${C_BOLD}[6/7] Removing sudoers rule...${C_RESET}"
rm -f /etc/sudoers.d/nukero
echo -e "    ${C_GREEN}✓ Removed /etc/sudoers.d/nukero${C_RESET}"

# 6. Delete groups and system user
echo -e "${C_BOLD}[7/7] Removing DirectoryService users and groups (888, 889, 890)...${C_RESET}"
# Newer macOS refuses to delete accounts from a process without Full Disk Access
# (eDSPermissionError, even as root). Never hide that: a surviving _nukero_proxy keeps UID 489
# and makes the next install fail.
DS_LEFTOVERS=()
for ds_record in /Users/_nukero_proxy /Groups/nukero /Groups/nukero-proxy /Groups/nukero-tun; do
    if dscl . -read "${ds_record}" RecordName &>/dev/null; then
        dscl . -delete "${ds_record}" 2>/dev/null || true
        if dscl . -read "${ds_record}" RecordName &>/dev/null; then
            DS_LEFTOVERS+=("${ds_record}")
        fi
    fi
done
if [[ ${#DS_LEFTOVERS[@]} -eq 0 ]]; then
    echo -e "    ${C_GREEN}✓ User '_nukero_proxy' and groups 888/889/890 removed${C_RESET}"
else
    echo -e "    ${C_RED}[!] macOS refused to delete: ${DS_LEFTOVERS[*]}${C_RESET}" >&2
    if [[ "${FROM_APP}" -eq 1 ]]; then
        echo -e "    ${C_YELLOW}[i] Give Terminal Full Disk Access (System Settings → Privacy & Security), then run in Terminal:${C_RESET}" >&2
    else
        echo -e "    ${C_YELLOW}[i] Give Terminal Full Disk Access (System Settings → Privacy & Security), then run:${C_RESET}" >&2
    fi
    for ds_record in "${DS_LEFTOVERS[@]}"; do
        echo -e "        sudo dscl . -delete ${ds_record}" >&2
    done
    exit 1
fi

echo -e "\n${C_BOLD}${C_GREEN}✓ Nukero has been completely uninstalled.${C_RESET}\n"
