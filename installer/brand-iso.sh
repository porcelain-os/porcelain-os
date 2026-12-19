#!/bin/bash
# Rebrand an installer ISO made by bootc-image-builder, in place.
#   brand-iso.sh <install.iso> <product dir>
#
# 1. Packs <product dir> (our Anaconda look and settings) plus the Red Hat
#    Display fonts into images/product.img, which Anaconda overlays at boot.
# 2. Renames the volume label. osbuild hardcodes "Fedora-S-dvd-<arch>-<ver>"
#    whenever os-release ID=fedora, and the boot configs find the installer
#    by that label, so every config that names it is updated too, including
#    the copy inside the EFI boot image.
# 3. Re-implants the media checksum so "Test this media" keeps working.
#
# Runs in a Fedora container that has: xorriso isomd5sum cpio gzip mtools
# redhat-display-fonts.
set -euo pipefail

ISO=$(realpath "$1")
PRODUCT=$(realpath "$2")
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

OLD=$(xorriso -indev "$ISO" -pvd_info 2>/dev/null | sed -n "s/^Volume Id *: *//p" | tr -d "'")
ARCH=$(echo "$OLD" | cut -d- -f4)
NEW="PorcelainOS-${ARCH:-installer}"
echo "Volume label: ${OLD} -> ${NEW}"
[ -n "$OLD" ] || { echo "Could not read the volume label" >&2; exit 1; }

# 1. product.img (gzipped newc cpio, the format Anaconda's dracut unpacks)
cp -a "$PRODUCT" "$W/product"
mkdir -p "$W/product/usr/share/fonts/porcelain"
cp /usr/share/fonts/redhat/RedHatDisplay-{Light,Regular,Medium,SemiBold}.otf \
  "$W/product/usr/share/fonts/porcelain/"
(cd "$W/product" && find . -print0 | cpio --null -o -H newc --quiet) | gzip -9 > "$W/product.img"
MAPS=(-map "$W/product.img" /images/product.img)

# 2a. Boot configs on the ISO file system that name the old label.
mapfile -t CFGS < <(xorriso -indev "$ISO" -find / -type f -name '*.cfg' 2>/dev/null \
  | sed -n "s/^'\(.*\)'$/\1/p")
for cfg in "${CFGS[@]}"; do
  local_copy="$W/iso$cfg"
  mkdir -p "$(dirname "$local_copy")"
  xorriso -osirrox on -indev "$ISO" -extract "$cfg" "$local_copy" 2>/dev/null
  chmod u+w "$local_copy"
  if grep -q "$OLD" "$local_copy"; then
    sed -i "s/${OLD}/${NEW}/g" "$local_copy"
    MAPS+=(-map "$local_copy" "$cfg")
    echo "== updated ${cfg}"
    cat "$local_copy"
  fi
done

# 2b. The EFI boot image (a FAT image) carries its own grub.cfg.
if xorriso -indev "$ISO" -find /images/efiboot.img 2>/dev/null | grep -q efiboot; then
  xorriso -osirrox on -indev "$ISO" -extract /images/efiboot.img "$W/efiboot.img" 2>/dev/null
  chmod u+w "$W/efiboot.img"
  changed=0
  while read -r f; do
    mcopy -n -i "$W/efiboot.img" "::$f" "$W/fatcfg"
    if grep -q "$OLD" "$W/fatcfg"; then
      sed -i "s/${OLD}/${NEW}/g" "$W/fatcfg"
      mcopy -o -i "$W/efiboot.img" "$W/fatcfg" "::$f"
      echo "== updated efiboot.img:${f}"
      changed=1
    fi
  done < <(mdir -/ -b -i "$W/efiboot.img" :: | sed 's|^::||' | grep -i '\.cfg$')
  [ "$changed" = 1 ] && MAPS+=(-map "$W/efiboot.img" /images/efiboot.img)
fi

# 3. Write the new ISO, keeping its boot setup, then swap it in.
xorriso -indev "$ISO" -outdev "$W/branded.iso" \
  -volid "$NEW" \
  -boot_image any replay \
  "${MAPS[@]}"
implantisomd5 --force "$W/branded.iso"
mv -f "$W/branded.iso" "$ISO"

echo "== result"
xorriso -indev "$ISO" -pvd_info 2>/dev/null | grep -i "Volume Id"
xorriso -indev "$ISO" -report_el_torito plain 2>/dev/null | tail -n +1
if grep -rli fedora "$W/iso" 2>/dev/null; then
  echo "Note: the configs above still mention Fedora:"
  grep -rni fedora "$W/iso" || true
fi
