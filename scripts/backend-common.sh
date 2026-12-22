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
                    NukeroApp|NukeroGolden) continue ;;
                esac
                swift_inputs+=("${src_dir}")
            done
        fi
        find src install.sh scripts/backend-common.sh scripts/fetch-third-party.sh scripts/fetch-build-tools.sh \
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

# Pinned sing-box / Xray for builds from source: NUKERO_THIRD_PARTY_DIR if set, else a per-pin
# cache under ~/Library/Caches/Nukero filled by scripts/fetch-third-party.sh. Prints the directory.
nukero_ensure_third_party_dir() {
    local repo_root="$1"
    if [[ -n "${NUKERO_THIRD_PARTY_DIR:-}" ]]; then
        if [[ ! -x "${NUKERO_THIRD_PARTY_DIR}/sing-box" || ! -x "${NUKERO_THIRD_PARTY_DIR}/xray" || ! -s "${NUKERO_THIRD_PARTY_DIR}/rulesets/geosite-ru.srs" ]]; then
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
        declare -f nukero_build_singbox _nukero_awg_go
    } | shasum -a 256 | awk '{print substr($1, 1, 16)}')"
    local cache="${HOME}/Library/Caches/Nukero/third_party/${arch}-${pin}"
    if [[ ! -x "${cache}/sing-box" || ! -x "${cache}/xray" || ! -s "${cache}/rulesets/geosite-ru.srs" ]]; then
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

# Run the pinned `go` in src/awg with an explicit environment, so a developer's own Go settings (GOFLAGS,
# GOPROXY, GOPRIVATE, go.work, ...) never leak in; module checksums are always verified against go.sum and
# the public checksum database. Usage: _nukero_awg_go <tools-dir> <goarch> <go args...>
_nukero_awg_go() {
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

# Build nukero-awg (src/awg) reproducibly with the pinned toolchain into <output>. With [notices], also
# write the license texts of everything linked into it (Go runtime + each non-main module) to that file:
# the binary ships amneziawg-go (MIT), gVisor (Apache-2.0) and golang.org/x (BSD), whose licenses require it.
nukero_build_awg() {
    local repo_root="$1"
    local output="$2"
    local notices="${3:-}"
    local arch="${NUKERO_ARCH:-$(uname -m)}"
    local goarch
    case "${arch}" in
        arm64) goarch="arm64" ;;
        *) echo "nukero_build_awg: unsupported architecture '${arch}'" >&2; return 1 ;;
    esac
    local tools
    tools="$(nukero_ensure_build_tools_dir "${repo_root}")" || return 1
    if [[ ! -x "${tools}/go/bin/go" ]]; then
        echo "nukero_build_awg: no Go toolchain in ${tools}; run scripts/fetch-build-tools.sh" >&2
        return 1
    fi
    # go build runs inside src/awg: anchor relative paths (the release passes dist/Nukero.app/...)
    # to the caller's directory first, or the binary would land under src/awg instead of the bundle.
    mkdir -p "$(dirname "${output}")" || return 1
    output="$(cd "$(dirname "${output}")" && pwd)/$(basename "${output}")" || return 1
    if [[ -n "${notices}" ]]; then
        mkdir -p "$(dirname "${notices}")" || return 1
        notices="$(cd "$(dirname "${notices}")" && pwd)/$(basename "${notices}")" || return 1
    fi
    (
        cd "${repo_root}/src/awg" || exit 1
        _nukero_awg_go "${tools}" "${goarch}" build -ldflags="-s -w -buildid=" -o "${output}" ./cmd/nukero-awg
    ) || { echo "nukero_build_awg: go build failed" >&2; return 1; }
    chmod 755 "${output}" || return 1
    if [[ -n "${notices}" ]]; then
        nukero_write_awg_notices "${repo_root}" "${tools}" "${goarch}" "${notices}" || return 1
    fi
}

# Deterministic third-party notice file for nukero-awg; fails if a linked module carries no license.
nukero_write_awg_notices() {
    local repo_root="$1" tools="$2" goarch="$3" notices="$4"
    local modules
    modules="$(cd "${repo_root}/src/awg" && _nukero_awg_go "${tools}" "${goarch}" list -deps \
        -f '{{with .Module}}{{if not .Main}}{{.Path}}@{{.Version}} {{.Dir}}{{end}}{{end}}' ./cmd/nukero-awg \
        | LC_ALL=C sort -u)" || { echo "nukero_build_awg: go list failed" >&2; return 1; }
    mkdir -p "$(dirname "${notices}")"
    local tmp="${notices}.tmp.$$"
    # A subshell, so a missing license ends only this block and the temp file is still removed.
    (
        printf 'nukero-awg — third-party license notices\n'
        printf 'The binary is built from src/awg and statically links the components below.\n\n'
        printf '==== Go toolchain and standard library (%s) ====\n\n' "$(cat "${tools}/go/VERSION" 2>/dev/null | head -n 1)"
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
                echo "nukero_build_awg: module ${module} has no license file" >&2
                exit 1
            fi
        done <<< "${modules}"
    ) > "${tmp}" || { rm -f "${tmp}"; return 1; }
    chmod 644 "${tmp}"
    mv -f "${tmp}" "${notices}"
}

# Build minimal custom sing-box reproducibly from the Go module cache (ADR 0006):
# downloads github.com/sagernet/sing-box@v<version> via `go mod download` with GOSUMDB enabled,
# verifies its pinned h1: module hash, builds with minimal tags (with_gvisor,with_clash_api,...),
# and optionally writes LICENSE + third-party Go module notices.
nukero_build_singbox() {
    local repo_root="$1"
    local version="$2"
    local expected_sum="$3"
    local build_tags="$4"
    local output="$5"
    local license_out="${6:-}"
    local notices_out="${7:-}"
    local arch="${NUKERO_ARCH:-$(uname -m)}"
    local goarch
    case "${arch}" in
        arm64) goarch="arm64" ;;
        *) echo "nukero_build_singbox: unsupported architecture '${arch}'" >&2; return 1 ;;
    esac
    local tools
    tools="$(nukero_ensure_build_tools_dir "${repo_root}")" || return 1
    if [[ ! -x "${tools}/go/bin/go" ]]; then
        echo "nukero_build_singbox: no Go toolchain in ${tools}; run scripts/fetch-build-tools.sh" >&2
        return 1
    fi

    mkdir -p "$(dirname "${output}")" || return 1
    output="$(cd "$(dirname "${output}")" && pwd)/$(basename "${output}")" || return 1
    if [[ -n "${license_out}" ]]; then
        mkdir -p "$(dirname "${license_out}")" || return 1
        license_out="$(cd "$(dirname "${license_out}")" && pwd)/$(basename "${license_out}")" || return 1
    fi
    if [[ -n "${notices_out}" ]]; then
        mkdir -p "$(dirname "${notices_out}")" || return 1
        notices_out="$(cd "$(dirname "${notices_out}")" && pwd)/$(basename "${notices_out}")" || return 1
    fi

    local mod_json
    mod_json="$(env -i \
        HOME="${HOME}" PATH="${tools}/go/bin:/usr/bin:/bin" TMPDIR="${TMPDIR:-/tmp}" \
        GOENV=off GOTOOLCHAIN=local GOWORK=off \
        GOPROXY="https://proxy.golang.org,direct" GOSUMDB="sum.golang.org" \
        GOPATH="${tools}/gopath" GOMODCACHE="${tools}/gomod" GOCACHE="${tools}/gocache" \
        go mod download -json "github.com/sagernet/sing-box@v${version}")" || {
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
        _nukero_awg_go "${tools}" "${goarch}" build \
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
        local modules
        modules="$(cd "${mod_dir}" && _nukero_awg_go "${tools}" "${goarch}" list -tags "${build_tags}" -deps \
            -f '{{with .Module}}{{if not .Main}}{{.Path}}@{{.Version}} {{.Dir}}{{end}}{{end}}' ./cmd/sing-box \
            | LC_ALL=C sort -u)" || { echo "nukero_build_singbox: go list failed" >&2; return 1; }
        local tmp="${notices_out}.tmp.$$"
        (
            printf 'sing-box %s (Nukero custom build) — third-party license notices\n' "${version}"
            printf 'Build tags: %s\n\n' "${build_tags}"
            printf '==== Go toolchain and standard library (%s) ====\n\n' "$(head -n 1 "${tools}/go/VERSION" 2>/dev/null || true)"
            cat "${tools}/go/LICENSE"
            local line module dir file
            while IFS= read -r line; do
                [[ -n "${line}" ]] || continue
                module="${line%% *}"
                dir="${line#* }"
                printf '\n==== %s ====\n\n' "${module}"
                while IFS= read -r file; do
                    [[ -n "${file}" ]] || continue
                    if [[ "$(basename "${file}")" != LICENSE* ]]; then
                        printf -- '-- %s --\n' "$(basename "${file}")"
                    fi
                    cat "${file}"
                done < <(find "${dir}" -maxdepth 1 -type f \( -name 'LICENSE*' -o -name 'LICENCE*' -o -name 'COPYING*' -o -name 'NOTICE*' \) | LC_ALL=C sort)
            done <<< "${modules}"
        ) > "${tmp}" || { rm -f "${tmp}"; return 1; }
        chmod 644 "${tmp}"
        mv -f "${tmp}" "${notices_out}"
    fi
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
    if [[ -d "${repo_root}/src" ]]; then
        rsync -a --exclude='__pycache__' --exclude='*.pyc' --exclude='xray/xray.json' --exclude='servers.json' --exclude='.DS_Store' \
            --exclude='/src/awg/nukero-awg' --exclude='nukero-awg' \
            "${repo_root}/src" "${dest_dir}/"
    fi
    if [[ -f "${repo_root}/src/nukero_exec.c" ]]; then
        local arch="${NUKERO_ARCH:-$(uname -m)}"
        clang -Wall -Wextra -Werror -O2 -mmacosx-version-min=14.0 -arch "${arch}" -o "${dest_dir}/libexec/nukero-exec" "${repo_root}/src/nukero_exec.c"
    fi
    if [[ -f "${repo_root}/src/nukero_gid890_exec.c" ]]; then
        local arch="${NUKERO_ARCH:-$(uname -m)}"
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
        rsync -a --exclude='.DS_Store' --exclude='/python' --exclude='/LICENSES/CPython.LICENSE' "${third_party}/" "${dest_dir}/third_party/"
    fi
    if [[ -n "${netwatch_bin}" && -f "${netwatch_bin}" ]]; then
        cp "${netwatch_bin}" "${dest_dir}/libexec/nukero-netwatch"
        chmod 755 "${dest_dir}/libexec/nukero-netwatch"
        strip -x "${dest_dir}/libexec/nukero-netwatch" 2>/dev/null || true
    fi
    if [[ -z "${cli_bin}" && -n "${netwatch_bin}" ]]; then
        local sibling_cli
        sibling_cli="$(dirname "${netwatch_bin}")/nukero-cli"
        [[ -f "${sibling_cli}" ]] && cli_bin="${sibling_cli}"
    fi
    if [[ -n "${cli_bin}" && -f "${cli_bin}" ]]; then
        cp "${cli_bin}" "${dest_dir}/libexec/nukero-cli"
        chmod 755 "${dest_dir}/libexec/nukero-cli"
        strip -x "${dest_dir}/libexec/nukero-cli" 2>/dev/null || true
    fi
    if [[ -z "${probe_bin}" && -n "${netwatch_bin}" ]]; then
        local sibling_probe
        sibling_probe="$(dirname "${netwatch_bin}")/nukero-probe"
        [[ -f "${sibling_probe}" ]] && probe_bin="${sibling_probe}"
    fi
    if [[ -n "${probe_bin}" && -f "${probe_bin}" ]]; then
        cp "${probe_bin}" "${dest_dir}/libexec/nukero-probe"
        chmod 755 "${dest_dir}/libexec/nukero-probe"
        strip -x "${dest_dir}/libexec/nukero-probe" 2>/dev/null || true
    fi

    nukero_compute_backend_hash "${repo_root}" > "${dest_dir}/backend.sha256"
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
    local label="$1" plist="$2" i rc
    nukero_bounded 10 launchctl bootout "system/${label}" >/dev/null 2>&1 || true
    for ((i=0; i<50; i++)); do
        rc=0
        nukero_bounded 4 launchctl print "system/${label}" >/dev/null 2>&1 || rc=$?
        [[ "$rc" == 113 ]] && break
        sleep 0.2
    done
    for i in 1 2 3; do
        if nukero_bounded 10 launchctl bootstrap system "$plist" >/dev/null 2>&1; then return 0; fi
        sleep 1
    done
    echo "[!] Installation failed: bootstrap ${label}" >&2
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
