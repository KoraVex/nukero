#!/bin/bash
# Shared frontend (.app) hash calculation and bundle assembly for VPNGuard.
# Sourced by app/VPNGuardApp/build_app.sh, update.sh, and CI release.yml.

vpnguard_resolve_arch() {
    printf '%s\n' "${VPNGUARD_ARCH:-$(uname -m)}"
}

vpnguard_compute_frontend_hash() {
    local repo_root="$1"
    (
        cd "${repo_root}"
        find VERSION scripts/frontend-common.sh \
            app/VPNGuardApp/Package.swift \
            app/VPNGuardApp/build_app.sh \
            app/VPNGuardApp/Resources \
            app/VPNGuardApp/Sources \
            -type f ! -name '.DS_Store' \
            -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}'
    )
}

vpnguard_assemble_app_bundle() {
    local repo_root="$1"
    local build_dir="$2"
    local output_app="$3"
    local version_override="${4:-}"
    local app_pkg_dir="${repo_root}/app/VPNGuardApp"

    local app_version="3.0.0"
    if [[ -n "${version_override}" ]]; then
        app_version="${version_override}"
    elif [[ -f "${repo_root}/VERSION" ]]; then
        app_version="$(tr -d '[:space:]' < "${repo_root}/VERSION")"
    fi

    mkdir -p "${output_app}/Contents/MacOS" "${output_app}/Contents/Resources"

    cp "${build_dir}/VPNGuardApp" "${output_app}/Contents/MacOS/VPNGuardApp"
    chmod +x "${output_app}/Contents/MacOS/VPNGuardApp"
    strip -x "${output_app}/Contents/MacOS/VPNGuardApp" 2>/dev/null || true

    cp "${app_pkg_dir}/Resources/Info.plist" "${output_app}/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${app_version}" "${output_app}/Contents/Info.plist"

    if [[ -f "${app_pkg_dir}/Resources/AppIcon.icns" ]]; then
        cp "${app_pkg_dir}/Resources/AppIcon.icns" "${output_app}/Contents/Resources/AppIcon.icns"
    fi

    if [[ -d "${build_dir}/VPNGuardApp_VPNGuardApp.bundle" ]]; then
        rm -rf "${output_app}/Contents/Resources/VPNGuardApp_VPNGuardApp.bundle"
        cp -R "${build_dir}/VPNGuardApp_VPNGuardApp.bundle" "${output_app}/Contents/Resources/VPNGuardApp_VPNGuardApp.bundle"
    fi

    echo -n "APPL????" > "${output_app}/Contents/PkgInfo"

    vpnguard_compute_frontend_hash "${repo_root}" > "${output_app}/Contents/Resources/frontend.sha256"

    # Bundle backend payload + prebuilt vpnguard-exec + canonical backend.sha256 inside Resources/backend
    # shellcheck source=scripts/backend-common.sh
    source "${repo_root}/scripts/backend-common.sh"
    local netwatch_bin=""
    local cli_bin=""
    local probe_bin=""
    if [[ -f "${build_dir}/vpnguard-netwatch" ]]; then
        netwatch_bin="${build_dir}/vpnguard-netwatch"
    fi
    if [[ -f "${build_dir}/vpnguard-cli" ]]; then
        cli_bin="${build_dir}/vpnguard-cli"
    fi
    if [[ -f "${build_dir}/vpnguard-probe" ]]; then
        probe_bin="${build_dir}/vpnguard-probe"
    fi
    vpnguard_stage_backend_payload "${repo_root}" "${output_app}/Contents/Resources/backend" "${netwatch_bin}" "${cli_bin}" "${probe_bin}"

    # Strip extended attributes strictly BEFORE ad-hoc codesign (never mutate bundle after signing)
    xattr -cr "${output_app}" 2>/dev/null || true
    codesign --force --deep --sign - "${output_app}"
}
