#!/bin/bash

set -ouex pipefail

### Desktop (Phase 1: stock niri, styled by /etc/niri/config.kdl)
# Installed before system_files/ is copied, so our configs win over the
# packages' defaults (e.g. /etc/greetd/config.toml).
dnf5 -y install \
  niri xwayland-satellite \
  greetd tuigreet \
  swaybg swaylock fuzzel foot \
  redhat-display-fonts redhat-text-fonts \
  xdg-desktop-portal-gnome xdg-desktop-portal-gtk gnome-keyring \
  pipewire-pulseaudio wireplumber \
  mesa-dri-drivers mesa-vulkan-drivers \
  brightnessctl playerctl xdg-user-dirs dconf

# Copy the contents of system_files/ of the git repo to /
cp -avf "/ctx/system_files"/. /

# Boot to the greetd login screen.
systemctl enable greetd.service
systemctl set-default graphical.target

# Compile the GTK defaults in /etc/dconf/db/local.d.
dconf update

# Fail the build if the niri config doesn't parse.
niri validate -c /etc/niri/config.kdl

### Porcelain OS branding
# Users see NAME/PRETTY_NAME (About screens, boot menu) and LOGO.
# ID stays "fedora" on purpose: tools and package scripts rely on it.
OSR=/usr/lib/os-release
sed -i \
  -e 's|^NAME=.*|NAME="Porcelain OS"|' \
  -e 's|^PRETTY_NAME=.*|PRETTY_NAME="Porcelain OS"|' \
  -e 's|^HOME_URL=.*|HOME_URL="https://github.com/porcelain-os/porcelain-os"|' \
  -e 's|^SUPPORT_URL=.*|SUPPORT_URL="https://github.com/porcelain-os/porcelain-os/issues"|' \
  -e 's|^BUG_REPORT_URL=.*|BUG_REPORT_URL="https://github.com/porcelain-os/porcelain-os/issues"|' \
  -e 's|^LOGO=.*|LOGO=porcelain-logo|' \
  "$OSR"
grep -q '^LOGO=' "$OSR" || echo 'LOGO=porcelain-logo' >> "$OSR"
grep -q '^DEFAULT_HOSTNAME=' "$OSR" \
  && sed -i 's|^DEFAULT_HOSTNAME=.*|DEFAULT_HOSTNAME="porcelain"|' "$OSR" \
  || echo 'DEFAULT_HOSTNAME="porcelain"' >> "$OSR"

# Fedora's trademark rules: a public remix must not ship Fedora's logos.
if rpm -q fedora-logos >/dev/null 2>&1; then
  dnf5 -y swap fedora-logos generic-logos
fi

### Build info
mkdir -p /usr/share/porcelain
cat > /usr/share/porcelain/release <<INFO
Porcelain OS
Base: Fedora bootc 45
Built: $(date -u +%Y-%m-%dT%H:%MZ)
INFO
