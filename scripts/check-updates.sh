#!/bin/bash
# Read-only weekly maintenance check (docs/development/maintenance.md): compares every pinned upstream component
# with the newest upstream release and reports what needs a bump. Changes nothing, downloads no
# binaries; only small metadata requests to GitHub, the Go module proxy and go.dev.
#
# Usage: scripts/check-updates.sh [--json | --print-pins]
# Exit:  0 — everything current; 10 — at least one update or refresh is due; 1 — a check failed.
# A GitHub token from `gh auth token` is used when available (higher API rate limit); never printed.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
JSON=0
[[ "${1:-}" == "--json" ]] && JSON=1

# Refresh the RIR snapshot behind geoip-ru.srs when it is older than this many days.
RIR_MAX_AGE_DAYS="${NUKERO_RIR_MAX_AGE_DAYS:-35}"

pin() { # pin <file> <VAR> — value of VAR="..." in a script
    sed -nE "s/^$2=\"([^\"]*)\".*/\1/p" "${ROOT}/$1" | head -n 1
}

if [[ "${1:-}" == "--print-pins" ]]; then # offline: the pins this check reads (tests/test_check_updates.py)
    printf 'sing-box=%s\n' "$(pin scripts/fetch-third-party.sh SINGBOX_VERSION)"
    printf 'xray=%s\n' "$(pin scripts/fetch-third-party.sh XRAY_VERSION)"
    printf 'amneziawg-go=%s\n' "$(sed -nE 's#^[[:space:]]*github.com/amnezia-vpn/amneziawg-go/v3 (v[^ ]+).*#\1#p' "${ROOT}/src/awg/go.mod" | head -n 1)"
    printf 'go=%s\n' "$(pin scripts/fetch-build-tools.sh GO_VERSION)"
    printf 'geosite=%s\n' "$(pin scripts/fetch-third-party.sh GEOSITE_COMMIT)"
    printf 'rir=%s\n' "$(pin scripts/build-geoip-ru.sh RIR_SNAPSHOT_DATE)"
    exit 0
fi

TOKEN=""
if command -v gh >/dev/null 2>&1; then
    TOKEN="$(gh auth token 2>/dev/null || true)"
fi
fetch() { # fetch <url> — body on stdout, non-zero on failure
    local args=(-fsSL --proto '=https' --tlsv1.2 --max-time 20)
    if [[ -n "${TOKEN}" && "$1" == https://api.github.com/* ]]; then
        args+=(-H "Authorization: Bearer ${TOKEN}")
    fi
    curl "${args[@]}" "$1"
}
json_field() { # json_field <python expression over d>
    python3 -I -c "import json,sys; d=json.load(sys.stdin); print($1)"
}

ROWS=()
FAILED=0
DUE=0
row() { # row <component> <pinned> <latest> <status> <action>
    ROWS+=("$1|$2|$3|$4|$5")
    case "$4" in
        update|refresh) DUE=1 ;;
        error) FAILED=1 ;;
    esac
}
compare() { # compare <component> <pinned> <latest> <action>
    if [[ -z "$3" ]]; then
        row "$1" "$2" "?" error "$4"
    elif [[ "$2" == "$3" ]]; then
        row "$1" "$2" "$3" ok "-"
    else
        row "$1" "$2" "$3" update "$4"
    fi
}

# sing-box (built from source, ADR 0006)
sb_pin="$(pin scripts/fetch-third-party.sh SINGBOX_VERSION)"
sb_new="$(fetch https://api.github.com/repos/SagerNet/sing-box/releases/latest | json_field 'd["tag_name"].lstrip("v")' 2>/dev/null)"
compare "sing-box" "${sb_pin}" "${sb_new}" "SINGBOX_VERSION + SINGBOX_MODULE_SUM (sum.golang.org)"

# Xray-core (pinned binary)
xr_pin="$(pin scripts/fetch-third-party.sh XRAY_VERSION)"
xr_new="$(fetch https://api.github.com/repos/XTLS/Xray-core/releases/latest | json_field 'd["tag_name"].lstrip("v")' 2>/dev/null)"
compare "Xray-core" "${xr_pin}" "${xr_new}" "XRAY_VERSION + archive SHA-256"

# amneziawg-go (Go module of nukero-awg; Dependabot also opens PRs for it)
awg_pin="$(sed -nE 's#^[[:space:]]*github.com/amnezia-vpn/amneziawg-go/v3 (v[^ ]+).*#\1#p' "${ROOT}/src/awg/go.mod" | head -n 1)"
awg_new="$(fetch https://proxy.golang.org/github.com/amnezia-vpn/amneziawg-go/v3/@latest | json_field 'd["Version"]' 2>/dev/null)"
compare "amneziawg-go" "${awg_pin}" "${awg_new}" "src/awg/go.mod (Dependabot PR)"

# Go toolchain (builds nukero-awg, geoip and sing-box; never bundled)
go_pin="$(pin scripts/fetch-build-tools.sh GO_VERSION)"
go_new="$(fetch 'https://go.dev/VERSION?m=text' 2>/dev/null | head -n 1 | sed 's/^go//')"
compare "Go toolchain" "${go_pin}" "${go_new}" "GO_VERSION + GO_SHA256, toolchain in go.mod"

# geosite rule-sets (immutable commit of the rule-set branch)
gs_pin="$(pin scripts/fetch-third-party.sh GEOSITE_COMMIT)"
gs_new="$(fetch https://api.github.com/repos/SagerNet/sing-geosite/commits/rule-set | json_field 'd["sha"]' 2>/dev/null)"
compare "sing-geosite" "${gs_pin:0:12}" "${gs_new:0:12}" "GEOSITE_COMMIT + both .srs SHA-256"

# geoip-ru.srs: own build from the RIPE NCC snapshot — refresh by age, not by release
rir_date="$(pin scripts/build-geoip-ru.sh RIR_SNAPSHOT_DATE)"
if rir_epoch="$(date -j -f '%Y%m%d' "${rir_date}" '+%s' 2>/dev/null)"; then
    age=$(( ( $(date '+%s') - rir_epoch ) / 86400 ))
    if (( age > RIR_MAX_AGE_DAYS )); then
        row "RIPE snapshot (geoip-ru)" "${rir_date}" "${age} days old" refresh "RIR_SNAPSHOT_DATE/URL/SHA256 + GEOIP_RU_SRS_SHA256"
    else
        row "RIPE snapshot (geoip-ru)" "${rir_date}" "${age} days old" ok "-"
    fi
else
    row "RIPE snapshot (geoip-ru)" "${rir_date}" "?" error "check RIR_SNAPSHOT_DATE"
fi

# Open Dependabot PRs (GitHub Actions pins, Go modules of nukero-awg)
if [[ -n "${TOKEN}" ]]; then
    prs="$(fetch 'https://api.github.com/repos/KoraVex/nukero/pulls?state=open&per_page=50' \
        | json_field 'len([p for p in d if p["user"]["login"].startswith("dependabot")])' 2>/dev/null)"
    if [[ -z "${prs}" ]]; then
        row "Dependabot PRs" "-" "?" error "gh pr list -R KoraVex/nukero"
    elif (( prs > 0 )); then
        row "Dependabot PRs" "-" "${prs} open" update "review, run the CONTRIBUTING checks, merge"
    else
        row "Dependabot PRs" "-" "0 open" ok "-"
    fi
else
    row "Dependabot PRs" "-" "not checked" skipped "gh auth login"
fi

if (( JSON == 1 )); then
    printf '%s\n' "${ROWS[@]}" | python3 -I -c '
import json, sys
keys = ["component", "pinned", "latest", "status", "action"]
print(json.dumps([dict(zip(keys, l.rstrip("\n").split("|"))) for l in sys.stdin], ensure_ascii=False, indent=2))'
else
    printf '%s\n' "${ROWS[@]}" | awk -F'|' '
        BEGIN { printf "%-26s %-14s %-16s %-8s %s\n", "COMPONENT", "PINNED", "LATEST", "STATUS", "ACTION" }
        { printf "%-26s %-14s %-16s %-8s %s\n", $1, $2, $3, $4, $5 }'
fi

(( FAILED == 1 )) && exit 1
(( DUE == 1 )) && exit 10
exit 0
