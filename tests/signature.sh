#!/bin/bash
# Runs in a new image: does it take this update, and would it refuse one that isn't from us?
#   podman run --rm -v "$PWD/tests:/tests:ro" IMAGE /tests/signature.sh ghcr.io/porcelain-os/porcelain-os:latest
# It asks the way bootc does, and only looks: nothing is downloaded.
set -euo pipefail
update=$1
key=/usr/share/pki/porcelain/updates.pub
repo=$(mktemp -d)
ostree init --repo="$repo" --mode=bare-user
look() { ostree container image pull --check "$repo/found" "$repo" "ostree-unverified-registry:$update" 2>&1; }

look || { echo "FAILED: computers wouldn't take $update"; exit 1; }
[ -s "$repo/found" ] || { echo "FAILED: nothing was found"; exit 1; }
echo "signed by us: taken"

rm "$repo/found"
openssl ecparam -name prime256v1 -genkey -noout | openssl ec -pubout -out "$key" 2>/dev/null
if said=$(look); then echo "FAILED: one that somebody else signed is taken"; exit 1; fi
grep -q "signature verification failed" <<< "$said" || { echo "FAILED, but not for its signature: $said"; exit 1; }
echo "signed by somebody else: refused"
