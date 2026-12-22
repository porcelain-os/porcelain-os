#!/bin/bash
# Installs an image from root's container storage onto a disk file, the way an installer
# does. The image isn't changed; the kernel also logs to the serial port.
#   sudo make-disk.sh IMAGE disk.raw
set -euo pipefail
image=$1
disk=$(realpath -m "$2")
rm -f "$disk"
truncate -s 12G "$disk"
podman run --rm --privileged --pid=host --pull=never \
  --security-opt label=type:unconfined_t \
  -v /dev:/dev -v /var/lib/containers:/var/lib/containers -v "$(dirname "$disk"):/disk" \
  "$image" \
  bootc install to-disk --generic-image --via-loopback --skip-fetch-check \
  --karg console=tty0 --karg console=ttyS0 "/disk/$(basename "$disk")"
