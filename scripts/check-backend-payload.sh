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
for binary in "$backend"/libexec/* "$backend"/third_party/{sing-box,xray}; do
    [[ "$(lipo -archs "$binary")" == arm64 ]] || { echo "Wrong architecture: $binary" >&2; exit 1; }
done
for license in sing-box.LICENSE sing-box.THIRD_PARTY.txt Xray-core.LICENSE nukero-awg.THIRD_PARTY.txt rulesets.NOTICE.txt; do
    test -s "$backend/third_party/LICENSES/$license" || { echo "Missing $license" >&2; exit 1; }
done
for tool in python go; do
    test ! -e "$backend/third_party/$tool" || { echo "Unexpected $tool" >&2; exit 1; }
done
