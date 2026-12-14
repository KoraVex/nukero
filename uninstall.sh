#!/bin/bash
# ==============================================================================
# uninstall.sh - Clean uninstaller for VPNGuard on macOS
# ==============================================================================
set -euo pipefail

C_RESET="\033[0m"
C_BOLD="\033[1m"
C_RED="\033[31m"
C_GREEN="\033[32m"
C_YELLOW="\033[33m"
C_CYAN="\033[36m"

echo -e "\n${C_BOLD}${C_CYAN}=== 🛡️  Uninstalling VPNGuard ===${C_RESET}\n"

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
pkill -x "VPNGuardApp" 2>/dev/null || true
if [[ -f "/var/run/vpnguard/pause_watcher.pid" ]]; then
    PW_PID="$(tr -d '[:space:]' < /var/run/vpnguard/pause_watcher.pid 2>/dev/null || true)"
    if [[ "${PW_PID}" =~ ^[0-9]+$ ]] && ps -p "${PW_PID}" -o command= 2>/dev/null | grep -q "pause-watcher"; then
        kill -9 "${PW_PID}" 2>/dev/null || true
    fi
fi

# 0. Restore system DNS if backup exists
echo -e "${C_BOLD}[1/7] Restoring system DNS settings (if managed)...${C_RESET}"
if [[ -x "/usr/local/bin/vpnguard" ]]; then
    /usr/local/bin/vpnguard off >/dev/null 2>&1 || true
fi

# 1. Unload and remove LaunchDaemons & LaunchAgent
echo -e "${C_BOLD}[2/7] Stopping and removing LaunchDaemons & LaunchAgent...${C_RESET}"
launchctl bootout system/com.vpnguard.xray 2>/dev/null || true
launchctl unload /Library/LaunchDaemons/com.vpnguard.xray.plist 2>/dev/null || true
rm -f /Library/LaunchDaemons/com.vpnguard.xray.plist

launchctl bootout system/com.vpnguard.awg 2>/dev/null || true
launchctl unload /Library/LaunchDaemons/com.vpnguard.awg.plist 2>/dev/null || true
rm -f /Library/LaunchDaemons/com.vpnguard.awg.plist

launchctl bootout system/com.vpnguard.singbox 2>/dev/null || true
launchctl unload /Library/LaunchDaemons/com.vpnguard.singbox.plist 2>/dev/null || true
rm -f /Library/LaunchDaemons/com.vpnguard.singbox.plist

launchctl bootout system/com.vpnguard.pf 2>/dev/null || true
launchctl unload /Library/LaunchDaemons/com.vpnguard.pf.plist 2>/dev/null || true
rm -f /Library/LaunchDaemons/com.vpnguard.pf.plist

launchctl bootout system/com.vpnguard.netwatch 2>/dev/null || true
launchctl unload /Library/LaunchDaemons/com.vpnguard.netwatch.plist 2>/dev/null || true
rm -f /Library/LaunchDaemons/com.vpnguard.netwatch.plist

rm -f /usr/local/libexec/vpnguard-pf-boot.sh
rm -f /usr/local/libexec/vpnguard-xray
rm -f /usr/local/libexec/vpnguard-awg /usr/local/libexec/.vpnguard-awg.*
rm -f /usr/local/libexec/vpnguard-singbox
rm -f /usr/local/libexec/vpnguard-netwatch
rm -f /usr/local/libexec/vpnguard-cli /usr/local/libexec/.vpnguard-cli.*
rm -f /usr/local/libexec/vpnguard-probe /usr/local/libexec/.vpnguard-probe.*
rm -f /usr/local/libexec/vpnguard-gid890-exec /usr/local/libexec/.vpnguard-gid890-exec.*
rm -rf /usr/local/libexec/vpnguard-python /usr/local/libexec/vpnguard-python.new.* /usr/local/libexec/vpnguard-python.old.*

if [[ -n "${TARGET_HOME}" && "${TARGET_USER}" != "root" && -f "${TARGET_HOME}/Library/LaunchAgents/com.vpnguard.app.plist" ]]; then
    if [[ -n "${TARGET_UID}" && "${TARGET_UID}" != "0" ]]; then
        launchctl bootout "gui/${TARGET_UID}/com.vpnguard.app" 2>/dev/null || true
    fi
    rm -f "${TARGET_HOME}/Library/LaunchAgents/com.vpnguard.app.plist"
fi
echo -e "    ${C_GREEN}✓ LaunchDaemons stopped and removed${C_RESET}"

# 2. Flush and remove PF anchor
echo -e "${C_BOLD}[3/7] Flushing Packet Filter anchors 'vpnguard/egress' & 'vpnguard'...${C_RESET}"
pfctl -a "vpnguard/egress" -F all 2>/dev/null || true
pfctl -a vpnguard -F all 2>/dev/null || true
rm -f /etc/pf.anchors/vpnguard
rm -f /etc/pf.anchors/vpnguard-captive
rm -rf /var/run/vpnguard
rm -rf /var/db/vpnguard
echo -e "    ${C_GREEN}✓ PF anchors flushed and removed${C_RESET}"

# 3. Clean vpnguard anchor lines from /etc/pf.conf (never overwrite with stale .bak)
echo -e "${C_BOLD}[4/7] Cleaning vpnguard anchor from /etc/pf.conf...${C_RESET}"
PF_CONF="/etc/pf.conf"
if [[ -f "${PF_CONF}" ]]; then
    PF_CONF_TMP="$(mktemp "${PF_CONF}.uninstall.XXXXXX")"
    awk 'tolower($0) !~ /vpnguard/ { print }' "${PF_CONF}" > "${PF_CONF_TMP}"
    if pfctl -n -f "${PF_CONF_TMP}" &>/dev/null; then
        chmod 644 "${PF_CONF_TMP}"
        chown root:wheel "${PF_CONF_TMP}" 2>/dev/null || true
        mv -f "${PF_CONF_TMP}" "${PF_CONF}"
        echo -e "    ${C_GREEN}✓ Cleaned vpnguard lines from ${PF_CONF}${C_RESET}"
    else
        rm -f "${PF_CONF_TMP}"
        echo -e "    ${C_YELLOW}[!] Warning: pfctl syntax check failed on cleaned ${PF_CONF}; leaving ${PF_CONF} untouched${C_RESET}" >&2
    fi
fi
rm -f "${PF_CONF}.vpnguard.bak"
pfctl -f /etc/pf.conf 2>/dev/null || true

# 4. Backup servers.json if present, then remove binaries, configs, logs and app
echo -e "${C_BOLD}[5/7] Removing installed binaries, configs, and logs...${C_RESET}"
if [[ -f "/usr/local/etc/vpnguard/servers.json" && -n "${TARGET_HOME}" ]]; then
    BACKUP_DIR="${TARGET_HOME}/.vpnguard-backup"
    mkdir -p "${BACKUP_DIR}"
    chmod 700 "${BACKUP_DIR}"
    BACKUP_FILE="${BACKUP_DIR}/servers_$(date '+%Y%m%d_%H%M%S').json"
    cp "/usr/local/etc/vpnguard/servers.json" "${BACKUP_FILE}"
    chown -R "${TARGET_USER}":staff "${BACKUP_DIR}"
    chmod 600 "${BACKUP_FILE}"
    echo -e "    ${C_YELLOW}[i] Backed up servers.json to ${BACKUP_FILE}${C_RESET}"
fi

rm -f /usr/local/bin/vpnguard-exec
rm -f /usr/local/bin/vpnguard /usr/local/bin/.vpnguard.*
rm -f /usr/local/bin/vpnguard-browser
rm -rf /usr/local/share/vpnguard
rm -rf /usr/local/etc/vpnguard
rm -f /var/log/vpnguard.log /var/log/vpnguard.log.1 \
      /var/log/vpnguard-cli.log /var/log/vpnguard-cli.log.1 \
      /var/log/vpnguard-xray.log /var/log/vpnguard-xray.log.1 \
      /var/log/vpnguard-awg.log /var/log/vpnguard-awg.log.1 \
      /var/log/vpnguard-singbox.log /var/log/vpnguard-singbox.log.1 \
      /var/log/vpnguard-netwatch.log /var/log/vpnguard-netwatch.log.1
rm -rf /Applications/VPNGuard.app
echo -e "    ${C_GREEN}✓ Binaries, configs, logs, and app removed${C_RESET}"

# 5. Remove sudoers rule
echo -e "${C_BOLD}[6/7] Removing sudoers rule...${C_RESET}"
rm -f /etc/sudoers.d/vpnguard
echo -e "    ${C_GREEN}✓ Removed /etc/sudoers.d/vpnguard${C_RESET}"

# 6. Delete groups and system user
echo -e "${C_BOLD}[7/7] Removing DirectoryService users and groups (888, 889, 890)...${C_RESET}"
dscl . -delete /Users/_vpnguard_proxy 2>/dev/null || true
dscl . -delete /Groups/vpnguard 2>/dev/null || true
dscl . -delete /Groups/vpnguard-proxy 2>/dev/null || true
dscl . -delete /Groups/vpnguard-tun 2>/dev/null || true
echo -e "    ${C_GREEN}✓ User '_vpnguard_proxy' and groups 888/889/890 removed${C_RESET}"

echo -e "\n${C_BOLD}${C_GREEN}✓ VPNGuard has been completely uninstalled.${C_RESET}\n"
