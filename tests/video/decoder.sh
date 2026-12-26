#!/bin/bash
# Plays our clips with the video decoder from Flathub, in the image. The decoder is only used here; it is
# never a part of the image, and nothing keeps it.
#   decoder.sh pinned        the version in /usr/share/porcelain/video-decoder. It is a warning, and
#                            the newest one is tried, when Flathub no longer has it.
#   decoder.sh newest file   the newest one, if that isn't the pinned one. Writes its line to the file.
set -euo pipefail
clips=$(realpath "$(dirname "$0")/clips")
kind=$(uname -m)
name=runtime/org.freedesktop.Platform.codecs-extra/$kind/25.08-extra
pinned=$(awk -v kind="$kind" '$1 == kind { print $2 }' /usr/share/porcelain/video-decoder)
FLATPAK_USER_DIR=$(mktemp -d)
export FLATPAK_USER_DIR LC_ALL=C.UTF-8
trap 'rm -rf "$FLATPAK_USER_DIR"' EXIT

again() { for wait in 5 20 60 0; do "$@" && return; sleep "$wait"; done; return 1; }
flathub() { flatpak --user "$@"; }
again flathub remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
about=$(again flathub remote-info flathub "$name")
newest=$(sed -n 's/^ *Commit: //p' <<< "$about")
[[ $newest =~ ^[0-9a-f]{64}$ ]] || { echo "::error::Flathub doesn't say which version it has"; exit 1; }

# The way the Viewer does it, too: flatpak only goes back to an older version from an installed one.
older() {
  flathub install --noninteractive --no-related --no-deps --subpath=/none flathub "$name" &&
    flathub update --noninteractive --no-related --no-deps --commit="$1" --subpath= "$name"
}
if [ "$1" = newest ] && [ "$newest" = "$pinned" ]; then
  echo "$kind: $pinned is still the newest"
  exit
fi
if [ "$1" = newest ] || [ "$newest" = "$pinned" ]; then
  again flathub install --noninteractive --no-related --no-deps flathub "$name"
elif ! older "$pinned"; then
  echo "::warning::Flathub no longer has $pinned for $kind, so people get $newest"
  flathub uninstall --noninteractive "$name" || true
  again flathub install --noninteractive --no-related --no-deps flathub "$name"
fi

folder=$(flathub info --show-location "$name")/files/lib
/usr/libexec/porcelain-video-decoder --try "$folder" "$clips"/*
if [ "$1" = newest ]; then
  # "14.8 MB", with a space that isn't one.
  size=$(sed -n 's/^ *Download Size: \([0-9.]*\)[^0-9]*MB$/\1/p' <<< "$about")
  awk -v kind="$kind" -v version="$newest" -v size="${size:-15}" \
    'BEGIN { printf "%s %s %d\n", kind, version, size * 1000000 }' > "$2"
fi
