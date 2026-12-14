#!/bin/bash
# Generates an Ed25519 release-signing key pair for VPNGuard updates.
#
# Usage: scripts/generate-release-signing-key.sh <private-key-output-file>
#
# The private key (raw 32 bytes, base64) is written to the given file with mode 0600 and never printed.
# Keep a BACKUP key offline (password manager, encrypted USB) — never in GitHub. Put its public key, printed
# below, into GitHubReleaseUpdater.backupPublicKeysBase64 and ship a release before you ever need it.
#
# Rotation when the primary key is lost or leaked:
#   1. Set GitHub secret RELEASE_SIGNING_PRIVATE_KEY to the backup private key.
#   2. Make the backup key embeddedPublicKeyBase64, remove the retired key, add a fresh backup key.
#   3. Release. Installed apps accept it because they already trust the backup key.
set -euo pipefail

out="${1:-}"
if [[ -z "${out}" ]]; then
    echo "usage: $0 <private-key-output-file>" >&2
    exit 2
fi
if [[ -e "${out}" ]]; then
    echo "refusing to overwrite existing ${out}" >&2
    exit 1
fi

umask 077
tmp="$(mktemp "${out}.XXXXXX")"
trap 'rm -f "${tmp}"' EXIT

pub="$(VPNGUARD_KEY_OUT="${tmp}" swift -e '
import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
let path = ProcessInfo.processInfo.environment["VPNGUARD_KEY_OUT"]!
try key.rawRepresentation.base64EncodedString().write(toFile: path, atomically: false, encoding: .utf8)
print(key.publicKey.rawRepresentation.base64EncodedString())
')"

chmod 600 "${tmp}"
mv "${tmp}" "${out}"
trap - EXIT
echo "Private key: ${out} (mode 0600) — move it to offline storage."
echo "Public key:  ${pub}"
