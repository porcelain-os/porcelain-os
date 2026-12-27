#!/bin/bash
# Installs an image from root's container storage onto a disk file, the way an installer
# does. The image isn't changed; the kernel also logs to the serial port.
#   sudo make-disk.sh IMAGE disk.raw [folder in the system where it finds its updates, as an OCI image]
set -euo pipefail
image=$1
disk=$(realpath -m "$2")
updates=(${3:+--target-transport oci --target-imgref "$3"})
rm -f "$disk"
truncate -s 16G "$disk"
podman run --rm --privileged --pid=host --pull=never \
  --security-opt label=type:unconfined_t \
  -v /dev:/dev -v /var/lib/containers:/var/lib/containers -v "$(dirname "$disk"):/disk" \
  "$image" \
  bootc install to-disk --generic-image --via-loopback --skip-fetch-check "${updates[@]}" \
  --karg console=tty0 --karg console=ttyS0 "/disk/$(basename "$disk")"

# The graphical installer (Anaconda) also writes /etc/fstab, with btrfs options for / that
# `bootc install` never writes. Add the same lines, so the test sees what a real install sees.
loop=$(losetup --find --show --partscan "$disk")
root=$(mktemp -d)
trap 'umount "$root" 2>/dev/null || true; losetup --detach "$loop"' EXIT
udevadm settle
partition=$(lsblk --noheadings --raw --output PATH,SIZE --bytes "$loop" | grep "^${loop}p" | sort -k2 -n | tail -1 | cut -d' ' -f1)
mount "$partition" "$root"
fstabs=("$root"/ostree/deploy/*/deploy/*/etc)
[ -d "${fstabs[0]}" ]
cat > "${fstabs[0]}/fstab" <<FSTAB
#
# /etc/fstab
# Created by anaconda on Tue Dec 22 12:00:00 2026
#
UUID=$(blkid -s UUID -o value "$partition") / btrfs subvol=root,compress=zstd:1 0 0
FSTAB
