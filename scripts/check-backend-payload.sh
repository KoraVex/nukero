#!/bin/bash
# Run only on a build host, against both the staged and unpacked application.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
app="${1:?expected a Nukero.app path}"
resources="$app/Contents/Resources"
backend="$resources/backend"
codesign --verify --deep --strict "$app"
{
    cat "$root/app/NukeroApp/Sources/NukeroApp/Services/BackendPayload.swift"
    cat <<'SWIFT'
let resources = URL(fileURLWithPath: CommandLine.arguments[1])
if let path = BackendPayload.invalidComponent(resources: resources) {
    print("Invalid payload component: " + path)
    exit(1)
}
SWIFT
} | swift - "$resources"
# C helpers otherwise inherit the runner's OS version. Check every shipped executable.
target=14.0
if [[ "${2:-}" == --published-1.6.0 && "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" == 1.6.0 ]]; then
    target=15.0
fi
[[ "$(plutil -extract LSMinimumSystemVersion raw "$app/Contents/Info.plist")" == 14.0 ]] || exit 1
for binary in "$app"/Contents/MacOS/* "$backend"/libexec/* "$backend"/third_party/{sing-box,xray}; do
    [[ "$(lipo -archs "$binary")" == arm64 ]] || { echo "Wrong architecture: $binary" >&2; exit 1; }
    minimum="$(otool -l "$binary" | awk '$1 == "minos" {print $2}')"
    if ! awk -v v="$minimum" -v limit="$target" 'BEGIN {
        if (v !~ /^[0-9]+[.][0-9]+([.][0-9]+)?$/) exit 1
        split(v, part, "[.]")
        exit (part[1]+0 > int(limit) || (part[1]+0 == int(limit) && (part[2]+0 || part[3]+0)))
    }'; then
        echo "Unsupported deployment target $minimum in $binary (maximum $target)" >&2
        exit 1
    fi
done
for license in sing-box.LICENSE sing-box.THIRD_PARTY.txt Xray-core.LICENSE nukero-awg.THIRD_PARTY.txt rulesets.NOTICE.txt; do
    test -s "$backend/third_party/LICENSES/$license" || { echo "Missing $license" >&2; exit 1; }
done
for tool in python go; do
    test ! -e "$backend/third_party/$tool" || { echo "Unexpected $tool" >&2; exit 1; }
done
