#!/bin/bash

set -ouex pipefail

### Slim the base (CLAUDE.md: minimal by default)
# Server and cloud tooling a desktop never uses. Each group was checked
# with a dry run: none of them takes bootc, podman or rpm-ostree with it.
#   qemu-user-static-*  emulators for foreign CPUs (~173 MB)
#   sos, boto3/botocore Red Hat support reports + Amazon cloud SDK (~129 MB)
#   toolbox             developer containers
#   sssd-*              corporate logins (Active Directory, LDAP)
#   clevis-*            network-bound disk unlocking for servers
#   nfs-utils           NFS network drives
#   openssh-server      remote logins; a desktop shouldn't accept them
#   adcli, samba-*      company logins again, and the Windows network libraries
#                       that only they used
#   kdump-utils, kexec-tools, makedumpfile  crash dumps for servers
#   stalld, NetworkManager-cloud-setup, WALinuxAgent-udev  servers in a cloud
#   console-login-helper-messages-*  server login notices, such as the list of
#                       failed services at the top of every new Terminal
dnf5 -y remove \
  'qemu-user-static*' \
  sos python3-boto3 python3-botocore python3-s3transfer \
  toolbox \
  'sssd*' \
  'clevis*' \
  nfs-utils \
  openssh-server \
  adcli libsmbclient samba-client-libs samba-core-libs samba-ndr-libs samba-common \
  kdump-utils kexec-tools makedumpfile \
  stalld NetworkManager-cloud-setup WALinuxAgent-udev \
  'console-login-helper-messages*'

### Compositor: Porcelain's niri (github.com/porcelain-os/niri)
# Our fork of niri: floating windows by default, title bars for apps that
# want server-side decorations, and minimize. That repo's
# CI builds the RPM and publishes it as a release; we pin the release and
# check its SHA256 (from the release's SHA256SUMS). It replaces Fedora's niri
# (epoch 1, so Fedora's package never wins).
NIRI_RELEASE=porcelain-26.04-23
NIRI_NVR=niri-26.04-23.porcelain.fc45
ARCH=$(uname -m)
case "$ARCH" in
  x86_64)  NIRI_SHA256=e9e61f984ff9feb49d80aa7f34c3e0066b7fe80352af6712c80a31d5408cc39e ;;
  aarch64) NIRI_SHA256=984452bb9a975d9d246ecad39f3542a72f74ced95fe8ffbd39459dc6ecf1c68a ;;
  *) echo "No Porcelain niri build for $ARCH" >&2; exit 1 ;;
esac
NIRI_RPM="/tmp/$NIRI_NVR.$ARCH.rpm"
curl -fsSL --retry 3 -o "$NIRI_RPM" \
  "https://github.com/porcelain-os/niri/releases/download/$NIRI_RELEASE/$NIRI_NVR.$ARCH.rpm"
echo "$NIRI_SHA256  $NIRI_RPM" | sha256sum -c -

### Shell: the wallpaper, top bar and dock (github.com/porcelain-os/shell)
# Written in Rust: the wallpaper, the top bar and the dock (porcelain-shell, one
# process), Settings (porcelain-settings), Files with Disks and the Text Editor
# (porcelain-files), and the Terminal's own commands. Its CI builds the RPM and publishes it as a
# release; we pin the release and check its SHA256 (from the release's
# SHA256SUMS). The RPM pulls in upower for the battery status.
SHELL_RELEASE=v0.25.0-1
SHELL_NVR=porcelain-shell-0.25.0-1.fc45
case "$ARCH" in
  x86_64)  SHELL_SHA256=485d4b16226e5e868f4912ba7933485e68f580d5cb0413748ab9588061e4a188 ;;
  aarch64) SHELL_SHA256=dc00bd2a3ab34acd7325fba579dc7c39d6748d3a97744279aadcee927555baf8 ;;
esac
SHELL_RPM="/tmp/$SHELL_NVR.$ARCH.rpm"
curl -fsSL --retry 3 -o "$SHELL_RPM" \
  "https://github.com/porcelain-os/shell/releases/download/$SHELL_RELEASE/$SHELL_NVR.$ARCH.rpm"
echo "$SHELL_SHA256  $SHELL_RPM" | sha256sum -c -

### Desktop (styled by /etc/niri/config.kdl)
# Installed before system_files/ is copied, so our configs win over the
# packages' defaults (e.g. /etc/greetd/config.toml).
# No weak dependencies: Fedora would otherwise add every "recommended"
# package (alacritty, waybar, file indexers, codecs...). We list what we use.
# Wi-Fi: NetworkManager's Wi-Fi plugin and wpa_supplicant, plus Intel's Wi-Fi
# firmware (only recommended by linux-firmware, so otherwise left out).
# libglvnd-gles: OpenGL ES (libGLESv2.so.2). GTK windows (such as the one
# that opens files if ours can't) need it on GPUs that only offer OpenGL ES, such as UTM's virtio-gpu;
# libepoxy loads it at run time, so nothing pulls it in and GTK aborts without it.
# Sound on laptops: Intel's audio DSP (most Intel laptops since about 2019)
# needs Sound Open Firmware and ALSA's UCM profiles, or the speakers and
# microphone stay silent. pipewire is the sound server itself: its add-ons
# don't require it, so it has to be listed. Bluetooth: bluez (the service only
# starts on machines with a Bluetooth adapter); a pairing menu comes later.
# Passwords: gnome-keyring is the one Secret Service, and gnome-keyring-pam
# unlocks it with the login password (greetd's PAM file already calls it).
# Without Cisco's repository: libheif would bring its H.264 library along, whose
# terms only cover copies that people download from Cisco themselves. Fedora's
# empty stand-in (noopenh264) takes its place.
# flatpak: downloads the Viewer's video decoder from Flathub, for the person who asks.
# git-core: git without its Perl parts (27 MB, one package; all of git is 65).
dnf5 -y install --setopt=install_weak_deps=False \
  --disablerepo=fedora-cisco-openh264 \
  "$NIRI_RPM" "$SHELL_RPM" xwayland-satellite \
  NetworkManager-wifi wpa_supplicant \
  iwlwifi-mvm-firmware iwlwifi-mld-firmware iwlwifi-dvm-firmware \
  alsa-sof-firmware alsa-ucm bluez \
  greetd \
  foot \
  redhat-display-fonts redhat-text-fonts redhat-mono-fonts \
  google-noto-sans-vf-fonts google-noto-color-emoji-fonts \
  xdg-desktop-portal-gnome xdg-desktop-portal-gtk gnome-keyring gnome-keyring-pam \
  pipewire pipewire-pulseaudio pipewire-alsa wireplumber \
  mesa-dri-drivers mesa-vulkan-drivers libglvnd-gles \
  brightnessctl playerctl xdg-user-dirs xdg-utils dconf \
  flatpak \
  git-core
rpm -q noopenh264

### Browser: Liteweb (github.com/porcelain-os/liteweb)
# Firefox's long-term version, repacked. Security fixes can't wait for a pull request: that repo looks for
# them several times a day, tries each one in this image, and publishes it as <series>-<Firefox's version>.
# We pin the series, which stands for our own part of it, and take its newest release every day.
# After the packages above, as it needs git to see the tags. Without repositories: everything it needs is
# here already, and the build should fail if that ever changes.
LITEWEB_SERIES=v1.4
LITEWEB_GIT=https://github.com/porcelain-os/liteweb
LITEWEB_RELEASE=$(git ls-remote --tags --refs "$LITEWEB_GIT" "refs/tags/$LITEWEB_SERIES-*" | sed 's#.*/##' | sort -V | tail -1)
LITEWEB_RPM="porcelain-browser-${LITEWEB_RELEASE#v}.fc45.$ARCH.rpm"
for file in "$LITEWEB_RPM" SHA256SUMS; do
  curl -fsSL --retry 3 -o "/tmp/$file" "$LITEWEB_GIT/releases/download/$LITEWEB_RELEASE/$file"
done
(cd /tmp && grep -F " $LITEWEB_RPM" SHA256SUMS | sha256sum -c -)
dnf5 -y install --disablerepo='*' "/tmp/$LITEWEB_RPM"

# Copy the contents of system_files/ of the git repo to /
cp -avf "/ctx/system_files"/. /

# The licenses: Apache-2.0 for the code and configuration, all rights reserved for Porcelain OS
# artwork (the wallpapers, the logo), and MIT for the Feather Terminal icon.
install -d /usr/share/licenses/porcelain-os
cp -a /ctx/licenses/. /usr/share/licenses/porcelain-os/
# Who and what Porcelain is made with, for Settings, About.
install -Dm644 /ctx/CREDITS /usr/share/porcelain/credits
porcelain-settings --check-credits /usr/share/porcelain/credits
# Our window for opening and saving files, which niri-portals.conf asks for.
test -f /usr/share/xdg-desktop-portal/portals/porcelain.portal

# The Terminal: system_files/ replaces foot.desktop (named Terminal, with the
# Feather terminal icon). Hide foot's client and server entries, which would
# show up in app search as two more terminals.
for entry in footclient foot-server; do
  echo "NoDisplay=true" >> "/usr/share/applications/$entry.desktop"
done
# Refresh the icon cache so the new icon is found.
if command -v gtk-update-icon-cache >/dev/null; then
  gtk-update-icon-cache -f /usr/share/icons/hicolor
fi

# No speech the first time someone uses sudo. Written here, because sudo wants rights that git
# doesn't keep.
install -m 0440 /dev/stdin /etc/sudoers.d/10-porcelain <<< 'Defaults lecture = never'
visudo -c

# Boot to the greetd login screen.
systemctl enable greetd.service
systemctl set-default graphical.target

# Fedora's usage counter pings Fedora's mirrors as a "Fedora" install.
systemctl disable rpm-ostree-countme.timer

# Server services a desktop doesn't use. Installs are plain xfs (no RAID, no
# LVM to monitor; the packages stay for custom partitioning in the
# installer), nothing prints yet (avahi finds printers), and accounts are
# ordinary ones, not systemd-homed.
systemctl disable avahi-daemon.service avahi-daemon.socket \
  mdmonitor.service raid-check.timer lvm2-monitor.service \
  systemd-homed.service systemd-homed-activate.service

# flatpak is here for one thing: the Viewer downloads its video decoder from Flathub with it, for the
# person who asks. Fedora's service would add Fedora's own shop to every computer.
systemctl mask flatpak-add-fedora-repos.service
# It brings this along to ask about parental controls. It starts when it's asked, not with the computer.
systemctl disable accounts-daemon.service

# systemd-remount-fs applies /etc/fstab's options for / to the running system. Here
# / is a read-only composefs overlay, which refuses the btrfs options that the
# installer writes there, so the service failed at every boot. The real disk gets
# its options from the kernel command line.
systemctl mask systemd-remount-fs.service

# One password store: xdg-desktop-portal-gnome pulls in oo7 (a second
# Secret Service), but gnome-keyring is the one in use (niri's portal config
# picks it), so oo7 is masked and can never start beside it.
systemctl --global mask oo7-daemon.service oo7-portal.service

# geoclue's demo program would start with every login, and stay. It answers for the person when a program
# asks where the computer is.
echo "Hidden=true" >> /etc/xdg/autostart/geoclue-demo-agent.desktop

# The top bar and the dock start with niri, for every user, and start again if
# they crash (/usr/lib/systemd/user/porcelain-shell.service).
systemctl --global enable porcelain-shell.service

# Compile the GTK defaults in /etc/dconf/db/local.d.
dconf update

# The window that asks for the password hands it to polkit's own small service, instead of a
# program that anyone can start as root.
systemctl enable polkit-agent-helper.socket
# niri knows that window by its group. The build fails if that got lost on the way.
[ "$(stat -c '%a %u %g' /usr/libexec/porcelain-password)" = "2755 0 780" ]

### The start: no boot menu, no text, only the dots (porcelain-splash, from the shell's RPM)
# New computers have the menu's settings from the first start on. Those that were installed before get them from
# porcelain-started.service.
install -Dm644 /usr/share/porcelain/boot/porcelain.cfg /usr/lib/bootupd/grub2-static/configs.d/42_porcelain.cfg
systemctl enable porcelain-started.path
# The dots start with the kernel, so they have to be in its initial RAM disk, which is made again for that.
# It leaves out what only servers start from: network drives, disks that unlock over the network, Microsoft's cloud.
KERNEL=$(basename /usr/lib/modules/*)
rm -f /usr/lib/dracut/dracut.conf.d/50-bootc-clevis.conf
mkdir -p /var/roothome
DRACUT_NO_XATTR=1 dracut --force --no-hostonly --reproducible --kver "$KERNEL" --add ostree \
  --omit "nfs nvmf walinuxagent network network-manager net-lib kernel-network-modules qemu-net" \
  "/usr/lib/modules/$KERNEL/initramfs.img"
chmod 0644 "/usr/lib/modules/$KERNEL/initramfs.img"
rmdir /var/roothome
lsinitrd "/usr/lib/modules/$KERNEL/initramfs.img" > /tmp/initramfs.txt
grep -q usr/libexec/porcelain-splash /tmp/initramfs.txt

### Updates: only what we signed
# bootc asks these rules before it takes an update. All other images stay as they are in Fedora.
# The publishing job signs with the key's other half, and looks with this rule before anyone gets it.
install -Dm644 /ctx/cosign.pub /usr/share/pki/porcelain/updates.pub
python3 - <<'PY'
import json
path = "/usr/share/containers/policy.json"
with open(path) as file:
    policy = json.load(file)
policy["transports"]["docker"]["ghcr.io/porcelain-os/porcelain-os"] = [{
    "type": "sigstoreSigned",
    "keyPath": "/usr/share/pki/porcelain/updates.pub",
    "signedIdentity": {"type": "matchRepository"},
}]
with open(path, "w") as file:
    json.dump(policy, file, indent=4)
PY

### SELinux: what our own programs need on top of Fedora's policy
semodule --noreload --install /ctx/selinux/porcelain.cil
[ "$(matchpathcon -n /var/lib/porcelain-login/last)" = system_u:object_r:xdm_var_lib_t:s0 ]

# Fail the build if the niri config doesn't parse.
niri validate -c /etc/niri/config.kdl
# The same for the login screen's.
/usr/libexec/porcelain-login --niri-config > /tmp/login.kdl
niri validate -c /tmp/login.kdl
# The shell that its service starts must be installed.
porcelain-shell --version

### Porcelain OS branding
# Users see NAME/PRETTY_NAME (boot menu), IMAGE_VERSION (Settings, About) and LOGO.
# ID and VERSION_ID stay Fedora's on purpose: dnf, the disk image builder and
# package scripts rely on them.
OSR=/usr/lib/os-release
VERSION=$(cat /usr/share/porcelain/version)
[[ $VERSION =~ ^[0-9]+(\.[0-9]+)+$ ]]
sed -i \
  -e 's|^NAME=.*|NAME="Porcelain OS"|' \
  -e 's|^PRETTY_NAME=.*|PRETTY_NAME="Porcelain OS '"$VERSION"'"|' \
  -e 's|^VERSION=.*|VERSION="'"$VERSION"'"|' \
  -e '/^IMAGE_VERSION=/d' \
  -e 's|^HOME_URL=.*|HOME_URL="https://github.com/porcelain-os/porcelain-os"|' \
  -e 's|^SUPPORT_URL=.*|SUPPORT_URL="https://github.com/porcelain-os/porcelain-os/issues"|' \
  -e 's|^BUG_REPORT_URL=.*|BUG_REPORT_URL="https://github.com/porcelain-os/porcelain-os/issues"|' \
  -e 's|^LOGO=.*|LOGO=porcelain-logo|' \
  "$OSR"
echo "IMAGE_VERSION=\"$VERSION\"" >> "$OSR"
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
Porcelain OS $VERSION
Base: Fedora bootc 45
Built: $(date -u +%Y-%m-%dT%H:%MZ)
INFO
