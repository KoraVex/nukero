#!/bin/bash
# Rebuilds docs/assets/social-preview.png (README hero and the GitHub Social preview image)
# from docs/assets/social-preview-src/index.html. Uses only macOS tools: swiftc compiles a
# tiny WebKit snapshotter, which renders the page at 1280x640 CSS px (2560x1280 on Retina).
# Run by hand after editing the page; the build never calls it and it is not a backend input.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
src="${repo_root}/docs/assets/social-preview-src"
out="${repo_root}/docs/assets/social-preview.png"

command -v swiftc >/dev/null || { echo "build-social-preview: swiftc not found (macOS only)" >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/nukero-social.XXXXXX")"
trap 'rm -rf "${work}"' EXIT

swiftc -O "${src}/render.swift" -o "${work}/render"
"${work}/render" "${src}/index.html" "${work}/social-preview.png"
mv -f "${work}/social-preview.png" "${out}"
echo "build-social-preview: wrote ${out} ($(sips -g pixelWidth -g pixelHeight "${out}" | awk '/pixel/ {printf "%s ", $2}'))"
