#!/bin/bash
# ==============================================================================
# install.sh - Complete Unified Installer for VPNGuard on macOS
# Architecture:
#   Headless sing-box (TUN + DoT/DoH) + Dedicated vpnguard-xray (VLESS xhttp/Reality)
#   + System-wide Fail-Closed Packet Filter (PF) Kill-Switch
# ==============================================================================
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

C_RESET="\033[0m"
C_BOLD="\033[1m"
C_RED="\033[31m"
C_GREEN="\033[32m"
C_YELLOW="\033[33m"
C_CYAN="\033[36m"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Leave any TCC-protected CWD (e.g. ~/Desktop) and avoid world-writable /tmp so privileged tools never fail or load untrusted modules
cd /
BACKEND_ONLY=0
for arg in "$@"; do
    case "${arg}" in
        --backend-only) BACKEND_ONLY=1 ;;
    esac
done

CONSOLE_USER="$(stat -f '%Su' /dev/console 2>/dev/null || true)"
if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    TARGET_USER="${SUDO_USER}"
elif [[ -n "${CONSOLE_USER}" && "${CONSOLE_USER}" != "root" && "${CONSOLE_USER}" != "loginwindow" ]]; then
    TARGET_USER="${CONSOLE_USER}"
else
    TARGET_USER="$(id -un)"
fi
TARGET_HOME=$(dscl . -read "/Users/${TARGET_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || echo "/Users/${TARGET_USER}")

echo -e "\n${C_BOLD}${C_CYAN}=== 🛡️  Installing VPNGuard Unified System-Wide Protection ===${C_RESET}\n"

# 1. Require root
if [[ $EUID -ne 0 ]]; then
    echo -e "${C_RED}[!] Error: This installer must be run as root.${C_RESET}"
    echo -e "${C_YELLOW}[i] Please run: sudo ./install.sh${C_RESET}\n"
    exit 1
fi

# shellcheck source=scripts/backend-common.sh
source "${SCRIPT_DIR}/scripts/backend-common.sh"

TMP_SWIFT_BUILD=""
cleanup_install_tmp() {
    [[ -n "${TMP_SWIFT_BUILD}" ]] && rm -rf "${TMP_SWIFT_BUILD}" 2>/dev/null || true
}
trap cleanup_install_tmp EXIT

# 0a. Verify root-owned directory chains before installing any root-run or sudoers-trusted binaries.
mkdir -p /usr/local/libexec /usr/local/etc/vpnguard /usr/local/bin
chown root:wheel /usr/local/libexec /usr/local/etc/vpnguard
chmod 755 /usr/local/libexec /usr/local/etc/vpnguard
if ! vpnguard_assert_root_owned_chain /usr/local/libexec; then
    echo -e "${C_RED}[!] Error: /usr/local/libexec or a parent directory is writable by non-root users; refusing to install root-run binaries there.${C_RESET}"
    exit 1
fi
if ! vpnguard_assert_root_owned_chain /usr/local/bin; then
    echo -e "${C_RED}[!] Error: /usr/local/bin or a parent directory is not root-owned or is writable by non-root users; refusing to install sudoers-trusted binaries there.${C_RESET}"
    exit 1
fi

# 0b. vpnguard-netwatch: the network daemon, and (`sysnet`) the owner of system DNS and the PF egress
# anchor that the CLI calls. Installed right after the runtime and before any `vpnguard` code runs:
# an older binary without `sysnet` would make DNS sync and PF egress fail. Replaced atomically
# (rename), so a running daemon keeps its inode until it is restarted below.
echo -e "${C_BOLD}[0/9] Installing vpnguard-netwatch (network daemon, system DNS & PF egress)...${C_RESET}"
NETWATCH_SRC=""
for nw_cand in \
    "${SCRIPT_DIR}/libexec/vpnguard-netwatch" \
    "${SCRIPT_DIR}/app/VPNGuardApp/.build/release/vpnguard-netwatch" \
    "/Applications/VPNGuard.app/Contents/Resources/backend/libexec/vpnguard-netwatch"; do
    if [[ -x "${nw_cand}" ]]; then
        NETWATCH_SRC="${nw_cand}"
        break
    fi
done
ARCH="${VPNGUARD_ARCH:-$(uname -m)}"
if [[ -z "${NETWATCH_SRC}" && -f "${SCRIPT_DIR}/app/VPNGuardApp/Package.swift" ]] && command -v swift &>/dev/null; then
    TMP_SWIFT_BUILD="$(mktemp -d "/tmp/vpnguard-swift-build.XXXXXX")"
    swift build --package-path "${SCRIPT_DIR}/app/VPNGuardApp" --scratch-path "${TMP_SWIFT_BUILD}" -c release --arch "${ARCH}" --product vpnguard-netwatch >/dev/null 2>&1 || true
    if [[ -x "${TMP_SWIFT_BUILD}/release/vpnguard-netwatch" ]]; then
        NETWATCH_SRC="${TMP_SWIFT_BUILD}/release/vpnguard-netwatch"
    fi
fi
if [[ -z "${NETWATCH_SRC}" ]]; then
    echo -e "${C_RED}[!] Error: no vpnguard-netwatch binary in this payload; nothing else was changed.${C_RESET}"
    echo -e "${C_YELLOW}[i] Install from the VPNGuard release app, or from a checkout run ./update.sh.${C_RESET}\n"
    exit 3
fi
NETWATCH_TMP="$(mktemp "/usr/local/libexec/.vpnguard-netwatch.XXXXXX")"
cp -f "${NETWATCH_SRC}" "${NETWATCH_TMP}"
chown root:wheel "${NETWATCH_TMP}"
chmod 755 "${NETWATCH_TMP}"
xattr -c "${NETWATCH_TMP}" 2>/dev/null || true
codesign --force -s - "${NETWATCH_TMP}" 2>/dev/null || true
# A binary with `sysnet` answers an unknown subcommand with exit 2 + JSON at once; an older one
# ignores its arguments and starts the daemon, so the probe is killed after 5 s.
NETWATCH_PROBE_OUT="$(mktemp "/usr/local/etc/vpnguard/.netwatch-probe.XXXXXX")"
"${NETWATCH_TMP}" sysnet probe usage >"${NETWATCH_PROBE_OUT}" 2>/dev/null &
NETWATCH_PROBE_PID=$!
for _ in $(seq 1 50); do
    kill -0 "${NETWATCH_PROBE_PID}" 2>/dev/null || break
    sleep 0.1
done
NETWATCH_PROBE_RC=0
if kill -0 "${NETWATCH_PROBE_PID}" 2>/dev/null; then
    kill -9 "${NETWATCH_PROBE_PID}" 2>/dev/null || true
    wait "${NETWATCH_PROBE_PID}" 2>/dev/null || true
    NETWATCH_PROBE_RC=124
else
    wait "${NETWATCH_PROBE_PID}" || NETWATCH_PROBE_RC=$?
fi
NETWATCH_PROBE="$(cat "${NETWATCH_PROBE_OUT}")"
rm -f "${NETWATCH_PROBE_OUT}"
if [[ "${NETWATCH_PROBE_RC}" -ne 2 || "${NETWATCH_PROBE}" != *'"ok":false'* ]]; then
    rm -f "${NETWATCH_TMP}"
    echo -e "${C_RED}[!] Error: ${NETWATCH_SRC} does not provide the sysnet tool; nothing else was changed.${C_RESET}"
    exit 3
fi
mv -f "${NETWATCH_TMP}" /usr/local/libexec/vpnguard-netwatch
echo -e "    ${C_GREEN}✓ Installed /usr/local/libexec/vpnguard-netwatch (root:wheel 755)${C_RESET}"

# 0c. vpnguard: native Swift CLI binary installed atomically straight into /usr/local/bin/vpnguard.
echo -e "${C_BOLD}[0/9] Installing /usr/local/bin/vpnguard (native Swift CLI)...${C_RESET}"
CLI_SRC=""
for cli_cand in \
    "${SCRIPT_DIR}/libexec/vpnguard-cli" \
    "${SCRIPT_DIR}/app/VPNGuardApp/.build/release/vpnguard-cli" \
    "/Applications/VPNGuard.app/Contents/Resources/backend/libexec/vpnguard-cli"; do
    if [[ -x "${cli_cand}" ]]; then
        CLI_SRC="${cli_cand}"
        break
    fi
done
if [[ -z "${CLI_SRC}" && -f "${SCRIPT_DIR}/app/VPNGuardApp/Package.swift" ]] && command -v swift &>/dev/null; then
    [[ -z "${TMP_SWIFT_BUILD}" ]] && TMP_SWIFT_BUILD="$(mktemp -d "/tmp/vpnguard-swift-build.XXXXXX")"
    swift build --package-path "${SCRIPT_DIR}/app/VPNGuardApp" --scratch-path "${TMP_SWIFT_BUILD}" -c release --arch "${ARCH}" --product vpnguard-cli >/dev/null 2>&1 || true
    if [[ -x "${TMP_SWIFT_BUILD}/release/vpnguard-cli" ]]; then
        CLI_SRC="${TMP_SWIFT_BUILD}/release/vpnguard-cli"
    fi
fi
if [[ -z "${CLI_SRC}" ]]; then
    echo -e "${C_RED}[!] Error: no vpnguard-cli binary in this payload; nothing else was changed.${C_RESET}"
    echo -e "${C_YELLOW}[i] Install from the VPNGuard release app, or from a checkout run ./update.sh.${C_RESET}\n"
    exit 3
fi
CLI_TMP="$(mktemp "/usr/local/bin/.vpnguard.XXXXXX")"
cp -f "${CLI_SRC}" "${CLI_TMP}"
chown root:wheel "${CLI_TMP}"
chmod 755 "${CLI_TMP}"
xattr -c "${CLI_TMP}" 2>/dev/null || true
codesign --force -s - "${CLI_TMP}" 2>/dev/null || true
if ! "${CLI_TMP}" --version >/dev/null 2>&1; then
    rm -f "${CLI_TMP}"
    echo -e "${C_RED}[!] Error: ${CLI_SRC} failed --version smoke check; nothing else was changed.${C_RESET}"
    exit 3
fi
mv -f "${CLI_TMP}" /usr/local/bin/vpnguard
echo -e "    ${C_GREEN}✓ Installed /usr/local/bin/vpnguard (root:wheel 755)${C_RESET}"

# 0d. vpnguard-probe & vpnguard-gid890-exec: GID 890 privilege-drop trampoline (no setuid) and probe worker.
echo -e "${C_BOLD}[0/9] Installing vpnguard-probe and vpnguard-gid890-exec (GID 890 bypass worker)...${C_RESET}"
PROBE_SRC=""
for probe_cand in \
    "${SCRIPT_DIR}/libexec/vpnguard-probe" \
    "${SCRIPT_DIR}/app/VPNGuardApp/.build/release/vpnguard-probe" \
    "/Applications/VPNGuard.app/Contents/Resources/backend/libexec/vpnguard-probe"; do
    if [[ -x "${probe_cand}" ]]; then
        PROBE_SRC="${probe_cand}"
        break
    fi
done
if [[ -z "${PROBE_SRC}" && -f "${SCRIPT_DIR}/app/VPNGuardApp/Package.swift" ]] && command -v swift &>/dev/null; then
    [[ -z "${TMP_SWIFT_BUILD}" ]] && TMP_SWIFT_BUILD="$(mktemp -d "/tmp/vpnguard-swift-build.XXXXXX")"
    swift build --package-path "${SCRIPT_DIR}/app/VPNGuardApp" --scratch-path "${TMP_SWIFT_BUILD}" -c release --arch "${ARCH}" --product vpnguard-probe >/dev/null 2>&1 || true
    if [[ -x "${TMP_SWIFT_BUILD}/release/vpnguard-probe" ]]; then
        PROBE_SRC="${TMP_SWIFT_BUILD}/release/vpnguard-probe"
    fi
fi
if [[ -z "${PROBE_SRC}" ]]; then
    echo -e "${C_RED}[!] Error: no vpnguard-probe binary in this payload; nothing else was changed.${C_RESET}"
    echo -e "${C_YELLOW}[i] Install from the VPNGuard release app, or from a checkout run ./update.sh.${C_RESET}\n"
    exit 3
fi
PROBE_TMP="$(mktemp "/usr/local/libexec/.vpnguard-probe.XXXXXX")"
cp -f "${PROBE_SRC}" "${PROBE_TMP}"
chown root:wheel "${PROBE_TMP}"
chmod 755 "${PROBE_TMP}"
xattr -c "${PROBE_TMP}" 2>/dev/null || true
codesign --force -s - "${PROBE_TMP}" 2>/dev/null || true
PROBE_SMOKE="$(printf '{"op":"probeServers","servers":[]}\n' | "${PROBE_TMP}" 2>/dev/null || true)"
if [[ "${PROBE_SMOKE}" != *'"ok":true'* ]]; then
    rm -f "${PROBE_TMP}"
    echo -e "${C_RED}[!] Error: ${PROBE_SRC} failed smoke check; nothing else was changed.${C_RESET}"
    exit 3
fi
mv -f "${PROBE_TMP}" /usr/local/libexec/vpnguard-probe
echo -e "    ${C_GREEN}✓ Installed /usr/local/libexec/vpnguard-probe (root:wheel 755)${C_RESET}"

GID890_SRC=""
for g890_cand in \
    "${SCRIPT_DIR}/libexec/vpnguard-gid890-exec" \
    "/Applications/VPNGuard.app/Contents/Resources/backend/libexec/vpnguard-gid890-exec"; do
    if [[ -x "${g890_cand}" ]]; then
        GID890_SRC="${g890_cand}"
        break
    fi
done
GID890_TMP="$(mktemp "/usr/local/libexec/.vpnguard-gid890-exec.XXXXXX")"
if [[ -n "${GID890_SRC}" ]]; then
    cp -f "${GID890_SRC}" "${GID890_TMP}"
elif [[ -f "${SCRIPT_DIR}/src/vpnguard_gid890_exec.c" ]] && command -v clang &>/dev/null; then
    clang -Wall -Wextra -Werror -O2 -arch "${ARCH}" -o "${GID890_TMP}" "${SCRIPT_DIR}/src/vpnguard_gid890_exec.c"
else
    rm -f "${GID890_TMP}"
    echo -e "${C_RED}[!] Error: no vpnguard-gid890-exec binary or source in this payload; nothing else was changed.${C_RESET}"
    exit 3
fi
chown root:wheel "${GID890_TMP}"
chmod 755 "${GID890_TMP}"
xattr -c "${GID890_TMP}" 2>/dev/null || true
codesign --force -s - "${GID890_TMP}" 2>/dev/null || true
mv -f "${GID890_TMP}" /usr/local/libexec/vpnguard-gid890-exec
echo -e "    ${C_GREEN}✓ Installed /usr/local/libexec/vpnguard-gid890-exec (root:wheel 755, no setuid)${C_RESET}"

echo -e "${C_BOLD}[1/9] Target user identified:${C_RESET} ${TARGET_USER} (Home: ${TARGET_HOME})"

# 2. Setup DirectoryService groups & users (888, 889, 890)
echo -e "${C_BOLD}[2/9] Configuring DirectoryService groups & users (888, 889, 890)...${C_RESET}"
# Group 888: vpnguard (isolated sandbox group; processes enter ONLY via vpnguard-exec)
if ! dscl . -read /Groups/vpnguard &>/dev/null; then
    dscl . -create /Groups/vpnguard
    dscl . -create /Groups/vpnguard PrimaryGroupID 888
    dscl . -create /Groups/vpnguard RealName "VPNGuard Sandbox Client Group"
    echo -e "    ${C_GREEN}✓ Created group vpnguard (GID 888)${C_RESET}"
else
    echo -e "    ${C_GREEN}✓ Group vpnguard (GID 888) already exists${C_RESET}"
fi
# Ensure TARGET_USER is NOT in group 888 so normal apps/Chrome cannot access GID 888 browser profile directly
dseditgroup -o edit -d "${TARGET_USER}" -t user vpnguard 2>/dev/null || true
dscl . -delete /Groups/vpnguard GroupMembership 2>/dev/null || true

# Group 889: vpnguard-proxy (dedicated for headless Xray proxy daemon)
if ! dscl . -read /Groups/vpnguard-proxy &>/dev/null; then
    dscl . -create /Groups/vpnguard-proxy
    dscl . -create /Groups/vpnguard-proxy PrimaryGroupID 889
    dscl . -create /Groups/vpnguard-proxy RealName "VPNGuard Dedicated Proxy Daemon Group"
    echo -e "    ${C_GREEN}✓ Created group vpnguard-proxy (GID 889)${C_RESET}"
else
    echo -e "    ${C_GREEN}✓ Group vpnguard-proxy (GID 889) already exists${C_RESET}"
fi

# System user: _vpnguard_proxy (unprivileged daemon account)
if ! dscl . -read /Users/_vpnguard_proxy &>/dev/null; then
    dscl . -create /Users/_vpnguard_proxy
    dscl . -create /Users/_vpnguard_proxy UserShell /usr/bin/false
    dscl . -create /Users/_vpnguard_proxy RealName "VPNGuard Dedicated Proxy Daemon"
    dscl . -create /Users/_vpnguard_proxy UniqueID 489
    dscl . -create /Users/_vpnguard_proxy PrimaryGroupID 889
    dscl . -create /Users/_vpnguard_proxy NFSHomeDirectory /var/empty
    echo -e "    ${C_GREEN}✓ Created system user _vpnguard_proxy (UID 489, GID 889)${C_RESET}"
else
    echo -e "    ${C_GREEN}✓ System user _vpnguard_proxy already exists${C_RESET}"
fi

# Group 890: vpnguard-tun (dedicated for headless sing-box TUN daemon)
if ! dscl . -read /Groups/vpnguard-tun &>/dev/null; then
    dscl . -create /Groups/vpnguard-tun
    dscl . -create /Groups/vpnguard-tun PrimaryGroupID 890
    dscl . -create /Groups/vpnguard-tun RealName "VPNGuard Dedicated TUN Daemon Group"
    echo -e "    ${C_GREEN}✓ Created group vpnguard-tun (GID 890)${C_RESET}"
else
    echo -e "    ${C_GREEN}✓ Group vpnguard-tun (GID 890) already exists${C_RESET}"
fi

# 3. Dedicated upstream engine binaries (Xray, AmneziaWG) and isolated browser profile directory
echo -e "${C_BOLD}[3/9] Verifying upstream engine binaries (Xray, AmneziaWG) and isolated directories...${C_RESET}"
mkdir -p /usr/local/libexec /usr/local/etc/vpnguard /var/db/vpnguard/browser-profile
chown root:wheel /usr/local/etc/vpnguard /var/db/vpnguard
chmod 755 /usr/local/etc/vpnguard /var/db/vpnguard
chown root:vpnguard /var/db/vpnguard/browser-profile
chmod 770 /var/db/vpnguard/browser-profile

XRAY_BIN=""
for cand in "${SCRIPT_DIR}/third_party/xray" "${SCRIPT_DIR}/bin/vpnguard-xray" /opt/homebrew/bin/xray /usr/local/bin/xray /opt/homebrew/opt/xray/bin/xray /usr/local/opt/xray/bin/xray; do
    if [[ -f "${cand}" ]] && file -b "${cand}" | grep -q "Mach-O"; then
        XRAY_BIN="${cand}"
        break
    fi
done
if [[ -z "${XRAY_BIN}" ]] && command -v xray &>/dev/null; then
    CMD_XRAY="$(command -v xray)"
    if file -b "${CMD_XRAY}" | grep -q "Mach-O"; then
        XRAY_BIN="${CMD_XRAY}"
    fi
fi

INSTALLED_XRAY="/usr/local/libexec/vpnguard-xray"
XRAY_HASH_FILE="/usr/local/etc/vpnguard/xray.sha256"
HAS_INSTALLED_XRAY=0
if [[ -f "${INSTALLED_XRAY}" ]] && file -b "${INSTALLED_XRAY}" | grep -q "Mach-O"; then
    HAS_INSTALLED_XRAY=1
fi

if [[ -z "${XRAY_BIN}" && "${HAS_INSTALLED_XRAY}" -eq 0 && "${TARGET_USER}" != "root" ]]; then
    echo -e "    ${C_YELLOW}[i] Attempting to install xray via Homebrew...${C_RESET}"
    if su - "${TARGET_USER}" -c "command -v brew &>/dev/null && brew install xray"; then
        for cand in /opt/homebrew/bin/xray /usr/local/bin/xray; do
            if [[ -f "${cand}" ]] && file -b "${cand}" | grep -q "Mach-O"; then
                XRAY_BIN="${cand}"
                break
            fi
        done
    fi
fi

if [[ -n "${XRAY_BIN}" ]]; then
    CAND_XRAY_HASH="$(shasum -a 256 "${XRAY_BIN}" | awk '{print $1}')"
    SAVED_XRAY_HASH=""
    if [[ -f "${XRAY_HASH_FILE}" ]]; then
        SAVED_XRAY_HASH="$(tr -d '[:space:]' < "${XRAY_HASH_FILE}" 2>/dev/null || true)"
    fi
    INSTALLED_XRAY_HASH=""
    if [[ "${HAS_INSTALLED_XRAY}" -eq 1 ]]; then
        INSTALLED_XRAY_HASH="$(shasum -a 256 "${INSTALLED_XRAY}" | awk '{print $1}')"
    fi

    if [[ "${HAS_INSTALLED_XRAY}" -eq 0 || ( "${CAND_XRAY_HASH}" != "${SAVED_XRAY_HASH}" && "${CAND_XRAY_HASH}" != "${INSTALLED_XRAY_HASH}" ) ]]; then
        XRAY_TMP="$(mktemp "/usr/local/libexec/.vpnguard-xray.XXXXXX")"
        cp -f "${XRAY_BIN}" "${XRAY_TMP}"
        chown root:wheel "${XRAY_TMP}"
        chmod 755 "${XRAY_TMP}"
        xattr -c "${XRAY_TMP}" 2>/dev/null || true
        codesign --force -s - "${XRAY_TMP}" 2>/dev/null || true
        mv -f "${XRAY_TMP}" "${INSTALLED_XRAY}"
        printf '%s\n' "${CAND_XRAY_HASH}" > "${XRAY_HASH_FILE}"
        chown root:wheel "${XRAY_HASH_FILE}"
        chmod 644 "${XRAY_HASH_FILE}"
        echo -e "    ${C_GREEN}✓ Installed/updated ${INSTALLED_XRAY} from ${XRAY_BIN} (root:wheel 755)${C_RESET}"
    else
        chown root:wheel "${INSTALLED_XRAY}"
        chmod 755 "${INSTALLED_XRAY}"
        echo -e "    ${C_GREEN}✓ Verified up-to-date Mach-O binary at ${INSTALLED_XRAY} (root:wheel 755)${C_RESET}"
    fi
elif [[ "${HAS_INSTALLED_XRAY}" -eq 1 ]]; then
    chown root:wheel "${INSTALLED_XRAY}"
    chmod 755 "${INSTALLED_XRAY}"
    echo -e "    ${C_GREEN}✓ Preserved existing Mach-O binary at ${INSTALLED_XRAY} (root:wheel 755)${C_RESET}"
else
    echo -e "    ${C_RED}[!] Error: Could not locate Mach-O binary for xray!${C_RESET}"
    exit 1
fi

# AmneziaWG engine helper (vpnguard-awg): built by update.sh / the release pipeline as the normal user
# (scripts/backend-common.sh) and shipped in the backend payload; Go is never run as root here.
INSTALLED_AWG="/usr/local/libexec/vpnguard-awg"
AWG_HASH_FILE="/usr/local/etc/vpnguard/awg.sha256"
AWG_SRC=""
for awg_cand in \
    "${SCRIPT_DIR}/libexec/vpnguard-awg" \
    "/Applications/VPNGuard.app/Contents/Resources/backend/libexec/vpnguard-awg"; do
    if [[ -f "${awg_cand}" && ! -L "${awg_cand}" ]] && file -b "${awg_cand}" | grep -q "Mach-O"; then
        AWG_SRC="${awg_cand}"
        break
    fi
done
if [[ -n "${AWG_SRC}" ]]; then
    CAND_AWG_HASH="$(shasum -a 256 "${AWG_SRC}" | awk '{print $1}')"
    INSTALLED_AWG_HASH=""
    if [[ -f "${INSTALLED_AWG}" ]]; then
        INSTALLED_AWG_HASH="$(shasum -a 256 "${INSTALLED_AWG}" | awk '{print $1}')"
    fi
    # The payload binary is already ad-hoc signed (Go linker / app bundle codesign) and copied
    # byte-for-byte, so the installed file must hash exactly like its source.
    if [[ "${CAND_AWG_HASH}" != "${INSTALLED_AWG_HASH}" ]]; then
        AWG_TMP="$(mktemp "/usr/local/libexec/.vpnguard-awg.XXXXXX")"
        cp -f "${AWG_SRC}" "${AWG_TMP}"
        chown root:wheel "${AWG_TMP}"
        chmod 755 "${AWG_TMP}"
        xattr -c "${AWG_TMP}" 2>/dev/null || true
        if ! "${AWG_TMP}" version >/dev/null 2>&1; then
            rm -f "${AWG_TMP}"
            echo -e "    ${C_RED}[!] Error: ${AWG_SRC} does not run on this Mac; refusing to install it.${C_RESET}"
            exit 1
        fi
        mv -f "${AWG_TMP}" "${INSTALLED_AWG}"
        printf '%s\n' "${CAND_AWG_HASH}" > "${AWG_HASH_FILE}"
        chown root:wheel "${AWG_HASH_FILE}"
        chmod 644 "${AWG_HASH_FILE}"
        echo -e "    ${C_GREEN}✓ Installed/updated ${INSTALLED_AWG} ($("${INSTALLED_AWG}" version 2>/dev/null || echo vpnguard-awg)) (root:wheel 755)${C_RESET}"
    else
        chown root:wheel "${INSTALLED_AWG}"
        chmod 755 "${INSTALLED_AWG}"
        printf '%s\n' "${CAND_AWG_HASH}" > "${AWG_HASH_FILE}"
        chown root:wheel "${AWG_HASH_FILE}"
        chmod 644 "${AWG_HASH_FILE}"
        echo -e "    ${C_GREEN}✓ Verified up-to-date ${INSTALLED_AWG} (root:wheel 755)${C_RESET}"
    fi
elif [[ -f "${INSTALLED_AWG}" ]]; then
    chown root:wheel "${INSTALLED_AWG}"
    chmod 755 "${INSTALLED_AWG}"
    echo -e "    ${C_GREEN}✓ Preserved existing ${INSTALLED_AWG} (root:wheel 755)${C_RESET}"
else
    echo -e "    ${C_YELLOW}[i] vpnguard-awg not found in this payload; AmneziaWG servers stay unavailable until ./update.sh or an app update installs it.${C_RESET}"
fi

# Secret-bearing files (xray.json, servers.json, api_secret, sing-box.json) are created under umask 077
# so there is never a world-readable window before the explicit chown/chmod below.
umask 077

# IMPORTANT: Do NOT overwrite /usr/local/etc/vpnguard/xray.json if it exists!
if [[ ! -f "/usr/local/etc/vpnguard/xray.json" ]]; then
    if [[ -f "${SCRIPT_DIR}/src/xray/xray.json.example" ]]; then
        cp "${SCRIPT_DIR}/src/xray/xray.json.example" /usr/local/etc/vpnguard/xray.json
        chown root:vpnguard-proxy /usr/local/etc/vpnguard/xray.json
        chmod 640 /usr/local/etc/vpnguard/xray.json
        echo -e "    ${C_YELLOW}[i] Created template /usr/local/etc/vpnguard/xray.json (Please set your UUID!)${C_RESET}"
    fi
else
    chown root:vpnguard-proxy /usr/local/etc/vpnguard/xray.json
    chmod 640 /usr/local/etc/vpnguard/xray.json
    echo -e "    ${C_GREEN}✓ Preserved existing user configuration /usr/local/etc/vpnguard/xray.json${C_RESET}"
    # Migrate the preserved config to the canonical loopback SOCKS UDP inbound (UDP via tunnel) and the
    # XHTTP xmux pool floor (normalize_xray_daemon_config);
    # the file is rewritten atomically only when it changes and the result passes `xray run -test`.
    if XRAY_MIGRATION_RESULT="$(/usr/local/bin/vpnguard internal normalize-xray 2>&1)"; then
        if [[ "${XRAY_MIGRATION_RESULT}" == "migrated" ]]; then
            echo -e "    ${C_GREEN}✓ Normalized xray.json (loopback SOCKS UDP relay, XHTTP connection pool)${C_RESET}"
        fi
    else
        echo -e "    ${C_YELLOW}[!] Kept xray.json unchanged; daemon normalization skipped (${XRAY_MIGRATION_RESULT})${C_RESET}"
    fi
fi

# Deploy default servers.json if missing, and enforce 600 (root:wheel) permissions
if [[ ! -f "/usr/local/etc/vpnguard/servers.json" ]]; then
    if [[ -f "${SCRIPT_DIR}/src/servers.json" ]]; then
        cp "${SCRIPT_DIR}/src/servers.json" /usr/local/etc/vpnguard/servers.json
        chown root:wheel /usr/local/etc/vpnguard/servers.json
        chmod 600 /usr/local/etc/vpnguard/servers.json
        echo -e "    ${C_GREEN}✓ Initialized server profiles (/usr/local/etc/vpnguard/servers.json, mode 600)${C_RESET}"
    elif [[ -f "${SCRIPT_DIR}/src/servers.example.json" ]]; then
        cp "${SCRIPT_DIR}/src/servers.example.json" /usr/local/etc/vpnguard/servers.json
        chown root:wheel /usr/local/etc/vpnguard/servers.json
        chmod 600 /usr/local/etc/vpnguard/servers.json
        echo -e "    ${C_YELLOW}[i] Created template /usr/local/etc/vpnguard/servers.json (mode 600, please set your UUID!)${C_RESET}"
    fi
else
    chown root:wheel /usr/local/etc/vpnguard/servers.json 2>/dev/null || true
    chmod 600 /usr/local/etc/vpnguard/servers.json 2>/dev/null || true
    echo -e "    ${C_GREEN}✓ Preserved existing /usr/local/etc/vpnguard/servers.json (mode 600)${C_RESET}"
fi

umask 022

# 4. Locate and install true Mach-O sing-box binary
echo -e "${C_BOLD}[4/9] Configuring dedicated sing-box TUN daemon binary...${C_RESET}"
SINGBOX_BIN=""

for cand in "${SCRIPT_DIR}/third_party/sing-box" /usr/local/bin/sing-box /opt/homebrew/bin/sing-box /opt/homebrew/opt/sing-box/bin/sing-box /usr/local/opt/sing-box/bin/sing-box; do
    if [[ -f "${cand}" ]] && file -b "${cand}" | grep -q "Mach-O"; then
        SINGBOX_BIN="${cand}"
        break
    fi
done

if [[ -z "${SINGBOX_BIN}" ]] && command -v sing-box &>/dev/null; then
    CMD_SB="$(command -v sing-box)"
    if file -b "${CMD_SB}" | grep -q "Mach-O"; then
        SINGBOX_BIN="${CMD_SB}"
    fi
fi

if [[ -z "${SINGBOX_BIN}" ]]; then
    echo -e "    ${C_YELLOW}[i] Attempting to install sing-box via Homebrew...${C_RESET}"
    if su - "${TARGET_USER}" -c "command -v brew &>/dev/null && brew install sing-box"; then
        SINGBOX_BIN="/opt/homebrew/bin/sing-box"
        [[ -f "/usr/local/bin/sing-box" ]] && SINGBOX_BIN="/usr/local/bin/sing-box"
    fi
fi

if [[ -n "${SINGBOX_BIN}" && -f "${SINGBOX_BIN}" ]] && file -b "${SINGBOX_BIN}" | grep -q "Mach-O"; then
    SB_VER_RAW="$("${SINGBOX_BIN}" version 2>/dev/null | head -n 1 || true)"
    SB_VER="$(printf '%s\n' "${SB_VER_RAW}" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1 || true)"
    if [[ -z "${SB_VER}" ]]; then
        echo -e "${C_RED}[!] Error: Could not determine sing-box version from '${SINGBOX_BIN}' (got: '${SB_VER_RAW}'). Minimum required: sing-box >= 1.12.${C_RESET}" >&2
        exit 1
    fi
    SB_MAJOR="${SB_VER%%.*}"
    SB_REST="${SB_VER#*.}"
    SB_MINOR="${SB_REST%%.*}"
    if (( 10#${SB_MAJOR} < 1 || (10#${SB_MAJOR} == 1 && 10#${SB_MINOR} < 12) )); then
        echo -e "${C_RED}[!] Error: Unsupported sing-box version ${SB_VER} at ${SINGBOX_BIN}. VPNGuard requires sing-box >= 1.12 (please run: brew upgrade sing-box).${C_RESET}" >&2
        exit 1
    fi
    SINGBOX_TMP="$(mktemp "/usr/local/libexec/.vpnguard-singbox.XXXXXX")"
    cp -f "${SINGBOX_BIN}" "${SINGBOX_TMP}"
    chown root:wheel "${SINGBOX_TMP}"
    chmod 755 "${SINGBOX_TMP}"
    xattr -c "${SINGBOX_TMP}" 2>/dev/null || true
    codesign --force -s - "${SINGBOX_TMP}" 2>/dev/null || true
    mv -f "${SINGBOX_TMP}" /usr/local/libexec/vpnguard-singbox
    echo -e "    ${C_GREEN}✓ Installed Mach-O /usr/local/libexec/vpnguard-singbox v${SB_VER} (root:wheel 755)${C_RESET}"
else
    echo -e "${C_RED}[!] Error: Could not locate genuine Mach-O sing-box binary!${C_RESET}"
    exit 1
fi

# 5. Deploy and validate sing-box configuration (built from active rules.json)
# Install the pinned sing-box rule-sets (.srs) shipped in third_party/rulesets (ADR 0007). Root's sing-box
# reads them, so the parent chain must be root-owned; otherwise skip them (SingBoxBuilder falls back to the
# built-in RU domain list) instead of trusting a user-writable directory.
RULESETS_SRC="${SCRIPT_DIR}/third_party/rulesets"
RULESETS_DST="/usr/local/share/vpnguard/rulesets"
if [[ -d "${RULESETS_SRC}" ]]; then
    mkdir -p /usr/local/share
    if vpnguard_assert_root_owned_chain /usr/local/share; then
        mkdir -p "${RULESETS_DST}"
        chown root:wheel /usr/local/share/vpnguard "${RULESETS_DST}"
        chmod 755 /usr/local/share/vpnguard "${RULESETS_DST}"
        find "${RULESETS_DST}" -maxdepth 1 -type f -name '*.srs' -delete
        for srs in "${RULESETS_SRC}"/*.srs; do
            [[ -f "${srs}" ]] || continue
            install -m 644 -o root -g wheel "${srs}" "${RULESETS_DST}/$(basename "${srs}")"
        done
        echo -e "    ${C_GREEN}✓ Installed bundled rule-sets into ${RULESETS_DST}${C_RESET}"
    else
        echo -e "${C_YELLOW}[!] /usr/local/share is not root-owned; bundled rule-sets skipped (built-in RU list stays active)${C_RESET}"
    fi
fi

echo -e "${C_BOLD}[5/9] Deploying sing-box configuration (/usr/local/etc/vpnguard/sing-box.json)...${C_RESET}"
API_SECRET_FILE="/usr/local/etc/vpnguard/api_secret"
umask 077
/usr/local/bin/vpnguard internal gen-secret
chown root:admin "${API_SECRET_FILE}"
chmod 640 "${API_SECRET_FILE}"

if [[ ! -f "/usr/local/etc/vpnguard/rules.json" ]] && [[ -f "${SCRIPT_DIR}/src/rules.json" ]]; then
    cp "${SCRIPT_DIR}/src/rules.json" /usr/local/etc/vpnguard/rules.json
    chown root:wheel /usr/local/etc/vpnguard/rules.json
    chmod 644 /usr/local/etc/vpnguard/rules.json
fi
if [[ ! -f "/usr/local/etc/vpnguard/gid888_lan_allow.txt" ]]; then
    : > /usr/local/etc/vpnguard/gid888_lan_allow.txt
    chown root:wheel /usr/local/etc/vpnguard/gid888_lan_allow.txt
    chmod 644 /usr/local/etc/vpnguard/gid888_lan_allow.txt
fi

/usr/local/bin/vpnguard internal render-configs
chown root:wheel /usr/local/etc/vpnguard/sing-box.json
chmod 600 /usr/local/etc/vpnguard/sing-box.json
umask 022

# Validate syntax
if /usr/local/libexec/vpnguard-singbox check -c /usr/local/etc/vpnguard/sing-box.json; then
    echo -e "    ${C_GREEN}✓ sing-box.json syntax check passed successfully (mode 600)${C_RESET}"
else
    echo -e "${C_RED}[!] Error: sing-box configuration syntax check failed!${C_RESET}"
    exit 1
fi

# 6. Install LaunchDaemons
echo -e "${C_BOLD}[6/9] Installing system LaunchDaemons...${C_RESET}"
# Rotate oversized netwatch log (8 MiB -> .1) before the daemon is (re)started below
if [[ -f /var/log/vpnguard-netwatch.log ]] && [[ "$(stat -f '%z' /var/log/vpnguard-netwatch.log 2>/dev/null || echo 0)" -gt 8388608 ]]; then
    mv -f /var/log/vpnguard-netwatch.log /var/log/vpnguard-netwatch.log.1
fi
vpnguard_secure_log_backups /var/log
touch /var/log/vpnguard-singbox.log /var/log/vpnguard-xray.log /var/log/vpnguard-awg.log /var/log/vpnguard.log /var/log/vpnguard-netwatch.log
chown root:wheel /var/log/vpnguard*.log
chmod 640 /var/log/vpnguard*.log
chown _vpnguard_proxy:vpnguard-proxy /var/log/vpnguard-xray.log /var/log/vpnguard-awg.log
chmod 660 /var/log/vpnguard-xray.log /var/log/vpnguard-awg.log

# vpnguard-awg (GID 889) publishes its secret-free status here; the directory is its own so the
# status file can be replaced atomically without giving the proxy user any other writable path.
mkdir -p /var/db/vpnguard/awg
chown _vpnguard_proxy:vpnguard-proxy /var/db/vpnguard/awg
chmod 755 /var/db/vpnguard/awg

cp "${SCRIPT_DIR}/src/xray/com.vpnguard.xray.plist" /Library/LaunchDaemons/com.vpnguard.xray.plist
chown root:wheel /Library/LaunchDaemons/com.vpnguard.xray.plist
chmod 644 /Library/LaunchDaemons/com.vpnguard.xray.plist

cp "${SCRIPT_DIR}/src/awg/com.vpnguard.awg.plist" /Library/LaunchDaemons/com.vpnguard.awg.plist
chown root:wheel /Library/LaunchDaemons/com.vpnguard.awg.plist
chmod 644 /Library/LaunchDaemons/com.vpnguard.awg.plist

cp "${SCRIPT_DIR}/src/singbox/com.vpnguard.singbox.plist" /Library/LaunchDaemons/com.vpnguard.singbox.plist
chown root:wheel /Library/LaunchDaemons/com.vpnguard.singbox.plist
chmod 644 /Library/LaunchDaemons/com.vpnguard.singbox.plist

cp "${SCRIPT_DIR}/src/pf/com.vpnguard.pf.plist" /Library/LaunchDaemons/com.vpnguard.pf.plist
chown root:wheel /Library/LaunchDaemons/com.vpnguard.pf.plist
chmod 644 /Library/LaunchDaemons/com.vpnguard.pf.plist

if [[ -f "${SCRIPT_DIR}/src/netwatch/com.vpnguard.netwatch.plist" ]]; then
    cp "${SCRIPT_DIR}/src/netwatch/com.vpnguard.netwatch.plist" /Library/LaunchDaemons/com.vpnguard.netwatch.plist
    chown root:wheel /Library/LaunchDaemons/com.vpnguard.netwatch.plist
    chmod 644 /Library/LaunchDaemons/com.vpnguard.netwatch.plist
fi

echo -e "    ${C_GREEN}✓ Installed all LaunchDaemons to /Library/LaunchDaemons/${C_RESET}"

# 7. Install PF anchor rules and boot script
echo -e "${C_BOLD}[7/9] Installing Fail-Closed Packet Filter (PF) anchor rules...${C_RESET}"
mkdir -p /etc/pf.anchors
cp "${SCRIPT_DIR}/src/pf/vpnguard.pf.conf" /etc/pf.anchors/vpnguard
chown root:wheel /etc/pf.anchors/vpnguard
chmod 644 /etc/pf.anchors/vpnguard

cp "${SCRIPT_DIR}/src/pf/vpnguard-captive.pf.conf" /etc/pf.anchors/vpnguard-captive
chown root:wheel /etc/pf.anchors/vpnguard-captive
chmod 644 /etc/pf.anchors/vpnguard-captive

cp "${SCRIPT_DIR}/src/pf/vpnguard-pf-boot.sh" /usr/local/libexec/vpnguard-pf-boot.sh
chown root:wheel /usr/local/libexec/vpnguard-pf-boot.sh
chmod 755 /usr/local/libexec/vpnguard-pf-boot.sh

if pfctl -vnf /etc/pf.anchors/vpnguard &>/dev/null && pfctl -vnf /etc/pf.anchors/vpnguard-captive &>/dev/null; then
    echo -e "    ${C_GREEN}✓ /etc/pf.anchors/vpnguard & vpnguard-captive syntax verified cleanly${C_RESET}"
else
    echo -e "${C_RED}[!] Error: PF anchor syntax check failed!${C_RESET}"
    exit 1
fi

PF_CONF="/etc/pf.conf"
if [[ ! -f "${PF_CONF}.vpnguard.bak" ]]; then
    cp "${PF_CONF}" "${PF_CONF}.vpnguard.bak"
fi

PF_CONF_TMP="$(mktemp "${PF_CONF}.XXXXXX")"
trap 'rm -f "${PF_CONF_TMP}"' EXIT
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

if PF_CHECK_OUT="$(pfctl -n -f "${PF_CONF_TMP}" 2>&1)"; then
    chmod 644 "${PF_CONF_TMP}"
    mv "${PF_CONF_TMP}" "${PF_CONF}"
    if ! PF_LOAD_OUT="$(pfctl -f "${PF_CONF}" 2>&1)"; then
        echo -e "    ${C_RED}[!] Error: pfctl -f ${PF_CONF} failed: ${PF_LOAD_OUT}${C_RESET}"
        exit 1
    fi
    echo -e "    ${C_GREEN}✓ Linked anchor into ${PF_CONF}${C_RESET}"
else
    echo -e "    ${C_RED}[!] Error: ${PF_CONF} syntax check failed after anchor insertion (original left untouched): ${PF_CHECK_OUT}${C_RESET}"
    exit 1
fi
trap - EXIT

# 8. Install Helper, Browser Launcher, and Sudoers rules
echo -e "${C_BOLD}[8/9] Installing sandbox helper and configuring hardened sudoers (zero wildcards)...${C_RESET}"
mkdir -p /usr/local/bin

if [[ "${BACKEND_ONLY}" -eq 1 && -f "${SCRIPT_DIR}/libexec/vpnguard-exec" ]] && file -b "${SCRIPT_DIR}/libexec/vpnguard-exec" | grep -q "Mach-O"; then
    cp -f "${SCRIPT_DIR}/libexec/vpnguard-exec" /usr/local/bin/vpnguard-exec
elif xcode-select -p &>/dev/null && command -v clang &>/dev/null && [[ -f "${SCRIPT_DIR}/src/vpnguard_exec.c" ]]; then
    clang -Wall -Wextra -Werror -O2 -arch "${ARCH}" -o /usr/local/bin/vpnguard-exec "${SCRIPT_DIR}/src/vpnguard_exec.c"
elif [[ -f "${SCRIPT_DIR}/libexec/vpnguard-exec" ]] && file -b "${SCRIPT_DIR}/libexec/vpnguard-exec" | grep -q "Mach-O"; then
    cp -f "${SCRIPT_DIR}/libexec/vpnguard-exec" /usr/local/bin/vpnguard-exec
elif [[ -f "${SCRIPT_DIR}/bin/vpnguard-exec" ]] && file -b "${SCRIPT_DIR}/bin/vpnguard-exec" | grep -q "Mach-O"; then
    cp -f "${SCRIPT_DIR}/bin/vpnguard-exec" /usr/local/bin/vpnguard-exec
else
    echo -e "    ${C_RED}[!] Error: Neither clang (Xcode CLT) nor prebuilt Mach-O vpnguard-exec found!${C_RESET}"
    exit 1
fi
chown root:admin /usr/local/bin/vpnguard-exec
chmod 4750 /usr/local/bin/vpnguard-exec

if ! /usr/local/bin/vpnguard --help >/dev/null 2>&1; then
    echo -e "${C_RED}[!] Error: installed /usr/local/bin/vpnguard failed --help check.${C_RESET}"
    exit 1
fi

cp "${SCRIPT_DIR}/src/browser/vpnguard-browser" /usr/local/bin/vpnguard-browser
chown root:wheel /usr/local/bin/vpnguard-browser
chmod 755 /usr/local/bin/vpnguard-browser

mkdir -p /etc/sudoers.d
SUDOERS_FILE="/etc/sudoers.d/vpnguard"
SUDOERS_TMP="$(mktemp "/etc/sudoers.d/.vpnguard.tmp.XXXXXX")"
chown root:wheel "${SUDOERS_TMP}"
chmod 440 "${SUDOERS_TMP}"
cat << 'EOF' > "${SUDOERS_TMP}"
# VPNGuard administrative maintenance rules (strict exact-match, zero wildcards)
Defaults:%admin env_reset
%admin ALL=(ALL) NOPASSWD: /sbin/pfctl -s info, /sbin/pfctl -sr, /sbin/pfctl -a vpnguard -s rules, /sbin/pfctl -a vpnguard -s rules -v, /sbin/pfctl -a vpnguard/egress -s rules
%admin ALL=(ALL) NOPASSWD: /usr/local/bin/vpnguard on, \
    /usr/local/bin/vpnguard on --force, \
    /usr/local/bin/vpnguard off, \
    /usr/local/bin/vpnguard pause 300, \
    /usr/local/bin/vpnguard pause 900, \
    /usr/local/bin/vpnguard resume-if-expired, \
    /usr/local/bin/vpnguard dns-sync, \
    /usr/local/bin/vpnguard status, \
    /usr/local/bin/vpnguard status --json, \
    /usr/local/bin/vpnguard status --json --fast, \
    /usr/local/bin/vpnguard rules get, \
    /usr/local/bin/vpnguard rules apply --stdin, \
    /usr/local/bin/vpnguard lan status --json, \
    /usr/local/bin/vpnguard lan discover --json, \
    /usr/local/bin/vpnguard lan apply --stdin, \
    /usr/local/bin/vpnguard server list, \
    /usr/local/bin/vpnguard server list --json, \
    /usr/local/bin/vpnguard server ping --json, \
    /usr/local/bin/vpnguard server sync-pf, \
    /usr/local/bin/vpnguard server import --stdin, \
    /usr/local/bin/vpnguard server import-vless --stdin, \
    /usr/local/bin/vpnguard server activate --stdin, \
    /usr/local/bin/vpnguard server delete --stdin, \
    /usr/local/bin/vpnguard server update --stdin, \
    /usr/local/bin/vpnguard server sub-list --json, \
    /usr/local/bin/vpnguard server sub-import --stdin, \
    /usr/local/bin/vpnguard server sub-refresh --stdin, \
    /usr/local/bin/vpnguard server sub-delete --stdin, \
    /usr/local/bin/vpnguard failover on, \
    /usr/local/bin/vpnguard failover off, \
    /usr/local/bin/vpnguard failover failback on, \
    /usr/local/bin/vpnguard failover failback off, \
    /usr/local/bin/vpnguard test, \
    /usr/local/bin/vpnguard test --json, \
    /usr/local/bin/vpnguard logs --json
EOF
chmod 440 "${SUDOERS_TMP}"
if visudo -cf "${SUDOERS_TMP}" &>/dev/null; then
    mv -f "${SUDOERS_TMP}" "${SUDOERS_FILE}"
    echo -e "    ${C_GREEN}✓ Installed /etc/sudoers.d/vpnguard (strict, no wildcards)${C_RESET}"
else
    echo -e "    ${C_RED}[!] Error: visudo check failed; leaving existing sudoers untouched${C_RESET}" >&2
    rm -f "${SUDOERS_TMP}"
    exit 1
fi

# 9. Respect template state and persistent desired_state before arming PF / starting daemons
DESIRED_STATE_FILE="/var/db/vpnguard/desired_state"
# Exactly one upstream engine runs in GID 889: the one of the active server (Xray unless AmneziaWG).
ACTIVE_ENGINE="$(/usr/local/bin/vpnguard internal active-engine 2>/dev/null || echo xray)"
if [[ "${ACTIVE_ENGINE}" == "awg" ]]; then
    ENGINE_LABEL="com.vpnguard.awg"
    OTHER_ENGINE_LABEL="com.vpnguard.xray"
else
    ACTIVE_ENGINE="xray"
    ENGINE_LABEL="com.vpnguard.xray"
    OTHER_ENGINE_LABEL="com.vpnguard.awg"
fi

HAS_TEMPLATE_UUID=0
# The xray.json template only matters while Xray is the active engine.
if [[ "${ACTIVE_ENGINE}" == "xray" && -f "/usr/local/etc/vpnguard/xray.json" ]] && grep -q "REPLACE_WITH_UUID" /usr/local/etc/vpnguard/xray.json 2>/dev/null; then
    HAS_TEMPLATE_UUID=1
fi

EXISTING_DESIRED_STATE=""
if [[ -f "${DESIRED_STATE_FILE}" ]]; then
    EXISTING_DESIRED_STATE=$(tr -d '[:space:]' < "${DESIRED_STATE_FILE}" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)
fi

CAPTIVE_PAUSE_ACTIVE=0
if [[ -s "/var/run/vpnguard/pause_until" ]]; then
    CAPTIVE_PAUSE_ACTIVE=1
fi

if [[ "${BACKEND_ONLY}" -eq 1 && "${CAPTIVE_PAUSE_ACTIVE}" -eq 1 ]]; then
    echo -e "${C_BOLD}[9/9] Captive-portal pause is active; leaving the captive PF anchor and daemons untouched...${C_RESET}"
    echo -e "    ${C_YELLOW}[i] New backend files are installed. Protection re-arms with the new code on resume (vpnguard on).${C_RESET}"
elif [[ "${HAS_TEMPLATE_UUID}" -eq 1 ]]; then
    echo -e "${C_BOLD}[9/9] Template xray.json detected (REPLACE_WITH_UUID); leaving Kill-Switch disarmed...${C_RESET}"
    printf 'off\n' > "${DESIRED_STATE_FILE}"
    chown root:wheel "${DESIRED_STATE_FILE}"
    chmod 644 "${DESIRED_STATE_FILE}"
    for label in com.vpnguard.pf com.vpnguard.singbox com.vpnguard.xray com.vpnguard.awg; do
        launchctl disable "system/${label}" 2>/dev/null || true
    done
    for label in com.vpnguard.pf com.vpnguard.singbox com.vpnguard.xray com.vpnguard.awg; do
        launchctl bootout "system/${label}" 2>/dev/null || true
    done
    /usr/local/libexec/vpnguard-pf-boot.sh off >/dev/null 2>&1 || true
    echo -e "    ${C_YELLOW}[i] Configure a valid server in VPNGuard.app or xray.json, then enable protection.${C_RESET}"
elif [[ "${EXISTING_DESIRED_STATE}" == "off" ]]; then
    echo -e "${C_BOLD}[9/9] Respecting desired_state=off; leaving Kill-Switch disarmed...${C_RESET}"
    for label in com.vpnguard.pf com.vpnguard.singbox com.vpnguard.xray com.vpnguard.awg; do
        launchctl disable "system/${label}" 2>/dev/null || true
    done
    for label in com.vpnguard.pf com.vpnguard.singbox com.vpnguard.xray com.vpnguard.awg; do
        launchctl bootout "system/${label}" 2>/dev/null || true
    done
else
    echo -e "${C_BOLD}[9/9] Bootstrapping daemons (${ACTIVE_ENGINE} engine) and arming Fail-Closed PF Kill-Switch...${C_RESET}"
    if [[ "${ACTIVE_ENGINE}" == "awg" ]]; then
        # Re-pin awg.json from the active profile (validated by vpnguard-awg check) before the daemon starts.
        if ! AWG_SYNC_RESULT="$(/usr/local/bin/vpnguard internal sync-awg 2>&1)"; then
            echo -e "    ${C_RED}[!] AmneziaWG config could not be prepared (${AWG_SYNC_RESULT}); PF stays fail-closed.${C_RESET}"
        fi
    fi
    printf 'on\n' > "${DESIRED_STATE_FILE}"
    chown root:wheel "${DESIRED_STATE_FILE}"
    chmod 644 "${DESIRED_STATE_FILE}"

    launchctl disable "system/${OTHER_ENGINE_LABEL}" 2>/dev/null || true
    launchctl bootout "system/${OTHER_ENGINE_LABEL}" 2>/dev/null || true
    launchctl enable system/com.vpnguard.pf 2>/dev/null || true
    launchctl enable "system/${ENGINE_LABEL}" 2>/dev/null || true
    launchctl enable system/com.vpnguard.singbox 2>/dev/null || true

    launchctl bootout system/com.vpnguard.pf 2>/dev/null || true
    launchctl bootstrap system /Library/LaunchDaemons/com.vpnguard.pf.plist 2>/dev/null || launchctl load -w /Library/LaunchDaemons/com.vpnguard.pf.plist 2>/dev/null || true

    /usr/local/libexec/vpnguard-pf-boot.sh on --no-dns-sync

    launchctl bootout "system/${ENGINE_LABEL}" 2>/dev/null || true
    launchctl bootstrap system "/Library/LaunchDaemons/${ENGINE_LABEL}.plist" 2>/dev/null || launchctl load -w "/Library/LaunchDaemons/${ENGINE_LABEL}.plist" 2>/dev/null || true

    launchctl bootout system/com.vpnguard.singbox 2>/dev/null || true
    launchctl bootstrap system /Library/LaunchDaemons/com.vpnguard.singbox.plist 2>/dev/null || launchctl load -w /Library/LaunchDaemons/com.vpnguard.singbox.plist 2>/dev/null || true

    launchctl kickstart -k "system/${ENGINE_LABEL}" 2>/dev/null || true
    launchctl kickstart -k system/com.vpnguard.singbox 2>/dev/null || true

    /usr/local/bin/vpnguard dns-sync || true
fi

if [[ -x "/usr/local/libexec/vpnguard-netwatch" && -f "/Library/LaunchDaemons/com.vpnguard.netwatch.plist" ]]; then
    launchctl enable system/com.vpnguard.netwatch 2>/dev/null || true
    launchctl bootout system/com.vpnguard.netwatch 2>/dev/null || true
    launchctl bootstrap system /Library/LaunchDaemons/com.vpnguard.netwatch.plist 2>/dev/null || launchctl load -w /Library/LaunchDaemons/com.vpnguard.netwatch.plist 2>/dev/null || true
fi

# ADR 0002: vpnguard-netwatch now owns the captive-pause timer. Gently stop any legacy
# detached Python pause-watcher while keeping pause_until/pause_token intact so netwatch
# takes over an active pause seamlessly, then clean up legacy 3.x Python/libexec artifacts.
if [[ -f /var/run/vpnguard/pause_watcher.pid ]]; then
    LEGACY_WATCHER_PID="$(tr -cd '0-9' < /var/run/vpnguard/pause_watcher.pid 2>/dev/null || true)"
    if [[ -n "${LEGACY_WATCHER_PID}" ]] && kill -0 "${LEGACY_WATCHER_PID}" 2>/dev/null; then
        if ps -p "${LEGACY_WATCHER_PID}" -o command= 2>/dev/null | grep -q "pause-watcher"; then
            kill -TERM "${LEGACY_WATCHER_PID}" 2>/dev/null || true
        fi
    fi
    rm -f /var/run/vpnguard/pause_watcher.pid 2>/dev/null || true
fi
rm -rf /usr/local/libexec/vpnguard-python /usr/local/libexec/vpnguard-python.old.* /usr/local/libexec/vpnguard-python.new.* 2>/dev/null || true
rm -f /usr/local/etc/vpnguard/python.sha256 /usr/local/etc/vpnguard/netwatch.sha256 2>/dev/null || true
rm -f /usr/local/libexec/vpnguard-cli /usr/local/libexec/.vpnguard-cli.* 2>/dev/null || true
rm -rf /usr/local/share/vpnguard/src 2>/dev/null || true
rmdir /usr/local/share/vpnguard 2>/dev/null || true

# Persist backend source hash so update.sh & GitHubReleaseUpdater match identically.
# Staged release/updater payloads already carry the canonical hash computed from the full repo;
# recomputing inside a staged bundle would miss app/VPNGuardApp/Sources/*Core.
if [[ -s "${SCRIPT_DIR}/backend.sha256" ]]; then
    cp -f "${SCRIPT_DIR}/backend.sha256" /usr/local/etc/vpnguard/backend.sha256
else
    vpnguard_compute_backend_hash "${SCRIPT_DIR}" > /usr/local/etc/vpnguard/backend.sha256
fi
chown root:wheel /usr/local/etc/vpnguard/backend.sha256 2>/dev/null || true
chmod 644 /usr/local/etc/vpnguard/backend.sha256 2>/dev/null || true

if [[ "${BACKEND_ONLY}" -eq 1 ]]; then
    echo -e "\n${C_BOLD}${C_GREEN}✓ VPNGuard backend update completed successfully.${C_RESET}\n"
    exit 0
fi

echo -e "\n${C_BOLD}${C_GREEN}🎉 VPNGuard Unified System-Wide Installation Completed Successfully!${C_RESET}\n"
echo -e "${C_YELLOW}[i] Note:${C_RESET} User '${TARGET_USER}' was removed from group 'vpnguard' (GID 888) to enforce browser profile isolation."
echo -e "    Log out and log back in (or reboot) for active shell/GUI sessions to drop cached GID 888."
echo -e "Commands:"
echo -e "  • Check status:        ${C_CYAN}vpnguard status${C_RESET}"
echo -e "  • Arm protection:      ${C_CYAN}sudo vpnguard on${C_RESET}"
echo -e "  • Disarm for Wi-Fi:    ${C_CYAN}sudo vpnguard off${C_RESET}\n"
