#!/bin/bash
# Start an x86 installer ISO the way a PC starts a USB stick (UEFI, USB disk),
# and fail unless its boot menu gets the installer running.
#   boot-iso.sh <install.iso> <output dir>
# Leaves the boot messages and screenshots in <output dir>.
#
# Needs: qemu-system-x86_64 with KVM, OVMF, socat.
set -euo pipefail

ISO=$(realpath "$1")
OUT=$2
mkdir -p "$OUT"
W=$(mktemp -d)
cp /usr/share/OVMF/OVMF_VARS_4M.fd "$W/vars.fd"
truncate -s 20G "$W/disk.img"

qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 2 -m 4096 -display none \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,file="$W/vars.fd" \
  -drive if=none,id=internal,format=raw,file="$W/disk.img" \
  -device nvme,drive=internal,serial=internal \
  -drive if=none,id=stick,format=raw,readonly=on,file="$ISO" \
  -device qemu-xhci -device usb-storage,drive=stick,removable=on,bootindex=0 \
  -serial "file:$OUT/boot.log" -monitor "unix:$W/monitor,server,nowait" &
QEMU=$!
trap 'kill $QEMU 2>/dev/null || true; rm -rf "$W"' EXIT

monitor() { echo "$1" | socat - "unix-connect:$W/monitor" 2>/dev/null || true; }
# MB read from the stick so far.
read_mb() {
  monitor "info blockstats" | tr -d '\r' \
    | awk -F'rd_bytes=' '/^stick/ { split($2, n, " "); print int(n[1] / 1048576) }'
}

# KEYS: optional keys to press at the menu, in QEMU's names.
for _ in $(seq 60); do grep -aq 'Install Porcelain' "$OUT/boot.log" && break; sleep 1; done
grep -aq 'Install Porcelain' "$OUT/boot.log" || { echo "No boot menu" >&2; monitor "screendump $OUT/failed.ppm"; exit 1; }
sleep 1
for k in ${KEYS:-ret}; do monitor "sendkey $k" >/dev/null; sleep 0.15; done

# The kernel and initrd are about 130 MB. Reading well past that means Linux
# is running and has found the stick by its label.
mb=0
for _ in $(seq 90); do
  mb=$(read_mb); mb=${mb:-0}
  [ "$mb" -gt 400 ] && break
  sleep 1
done
sleep 5
monitor "screendump $OUT/installer.ppm" >/dev/null
sleep 1
echo "Read ${mb} MB from the stick"
if [ "$mb" -le 400 ]; then
  echo "The installer didn't start:" >&2
  strings "$OUT/boot.log" | grep -a 'error' >&2 || true
  exit 1
fi
echo "The installer starts from a USB stick"
