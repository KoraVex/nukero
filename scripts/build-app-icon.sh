#!/bin/bash
# Rebuilds app/NukeroApp/Resources/AppIcon.icns from app/NukeroApp/Design/AppIcon.svg.
# Uses only macOS tools: Quick Look (WebKit) renders the SVG once at 1024 px, sips downscales,
# iconutil packs the iconset. Run by hand after editing the SVG; the build never calls it.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
svg="${repo_root}/app/NukeroApp/Design/AppIcon.svg"
icns="${repo_root}/app/NukeroApp/Resources/AppIcon.icns"

for tool in qlmanage sips iconutil; do
    command -v "${tool}" >/dev/null || { echo "build-app-icon: ${tool} not found (macOS only)" >&2; exit 1; }
done
[[ -f "${svg}" ]] || { echo "build-app-icon: missing ${svg}" >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/nukero-icon.XXXXXX")"
trap 'rm -rf "${work}"' EXIT

cp "${svg}" "${work}/AppIcon.svg"
qlmanage -t -s 1024 -o "${work}" "${work}/AppIcon.svg" >/dev/null 2>&1
master="${work}/AppIcon.svg.png"
[[ -f "${master}" ]] || { echo "build-app-icon: Quick Look did not render the SVG" >&2; exit 1; }
[[ "$(sips -g pixelWidth "${master}" | awk '/pixelWidth/ {print $2}')" == "1024" ]] \
    || { echo "build-app-icon: unexpected render size" >&2; exit 1; }
[[ "$(sips -g hasAlpha "${master}" | awk '/hasAlpha/ {print $2}')" == "yes" ]] \
    || { echo "build-app-icon: render has no transparency" >&2; exit 1; }

iconset="${work}/AppIcon.iconset"
mkdir "${iconset}"
for size in 16 32 128 256 512; do
    sips -z "${size}" "${size}" "${master}" --out "${iconset}/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "${double}" "${double}" "${master}" --out "${iconset}/icon_${size}x${size}@2x.png" >/dev/null
done

iconutil -c icns "${iconset}" -o "${work}/AppIcon.icns"
mv -f "${work}/AppIcon.icns" "${icns}"
echo "build-app-icon: wrote ${icns}"
