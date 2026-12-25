#!/bin/bash
# Shared frontend (.app) hash calculation and bundle assembly for Nukero.
# Sourced by app/NukeroApp/build_app.sh, update.sh, and CI release.yml.

nukero_resolve_arch() {
    printf '%s\n' "${NUKERO_ARCH:-$(uname -m)}"
}

# App version from VERSION, its single source of truth. A missing or empty file is an error, never a default.
nukero_read_version() {
    local version
    version="$(tr -d '[:space:]' < "$1/VERSION")" || return 1
    [[ -n "${version}" ]] || { echo "VERSION is empty in $1" >&2; return 1; }
    printf '%s\n' "${version}"
}

# Replace an installed app bundle with a freshly built one: copy next to the target, then swap by rename,
# restoring the previous bundle when the swap fails. An interrupted swap is undone by the caller's EXIT trap
# through nukero_recover_app_swap. Usage: nukero_swap_app_bundle <built app> <target app>
nukero_swap_app_bundle() {
    local built="$1" target="$2" dir name
    dir="$(dirname "${target}")"
    name="$(basename "${target}")"
    NUKERO_SWAP_NEW="${dir}/.${name}.new.$$"
    NUKERO_SWAP_OLD="${dir}/.${name}.old.$$"
    NUKERO_SWAP_TARGET="${target}"
    rm -rf "${NUKERO_SWAP_NEW}" "${NUKERO_SWAP_OLD}"
    if ! cp -R "${built}" "${NUKERO_SWAP_NEW}" || [[ ! -x "${NUKERO_SWAP_NEW}/Contents/MacOS/NukeroApp" ]]; then
        echo "[!] Failed to copy ${name} into ${dir}; keeping the existing app." >&2
        nukero_recover_app_swap
        return 1
    fi
    if [[ -d "${target}" ]] && ! mv "${target}" "${NUKERO_SWAP_OLD}"; then
        nukero_recover_app_swap
        return 1
    fi
    if ! mv "${NUKERO_SWAP_NEW}" "${target}"; then
        echo "[!] Failed to install ${target}; restoring the previous app." >&2
        nukero_recover_app_swap
        return 1
    fi
    rm -rf "${NUKERO_SWAP_OLD}"
    NUKERO_SWAP_TARGET=""
}

# Safe to call at any time: does nothing unless a swap started and did not finish.
nukero_recover_app_swap() {
    [[ -n "${NUKERO_SWAP_TARGET:-}" ]] || return 0
    if [[ ! -d "${NUKERO_SWAP_TARGET}" && -d "${NUKERO_SWAP_OLD}" ]]; then
        mv "${NUKERO_SWAP_OLD}" "${NUKERO_SWAP_TARGET}" 2>/dev/null || true
    fi
    rm -rf "${NUKERO_SWAP_NEW}" 2>/dev/null || true
    NUKERO_SWAP_TARGET=""
}

nukero_compute_frontend_hash() {
    local repo_root="$1"
    (
        cd "${repo_root}"
        find VERSION scripts/frontend-common.sh \
            app/NukeroApp/Package.swift \
            app/NukeroApp/build_app.sh \
            app/NukeroApp/Resources \
            app/NukeroApp/Sources \
            -type f ! -name '.DS_Store' \
            -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}'
    )
}

nukero_assemble_app_bundle() {
    local repo_root="$1"
    local build_dir="$2"
    local output_app="$3"
    local version_override="${4:-}"
    local app_pkg_dir="${repo_root}/app/NukeroApp"

    local app_version="${version_override}"
    if [[ -z "${app_version}" ]]; then
        app_version="$(nukero_read_version "${repo_root}")" || return 1
    fi

    mkdir -p "${output_app}/Contents/MacOS" "${output_app}/Contents/Resources"

    cp "${build_dir}/NukeroApp" "${output_app}/Contents/MacOS/NukeroApp"
    chmod +x "${output_app}/Contents/MacOS/NukeroApp"
    strip -x "${output_app}/Contents/MacOS/NukeroApp" 2>/dev/null || true

    cp "${app_pkg_dir}/Resources/Info.plist" "${output_app}/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${app_version}" "${output_app}/Contents/Info.plist"

    if [[ -f "${app_pkg_dir}/Resources/AppIcon.icns" ]]; then
        cp "${app_pkg_dir}/Resources/AppIcon.icns" "${output_app}/Contents/Resources/AppIcon.icns"
    fi

    if [[ -d "${build_dir}/NukeroApp_NukeroApp.bundle" ]]; then
        rm -rf "${output_app}/Contents/Resources/NukeroApp_NukeroApp.bundle"
        cp -R "${build_dir}/NukeroApp_NukeroApp.bundle" "${output_app}/Contents/Resources/NukeroApp_NukeroApp.bundle"
    fi

    echo -n "APPL????" > "${output_app}/Contents/PkgInfo"

    nukero_compute_frontend_hash "${repo_root}" > "${output_app}/Contents/Resources/frontend.sha256"

    # Bundle backend payload + prebuilt nukero-exec + canonical backend.sha256 inside Resources/backend
    # shellcheck source=scripts/backend-common.sh
    source "${repo_root}/scripts/backend-common.sh"
    local netwatch_bin=""
    local cli_bin=""
    local probe_bin=""
    if [[ -f "${build_dir}/nukero-netwatch" ]]; then
        netwatch_bin="${build_dir}/nukero-netwatch"
    fi
    if [[ -f "${build_dir}/nukero-cli" ]]; then
        cli_bin="${build_dir}/nukero-cli"
    fi
    if [[ -f "${build_dir}/nukero-probe" ]]; then
        probe_bin="${build_dir}/nukero-probe"
    fi
    nukero_stage_backend_payload "${repo_root}" "${output_app}/Contents/Resources/backend" "${netwatch_bin}" "${cli_bin}" "${probe_bin}"

    # Strip extended attributes strictly BEFORE ad-hoc codesign (never mutate bundle after signing)
    xattr -cr "${output_app}" 2>/dev/null || true
    codesign --force --deep --sign - "${output_app}"
}
