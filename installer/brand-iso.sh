#!/bin/bash
# Rebrand an installer ISO made by bootc-image-builder, in place.
#   brand-iso.sh <install.iso> <product dir> <version>
#
# 1. Packs <product dir> (our Anaconda look and settings) plus the Red Hat
#    Display fonts into images/product.img, which Anaconda overlays at boot.
# 2. Renames the volume label. osbuild hardcodes "Fedora-S-dvd-<arch>-<ver>"
#    whenever os-release ID=fedora, and the boot configs find the installer
#    by that label, so every config that names it is updated too, including
#    the copies inside the EFI boot images. x86 ISOs have two of those: the
#    file /images/efiboot.img, and a hidden one in its own partition, which is
#    what a PC starts from a USB stick.
# 3. Shows our version instead of Fedora's in the boot menu ("Install Porcelain
#    OS 0.1") and in the installer's title, which it reads from /.buildstamp.
# 4. Re-implants the media checksum so "Test this media" keeps working.
#
# Runs in a Fedora container that has: xorriso isomd5sum cpio gzip mtools
# redhat-display-fonts.
set -euo pipefail

ISO=$(realpath "$1")
PRODUCT=$(realpath "$2")
VERSION=$3
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

OLD=$(xorriso -indev "$ISO" -pvd_info 2>/dev/null | sed -n "s/^Volume Id *: *//p" | tr -d "'")
ARCH=$(echo "$OLD" | cut -d- -f4)
NEW="PorcelainOS-${ARCH:-installer}"
echo "Volume label: ${OLD} -> ${NEW}"
[ -n "$OLD" ] || { echo "Could not read the volume label" >&2; exit 1; }

# Put our label and version into a boot config.
rebrand() {
  sed -i -E -e "s/${OLD}/${NEW}/g" -e "s/Porcelain OS [0-9][0-9.]*/Porcelain OS ${VERSION}/g" "$1"
}

# Rebrand every .cfg inside a FAT image. Sets changed=1 if it did.
patch_fat() {
  local img=$1 name=$2 f
  changed=0
  while read -r f; do
    mcopy -n -o -i "$img" "::$f" "$W/fatcfg"
    if grep -q "$OLD" "$W/fatcfg"; then
      rebrand "$W/fatcfg"
      mcopy -o -i "$img" "$W/fatcfg" "::$f"
      echo "== updated ${name}:${f}"
      changed=1
    fi
  done < <(mdir -/ -b -i "$img" :: | sed 's|^::||' | grep -i '\.cfg$')
}

# 1. product.img (gzipped newc cpio, the format Anaconda's dracut unpacks)
cp -a "$PRODUCT" "$W/product"
mkdir -p "$W/product/usr/share/fonts/porcelain"
cp /usr/share/fonts/redhat/RedHatDisplay-{Light,Regular,Medium,SemiBold}.otf \
  "$W/product/usr/share/fonts/porcelain/"
cat > "$W/product/.buildstamp" <<STAMP
[Main]
Product=Porcelain OS
Version=${VERSION}
BugURL=https://github.com/porcelain-os/porcelain-os/issues
IsFinal=True
STAMP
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
    rebrand "$local_copy"
    MAPS+=(-map "$local_copy" "$cfg")
    echo "== updated ${cfg}"
    cat "$local_copy"
  fi
done

# 2b. The EFI boot image (a FAT image) carries its own grub.cfg.
if xorriso -indev "$ISO" -find /images/efiboot.img 2>/dev/null | grep -q efiboot; then
  xorriso -osirrox on -indev "$ISO" -extract /images/efiboot.img "$W/efiboot.img" 2>/dev/null
  chmod u+w "$W/efiboot.img"
  patch_fat "$W/efiboot.img" efiboot.img
  [ "$changed" = 1 ] && MAPS+=(-map "$W/efiboot.img" /images/efiboot.img)
fi

# 3. Write the new ISO, keeping its boot setup, then swap it in.
xorriso -indev "$ISO" -outdev "$W/branded.iso" \
  -volid "$NEW" \
  -boot_image any replay \
  "${MAPS[@]}"

# 3b. The EFI image firmware really starts. On x86 it isn't a file but a hidden
# partition that xorriso copies over unchanged, so update it where it lies.
read -r BLOCKS LBA < <(xorriso -indev "$W/branded.iso" -report_el_torito plain 2>/dev/null \
  | awk '/^El Torito boot img/ && $7 == "UEFI" { print $(NF-1), $NF }')
[ -n "${LBA:-}" ] || { echo "No UEFI boot image in the ISO" >&2; exit 1; }
read_efi() {
  dd if="$W/branded.iso" of="$1" bs=2048 skip="$LBA" count=$((BLOCKS / 4)) status=none
}
read_efi "$W/efi.img"
patch_fat "$W/efi.img" "UEFI boot image"
if [ "$changed" = 1 ]; then
  dd if="$W/efi.img" of="$W/branded.iso" bs=2048 seek="$LBA" conv=notrunc status=none
fi
# Read it back: a config that names the old label can't find the installer.
read_efi "$W/efi-check.img"
mcopy -n -o -i "$W/efi-check.img" ::/EFI/BOOT/grub.cfg "$W/fatcfg"
if grep -q "$OLD" "$W/fatcfg" || ! grep -q "$NEW" "$W/fatcfg"; then
  echo "The UEFI boot menu doesn't look for ${NEW}" >&2
  exit 1
fi
if ! grep -qF "'Install Porcelain OS ${VERSION}'" "$W/fatcfg"; then
  echo "The UEFI boot menu doesn't say Porcelain OS ${VERSION}" >&2
  exit 1
fi

implantisomd5 --force "$W/branded.iso"
mv -f "$W/branded.iso" "$ISO"

echo "== result"
xorriso -indev "$ISO" -pvd_info 2>/dev/null | grep -i "Volume Id"
xorriso -indev "$ISO" -report_el_torito plain 2>/dev/null | tail -n +1
if grep -rli fedora "$W/iso" 2>/dev/null; then
  echo "Note: the configs above still mention Fedora:"
  grep -rni fedora "$W/iso" || true
fi
