#!/bin/bash
# Only a verified release may be served from the same origin as the download page.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
cd "${1:?directory containing the three release assets}"
tag="${2:?release tag}"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
archive=Nukero-macos-arm64.zip
bash "$repo/scripts/install-app.sh" --verify-only
ditto -x -k "$archive" unpacked
app=unpacked/Nukero.app
minimum=14
if [[ "$tag" == v1.6.0 ]]; then
    minimum=15
    bash "$repo/scripts/check-backend-payload.sh" "$app" --published-1.6.0
else
    bash "$repo/scripts/check-backend-payload.sh" "$app"
fi
version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
[[ "v$version" == "$tag" ]] || exit 1
digest="$(shasum -a 256 "$archive" | cut -d' ' -f1)"
[[ "$digest" =~ ^[0-9a-f]{64}$ ]] || exit 1
cp -R "$repo/docs/site" site
cp "$archive" "site/Nukero-$tag-macos-arm64.zip"
sed -e "s/@MIN_MACOS@/$minimum/g" -e "s/@RELEASE_TAG@/$tag/g" -e "s/@ARCHIVE_SHA256@/$digest/g" "$repo/docs/site/index.html" > site/index.html
grep -q "$digest" site/index.html
grep -q "$tag" site/index.html
