#!/bin/bash
set -euo pipefail

if (( $# == 0 )); then
    cd "$(dirname "$0")/.."
    set -- install.sh uninstall.sh update.sh scripts/*.sh src/pf/nukero-pf-boot.sh \
        src/browser/nukero-browser app/NukeroApp/build_app.sh tests/live_test.sh \
        wrappers/claude wrappers/zshrc_snippet.sh
fi

for file in "$@"; do
    /bin/bash -n -- "$file"
done
printf 'Checked %d shell files\n' "$#"
