#!/bin/bash
# Shared backend payload staging and canonical hash calculation for Nukero.
# Sourced by install.sh, update.sh, app/NukeroApp/build_app.sh, and CI release.yml.

nukero_compute_backend_hash() {
    local root_dir="$1"
    (
        cd "${root_dir}"
        local swift_inputs=()
        [[ -f "app/NukeroApp/Package.swift" ]] && swift_inputs+=("app/NukeroApp/Package.swift")
        [[ -f "app/NukeroApp/Package.resolved" ]] && swift_inputs+=("app/NukeroApp/Package.resolved")
        if [[ -d "app/NukeroApp/Sources" ]]; then
            local src_dir
            for src_dir in app/NukeroApp/Sources/*; do
                [[ -d "${src_dir}" ]] || continue
                case "$(basename "${src_dir}")" in
                    NukeroApp) continue ;;
                esac
                swift_inputs+=("${src_dir}")
            done
        fi
        find src install.sh scripts/backend-common.sh scripts/fetch-third-party.sh scripts/fetch-build-tools.sh scripts/build-geoip-ru.sh \
            "${swift_inputs[@]}" -type f \
            ! -name 'nukero-xray' ! -name 'nukero-exec' ! -name 'nukero-awg' \
            ! -name '*_test.go' \
            ! -name 'xray.json' ! -name 'servers.json' \
            ! -path '*/__pycache__/*' ! -name '*.pyc' ! -name '.DS_Store' \
            -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}'
    )
}

# Rotated Nukero logs (<dir>/nukero*.log.1) are never readable by other local users. A backup
# that is world-readable predates that rule and may come from a verbose sing-box level that recorded
# visited domains, so it is removed; any other backup loses group write and all world access.
# Symlinks are skipped, never followed. Run by install.sh (as root) on every install and update.
nukero_secure_log_backups() {
    local dir="${1:-/var/log}" f mode
    for f in "${dir}"/nukero*.log.1; do
        [[ -f "${f}" && ! -L "${f}" ]] || continue
        mode="$(stat -f '%Lp' "${f}")" || continue
        if (( (8#${mode} & 8#007) != 0 )); then
            rm -f "${f}"
        else
            chmod g-wx,o-rwx "${f}"
        fi
    done
}

# Content hash of a directory tree: relative paths + file contents + symlink targets, never mtimes,
# so a cp -R / ditto copy hashes the same and any edit or swapped symlink does not.
nukero_compute_tree_hash() {
    local dir="$1"
    (
        cd "${dir}" || exit 1
        {
            find . -type f ! -name '.DS_Store' -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256
            find . -type l -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' link; do
                printf 'L %s -> %s\n' "${link}" "$(readlink "${link}")"
            done
        } | shasum -a 256 | awk '{print $1}'
    )
}

# Root executes code from these paths: every ancestor must be root-owned and not group/other-writable,
# or a non-root user could swap the directory under us.
nukero_assert_root_owned_chain() {
    local p="$1" owner mode
    while :; do
        owner="$(stat -f '%u' "${p}" 2>/dev/null)" || { echo "unsafe: cannot stat ${p}" >&2; return 1; }
        mode="$(stat -f '%Lp' "${p}" 2>/dev/null)" || { echo "unsafe: cannot stat ${p}" >&2; return 1; }
        if [[ "${owner}" != "0" ]] || (( (8#${mode} & 8#022) != 0 )); then
            echo "unsafe ownership/permissions on ${p} (uid ${owner}, mode ${mode})" >&2
            return 1
        fi
        [[ "${p}" == "/" ]] && return 0
        p="$(dirname "${p}")"
    done
}

_nukero_third_party_ready() {
    [[ -x "$1/sing-box" && -x "$1/xray" && -s "$1/rulesets/geosite-ru.srs" &&
       -s "$1/rulesets/geoip-ru.srs" && -s "$1/rulesets/geosite-category-ads-all.srs" ]]
}

# Pinned sing-box / Xray for builds from source: NUKERO_THIRD_PARTY_DIR if set, else a per-pin
# cache under ~/Library/Caches/Nukero filled by scripts/fetch-third-party.sh. Prints the directory.
nukero_ensure_third_party_dir() {
    local repo_root="$1"
    if [[ -n "${NUKERO_THIRD_PARTY_DIR:-}" ]]; then
        if ! _nukero_third_party_ready "${NUKERO_THIRD_PARTY_DIR}"; then
            echo "NUKERO_THIRD_PARTY_DIR=${NUKERO_THIRD_PARTY_DIR} lacks sing-box/xray/rulesets; run scripts/fetch-third-party.sh" >&2
            return 1
        fi
        printf '%s\n' "${NUKERO_THIRD_PARTY_DIR}"
        return 0
    fi
    local arch="${NUKERO_ARCH:-$(uname -m)}"
    local pin
    # Only what shapes the result: the pin scripts and the functions that build sing-box. Hashing this
    # whole file made every installer edit rebuild sing-box and download Xray again.
    pin="$({
        cat "${repo_root}/scripts/fetch-third-party.sh" "${repo_root}/scripts/fetch-build-tools.sh" "${repo_root}/scripts/build-geoip-ru.sh"
        declare -f nukero_build_singbox _nukero_go _nukero_go_target _nukero_abs_output _nukero_write_go_notices
    } | shasum -a 256 | awk '{print substr($1, 1, 16)}')"
    local cache="${HOME}/Library/Caches/Nukero/third_party/${arch}-${pin}"
    if ! _nukero_third_party_ready "${cache}"; then
        "${repo_root}/scripts/fetch-third-party.sh" "${cache}" "${arch}" >&2 || return 1
    fi
    printf '%s\n' "${cache}"
}

# Pinned Go toolchain that builds nukero-awg: NUKERO_BUILD_TOOLS_DIR if set, else a per-pin cache under
# ~/Library/Caches/Nukero/build-tools filled by scripts/fetch-build-tools.sh. Prints the directory. A build
# tool only: never copied into third_party/ or the app bundle. Runs as the normal user, never as root.
nukero_ensure_build_tools_dir() {
    local repo_root="$1"
    if [[ -n "${NUKERO_BUILD_TOOLS_DIR:-}" ]]; then
        if [[ ! -x "${NUKERO_BUILD_TOOLS_DIR}/go/bin/go" ]]; then
            echo "NUKERO_BUILD_TOOLS_DIR=${NUKERO_BUILD_TOOLS_DIR} lacks go/bin/go; run scripts/fetch-build-tools.sh" >&2
            return 1
        fi
        printf '%s\n' "${NUKERO_BUILD_TOOLS_DIR}"
        return 0
    fi
    local arch="${NUKERO_ARCH:-$(uname -m)}"
    local pin
    pin="$(shasum -a 256 "${repo_root}/scripts/fetch-build-tools.sh" | awk '{print substr($1, 1, 16)}')"
    local cache="${HOME}/Library/Caches/Nukero/build-tools/${arch}-${pin}"
    if [[ ! -x "${cache}/go/bin/go" ]]; then
        "${repo_root}/scripts/fetch-build-tools.sh" "${cache}" "${arch}" >&2 || return 1
    fi
    printf '%s\n' "${cache}"
}

# Run the pinned `go` with an explicit environment, so a developer's own Go settings (GOFLAGS,
# GOPROXY, GOPRIVATE, go.work, ...) never leak in; module checksums are always verified against go.sum and
# the public checksum database. Usage: _nukero_go <tools-dir> <goarch> <go args...>
_nukero_go() {
    local tools="$1" goarch="$2"
    shift 2
    env -i \
        HOME="${HOME}" PATH="${tools}/go/bin:/usr/bin:/bin" TMPDIR="${TMPDIR:-/tmp}" \
        GOENV=off GOTOOLCHAIN=local GOWORK=off GOFLAGS="-mod=readonly -trimpath" \
        GOPROXY="https://proxy.golang.org,direct" GOSUMDB="sum.golang.org" \
        CGO_ENABLED=0 GOOS=darwin GOARCH="${goarch}" \
        GOPATH="${tools}/gopath" GOMODCACHE="${tools}/gomod" GOCACHE="${tools}/gocache" \
        go "$@"
}

# Resolve the target architecture and the pinned toolchain for one build; sets `goarch` and `tools` in the
# calling function. Usage: _nukero_go_target <caller-name> <repo-root>
_nukero_go_target() {
    local caller="$1" repo_root="$2" arch="${NUKERO_ARCH:-$(uname -m)}"
    case "${arch}" in
        arm64) goarch="arm64" ;;
        *) echo "${caller}: unsupported architecture '${arch}'" >&2; return 1 ;;
    esac
    tools="$(nukero_ensure_build_tools_dir "${repo_root}")" || return 1
}

# Create the parent directory of an output file and print its absolute path. `go build` runs inside the
# module directory: a relative path (the release passes dist/Nukero.app/...) would otherwise land there.
_nukero_abs_output() {
    local dir
    mkdir -p "$(dirname "$1")" || return 1
    dir="$(cd "$(dirname "$1")" && pwd)" || return 1
    printf '%s/%s\n' "${dir}" "$(basename "$1")"
}

# Deterministic third-party notice file for a Go binary: <header>, the Go runtime license, then the license
# texts of every linked non-main module. Fails if a linked module carries no license.
# Usage: _nukero_write_go_notices <caller> <tools> <goarch> <module-dir> <notices> <header> <package> [list flags...]
_nukero_write_go_notices() {
    local caller="$1" tools="$2" goarch="$3" module_dir="$4" notices="$5" header="$6" package="$7"
    shift 7
    local modules
    modules="$(set -o pipefail; cd "${module_dir}" && _nukero_go "${tools}" "${goarch}" list "$@" -deps \
        -f '{{with .Module}}{{if not .Main}}{{.Path}}@{{.Version}} {{.Dir}}{{end}}{{end}}' "${package}" \
        | LC_ALL=C sort -u)" || { echo "${caller}: go list failed" >&2; return 1; }
    mkdir -p "$(dirname "${notices}")" || return 1
    local tmp="${notices}.tmp.$$"
    # A subshell, so a missing license ends only this block and the temp file is still removed.
    (
        printf '%s\n\n' "${header}"
        printf '==== Go toolchain and standard library (%s) ====\n\n' "$(head -n 1 "${tools}/go/VERSION" 2>/dev/null)"
        cat "${tools}/go/LICENSE"
        local line module dir found file
        while IFS= read -r line; do
            [[ -n "${line}" ]] || continue
            module="${line%% *}"
            dir="${line#* }"
            printf '\n==== %s ====\n\n' "${module}"
            found=0
            while IFS= read -r file; do
                [[ -n "${file}" ]] || continue
                found=1
                if [[ "$(basename "${file}")" != LICENSE* ]]; then
                    printf -- '-- %s --\n' "$(basename "${file}")"
                fi
                cat "${file}"
            done < <(find "${dir}" -maxdepth 1 -type f \( -name 'LICENSE*' -o -name 'LICENCE*' -o -name 'COPYING*' -o -name 'NOTICE*' \) | LC_ALL=C sort)
            if [[ "${found}" -eq 0 ]]; then
                echo "${caller}: module ${module} has no license file" >&2
                exit 1
            fi
        done <<< "${modules}"
    ) > "${tmp}" || { rm -f "${tmp}"; return 1; }
    chmod 644 "${tmp}"
    mv -f "${tmp}" "${notices}"
}

# Build nukero-awg (src/awg) reproducibly with the pinned toolchain into <output>. With [notices], also
# write the license texts of everything linked into it (Go runtime + each non-main module) to that file:
# the binary ships amneziawg-go (MIT), gVisor (Apache-2.0) and golang.org/x (BSD), whose licenses require it.
nukero_build_awg() {
    local repo_root="$1" output="$2" notices="${3:-}"
    local goarch tools
    _nukero_go_target nukero_build_awg "${repo_root}" || return 1
    output="$(_nukero_abs_output "${output}")" || return 1
    if [[ -n "${notices}" ]]; then
        notices="$(_nukero_abs_output "${notices}")" || return 1
    fi
    (
        cd "${repo_root}/src/awg" || exit 1
        _nukero_go "${tools}" "${goarch}" build -ldflags="-s -w -buildid=" -o "${output}" ./cmd/nukero-awg
    ) || { echo "nukero_build_awg: go build failed" >&2; return 1; }
    chmod 755 "${output}" || return 1
    if [[ -n "${notices}" ]]; then
        nukero_write_awg_notices "${repo_root}" "${tools}" "${goarch}" "${notices}" || return 1
    fi
}

nukero_write_awg_notices() {
    local repo_root="$1" tools="$2" goarch="$3" notices="$4"
    _nukero_write_go_notices nukero_build_awg "${tools}" "${goarch}" "${repo_root}/src/awg" "${notices}" \
        $'nukero-awg — third-party license notices\nThe binary is built from src/awg and statically links the components below.' \
        ./cmd/nukero-awg
}

# Build minimal custom sing-box reproducibly from the Go module cache (ADR 0006):
# downloads github.com/sagernet/sing-box@v<version> via `go mod download` with GOSUMDB enabled,
# verifies its pinned h1: module hash, builds with minimal tags (with_gvisor,with_clash_api,...),
# and optionally writes LICENSE + third-party Go module notices.
nukero_build_singbox() {
    local repo_root="$1" version="$2" expected_sum="$3" build_tags="$4" output="$5"
    local license_out="${6:-}" notices_out="${7:-}"
    local goarch tools
    _nukero_go_target nukero_build_singbox "${repo_root}" || return 1
    output="$(_nukero_abs_output "${output}")" || return 1
    if [[ -n "${license_out}" ]]; then
        license_out="$(_nukero_abs_output "${license_out}")" || return 1
    fi
    if [[ -n "${notices_out}" ]]; then
        notices_out="$(_nukero_abs_output "${notices_out}")" || return 1
    fi

    local mod_json
    mod_json="$(_nukero_go "${tools}" "${goarch}" mod download -json "github.com/sagernet/sing-box@v${version}")" || {
        echo "nukero_build_singbox: go mod download failed for sing-box@v${version}" >&2
        return 1
    }

    local mod_dir mod_sum
    mod_dir="$(printf '%s' "${mod_json}" | awk -F'"' '/"Dir":/ {print $4; exit}')"
    mod_sum="$(printf '%s' "${mod_json}" | awk -F'"' '/"Sum":/ {print $4; exit}')"
    if [[ -z "${mod_dir}" || ! -d "${mod_dir}" ]]; then
        echo "nukero_build_singbox: failed to locate downloaded module dir" >&2
        return 1
    fi
    if [[ "${mod_sum}" != "${expected_sum}" ]]; then
        echo "nukero_build_singbox: module hash mismatch for sing-box@v${version}: expected ${expected_sum}, got ${mod_sum}" >&2
        return 1
    fi

    (
        cd "${mod_dir}" || exit 1
        _nukero_go "${tools}" "${goarch}" build \
            -tags "${build_tags}" \
            -ldflags="-checklinkname=0 -s -w -buildid= -X github.com/sagernet/sing-box/constant.Version=${version}" \
            -o "${output}" ./cmd/sing-box
    ) || { echo "nukero_build_singbox: go build failed" >&2; return 1; }
    chmod 755 "${output}" || return 1

    if [[ -n "${license_out}" ]]; then
        if [[ ! -f "${mod_dir}/LICENSE" ]]; then
            echo "nukero_build_singbox: LICENSE missing in ${mod_dir}" >&2
            return 1
        fi
        install -m 644 "${mod_dir}/LICENSE" "${license_out}" || return 1
    fi

    if [[ -n "${notices_out}" ]]; then
        _nukero_write_go_notices nukero_build_singbox "${tools}" "${goarch}" "${mod_dir}" "${notices_out}" \
            "sing-box ${version} (Nukero custom build) — third-party license notices"$'\n'"Build tags: ${build_tags}" \
            ./cmd/sing-box -tags "${build_tags}" || return 1
    fi
}

# Copy one release Swift product into the payload, executable and without local symbols.
_nukero_stage_swift_binary() {
    cp "$1" "$2" || return 1
    chmod 755 "$2" || return 1
    strip -x "$2" 2>/dev/null || true
}

nukero_stage_backend_payload() {
    local repo_root="$1"
    local dest_dir="$2"
    local netwatch_bin="${3:-}"
    local cli_bin="${4:-}"
    local probe_bin="${5:-}"

    # Pinned, checksum-verified sing-box / Xray (scripts/fetch-third-party.sh). Checked first so a
    # bad directory fails before anything is compiled or copied.
    local third_party="${NUKERO_THIRD_PARTY_DIR:-}"
    if [[ -n "${third_party}" ]]; then
        if [[ ! -x "${third_party}/sing-box" || ! -x "${third_party}/xray" ]]; then
            echo "NUKERO_THIRD_PARTY_DIR=${third_party} lacks sing-box/xray; run scripts/fetch-third-party.sh" >&2
            return 1
        fi
    fi

    mkdir -p "${dest_dir}/libexec" "${dest_dir}/scripts"

    if [[ -f "${repo_root}/install.sh" ]]; then
        cp "${repo_root}/install.sh" "${dest_dir}/install.sh"
        chmod +x "${dest_dir}/install.sh"
    fi
    # Run by the app's «Удалить Nukero…» (Settings → Данные). Not part of backend.sha256: nothing
    # installs it, so editing it must not offer users a root reinstall; the app's signature covers it.
    if [[ -f "${repo_root}/uninstall.sh" ]]; then
        cp "${repo_root}/uninstall.sh" "${dest_dir}/uninstall.sh"
        chmod +x "${dest_dir}/uninstall.sh"
    fi
    if [[ -f "${repo_root}/scripts/backend-common.sh" ]]; then
        cp "${repo_root}/scripts/backend-common.sh" "${dest_dir}/scripts/backend-common.sh"
        chmod +x "${dest_dir}/scripts/backend-common.sh"
    fi
    # Part of backend.sha256: it pins the sing-box/Xray versions and digests, so bumping a pin alone
    # still changes the hash and offers users a backend update that installs the new binaries.
    if [[ -f "${repo_root}/scripts/fetch-third-party.sh" ]]; then
        cp "${repo_root}/scripts/fetch-third-party.sh" "${dest_dir}/scripts/fetch-third-party.sh"
        chmod +x "${dest_dir}/scripts/fetch-third-party.sh"
    fi
    # Part of backend.sha256 for the same reason: it pins the Go toolchain that builds nukero-awg.
    if [[ -f "${repo_root}/scripts/fetch-build-tools.sh" ]]; then
        cp "${repo_root}/scripts/fetch-build-tools.sh" "${dest_dir}/scripts/fetch-build-tools.sh"
        chmod +x "${dest_dir}/scripts/fetch-build-tools.sh"
    fi
    if [[ -f "${repo_root}/scripts/build-geoip-ru.sh" ]]; then
        cp "${repo_root}/scripts/build-geoip-ru.sh" "${dest_dir}/scripts/build-geoip-ru.sh"
        chmod +x "${dest_dir}/scripts/build-geoip-ru.sh"
    fi
    if [[ -d "${repo_root}/src" ]]; then
        rsync -a --exclude='__pycache__' --exclude='*.pyc' --exclude='xray/xray.json' --exclude='servers.json' --exclude='.DS_Store' \
            --exclude='/src/awg/nukero-awg' --exclude='nukero-awg' \
            "${repo_root}/src" "${dest_dir}/"
    fi
    local arch="${NUKERO_ARCH:-$(uname -m)}"
    if [[ -f "${repo_root}/src/nukero_exec.c" ]]; then
        clang -Wall -Wextra -Werror -O2 -mmacosx-version-min=14.0 -arch "${arch}" -o "${dest_dir}/libexec/nukero-exec" "${repo_root}/src/nukero_exec.c"
    fi
    if [[ -f "${repo_root}/src/nukero_gid890_exec.c" ]]; then
        clang -Wall -Wextra -Werror -O2 -mmacosx-version-min=14.0 -arch "${arch}" -o "${dest_dir}/libexec/nukero-gid890-exec" "${repo_root}/src/nukero_gid890_exec.c"
        chmod 755 "${dest_dir}/libexec/nukero-gid890-exec"
    fi
    # AmneziaWG engine, built with the pinned toolchain (its sources under src/awg are hashed above).
    if [[ -f "${repo_root}/src/awg/go.mod" ]]; then
        nukero_build_awg "${repo_root}" "${dest_dir}/libexec/nukero-awg" \
            "${dest_dir}/third_party/LICENSES/nukero-awg.THIRD_PARTY.txt" || return 1
    fi
    # The binaries and the runtime are not hashed here (install.sh tracks them by content hash); their pins
    # are, through scripts/fetch-third-party.sh above.
    if [[ -n "${third_party}" ]]; then
        mkdir -p "${dest_dir}/third_party"
        rsync -a --exclude='.DS_Store' "${third_party}/" "${dest_dir}/third_party/"
    fi
    # The CLI and the probe default to the ones built next to nukero-netwatch.
    if [[ -n "${netwatch_bin}" ]]; then
        [[ -n "${cli_bin}" ]] || cli_bin="$(dirname "${netwatch_bin}")/nukero-cli"
        [[ -n "${probe_bin}" ]] || probe_bin="$(dirname "${netwatch_bin}")/nukero-probe"
    fi
    if [[ -f "${netwatch_bin}" ]]; then
        _nukero_stage_swift_binary "${netwatch_bin}" "${dest_dir}/libexec/nukero-netwatch" || return 1
    fi
    if [[ -f "${cli_bin}" ]]; then
        _nukero_stage_swift_binary "${cli_bin}" "${dest_dir}/libexec/nukero-cli" || return 1
    fi
    if [[ -f "${probe_bin}" ]]; then
        _nukero_stage_swift_binary "${probe_bin}" "${dest_dir}/libexec/nukero-probe" || return 1
    fi

    nukero_compute_backend_hash "${repo_root}" > "${dest_dir}/backend.sha256"
}

# Install one file atomically: a temporary file next to the target gets its owner and mode first, then
# replaces the target by rename. A running script or a mapped signed binary keeps its old inode, and an
# interrupted install never leaves a half-written file. Run by install.sh as root.
# Usage: nukero_install_file <owner:group> <mode> <source> <target>
# An app downloaded with a browser carries com.apple.quarantine on every bundled file, and launchd
# refuses to load a quarantined plist (error 5). `cp -X` and `ditto --noqtn` still copy the attribute,
# so remove it explicitly and check. Call only on a private copy of an already verified payload.
nukero_clear_quarantine() {
    xattr -d com.apple.quarantine "$1" 2>/dev/null || true
    if xattr "$1" 2>/dev/null | grep -qx com.apple.quarantine; then
        echo "[!] Cannot remove the quarantine attribute from $1" >&2
        return 1
    fi
}

nukero_install_file() {
    local owner="$1" mode="$2" src="$3" dst="$4" tmp
    tmp="$(mktemp "$(dirname "${dst}")/.$(basename "${dst}").XXXXXX")" || return 1
    # chown clears setuid bits, so the mode is set last.
    if cp -f "${src}" "${tmp}" && nukero_clear_quarantine "${tmp}" && chown "${owner}" "${tmp}" && chmod "${mode}" "${tmp}" && mv -f "${tmp}" "${dst}"; then
        return 0
    fi
    rm -f "${tmp}"
    echo "[!] Installation failed: ${dst}" >&2
    return 1
}

# Install probes run before the installed revision is committed. Never print command output
# on failure: it can contain service environment variables or network configuration.
nukero_bounded() {
    local seconds="$1" pid deadline
    shift
    "$@" &
    pid=$!
    deadline=$((SECONDS + seconds))
    while kill -0 "$pid" 2>/dev/null; do
        if (( SECONDS >= deadline )); then
            kill -KILL "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 124
        fi
        sleep 0.05
    done
    wait "$pid"
}

nukero_install_step() {
    local stage="$1"
    shift
    nukero_bounded "$@" >/dev/null 2>&1 || {
        echo "[!] Installation failed: $stage" >&2
        return 1
    }
}

# Reload one LaunchDaemon. `bootout` can return while the old job is still exiting, and `bootstrap`
# then fails with "operation in progress": wait until the job is gone and retry before giving up.
nukero_reload_service() {
    local label="$1" plist="$2" i rc reason=""
    nukero_bounded 10 launchctl bootout "system/${label}" >/dev/null 2>&1 || true
    for ((i=0; i<50; i++)); do
        rc=0
        nukero_bounded 4 launchctl print "system/${label}" >/dev/null 2>&1 || rc=$?
        [[ "$rc" == 113 ]] && break
        sleep 0.2
    done
    for i in 1 2 3; do
        rc=0
        reason="$(nukero_bounded 10 launchctl bootstrap system "$plist" 2>&1)" || rc=$?
        [[ "$rc" != 0 ]] || return 0
        sleep 1
    done
    # The app shows only the last line of stderr, so launchd's reason goes on it.
    reason="${reason%%$'\n'*}"
    echo "[!] Installation failed: bootstrap ${label}: ${reason:-exit ${rc}}" >&2
    return 1
}

nukero_service_state() {
    local state rc=0
    state="$(launchctl print "system/$1" 2>/dev/null)" || rc=$?
    if [[ "$2" == running ]]; then
        [[ "$rc" == 0 && "$state" == *"state = running"* ]]
    else
        [[ "$rc" == 113 || ( "$rc" == 0 && "$state" != *"state = running"* ) ]]
    fi
}

# RunAtLoad can already have started the job. A second forced restart races
# launchd and interrupts a working tunnel. The readiness gate checks both jobs.
nukero_start_if_needed() {
    local label="$1"
    if nukero_bounded 4 nukero_service_state "$label" running; then return 0; fi
    nukero_install_step "kickstart $label" 10 launchctl kickstart "system/$label"
}

nukero_mode_ready() {
    local mode="$1" engine="$2" other="$3" rules info main tunnel group
    nukero_service_state com.nukero.netwatch running || return 1
    nukero_service_state "$other" stopped || return 1
    rules="$(pfctl -a nukero -s rules)" || return 1
    if [[ "$mode" != on ]]; then
        nukero_service_state "$engine" stopped || return 1
        nukero_service_state com.nukero.singbox stopped || return 1
        if [[ "$mode" == off ]]; then
            [[ -z "$rules" ]] || return 1
            return 0
        fi
        [[ "$mode" == pause ]] || return 1
    fi
    info="$(pfctl -s info)" || return 1
    main="$(pfctl -sr)" || return 1
    [[ "$info" == *"Status: Enabled"* ]] || return 1
    grep -Eq '^anchor "nukero"( |$)' <<<"$main" || return 1
    if [[ "$mode" == pause ]]; then
        for group in 888 889 890; do
            grep -Eq "^block .*out quick all group (= )?$group$" <<<"$rules" || return 1
        done
        grep -q '^pass out quick all' <<<"$rules" || return 1
        return 0
    fi
    grep -qx 'block return out quick all' <<<"$rules" || return 1
    nukero_service_state "$engine" running || return 1
    nukero_service_state com.nukero.singbox running || return 1
    tunnel="$(ifconfig utun99)" || return 1
    [[ "$tunnel" == *"<UP,"* ]] || return 1
    nc -z -G 1 127.0.0.1 18088 && nc -z -G 1 127.0.0.1 18089
}

# Which part is not up, for the failure message: service names and ports only, never configuration.
nukero_ready_summary() {
    local label port
    for label in "$1" com.nukero.singbox com.nukero.netwatch; do
        nukero_bounded 4 nukero_service_state "$label" running >/dev/null 2>&1 || printf ' %s=down' "$label"
    done
    for port in 18088 18089; do
        nukero_bounded 2 nc -z -G 1 127.0.0.1 "$port" >/dev/null 2>&1 || printf ' port-%s=closed' "$port"
    done
}

# launchd waits 10 s before restarting a job that exited early, so a shorter budget would
# fail an install that is about to succeed. A healthy start still returns within a second.
nukero_wait_ready() {
    local mode="$1" engine="$2" other="$3" cli="$4" budget="${5:-30}" timeout="${6:-4}"
    local deadline response
    nukero_install_step CLI 5 "$cli" --version || return 1
    deadline=$((SECONDS + budget))
    while (( SECONDS < deadline )); do
        if nukero_bounded "$timeout" nukero_mode_ready "$mode" "$engine" "$other" >/dev/null 2>&1; then
            if [[ "$mode" == on ]]; then
                if ! response="$(nukero_bounded 30 "$cli" dns-sync 2>/dev/null)" ||
                    ! grep -Eq '"status"[[:space:]]*:[[:space:]]*"ok"' <<<"$response"; then
                    echo "[!] Installation failed: dns-sync" >&2
                    return 1
                fi
            fi
            # A job can exit immediately after launchd reports its first PID.
            sleep 0.5
            nukero_install_step readiness "$timeout" nukero_mode_ready "$mode" "$engine" "$other"
            return $?
        fi
        sleep 0.3
    done
    local summary=""
    [[ "$mode" == on ]] && summary="$(nukero_ready_summary "$engine")"
    echo "[!] Installation failed: readiness ($mode)${summary}" >&2
    return 1
}
