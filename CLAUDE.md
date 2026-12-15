# Porcelain OS

Porcelain OS is a Linux distribution for everyday users leaving Windows. The aim is
Mac-level ease of use: a premium, minimal desktop, near-seamless Windows app
compatibility later, and no terminal needed for anything normal. Options to go
deep exist, but the defaults must suit an average user.

## How the OS is built
- The whole OS is one bootc container image, defined in this repo.
- `Containerfile`: base image is `quay.io/fedora/fedora-bootc:45` (no desktop).
- `build_files/build.sh`: every package and change. Runs during the image build.
- `system_files/`: files copied as-is onto `/` in the image.
- GitHub Actions builds, signs (cosign, secret `SIGNING_SECRET`) and pushes
  `ghcr.io/porcelain-os/porcelain-os:latest` on every push to `main`.
- `disk_config/iso.toml` + the "Build disk images" workflow make the installer ISO.
- Test machines track the image: `sudo bootc upgrade` / `sudo bootc rollback`.

## Rules
- `/usr` is read-only on installed machines. Every change goes into the image.
- Keep `ID=fedora` in os-release. Only user-visible fields are rebranded.
- No Fedora logos or names in anything a user sees (Fedora trademark rules and
  the premium feel). Credit Fedora only in About -> Credits.
- Never bundle Microsoft software or fonts.
- Lightweight first: event-driven, no polling loops, GPU rendering,
  damage tracking. Translucency must respect a "Reduce transparency" setting.
- Image and tag names are lowercase.

## Desktop plan
- Our own desktop, written in Rust.
- Compositor: a fork of an existing Rust/Smithay compositor (niri or cosmic-comp,
  decision pending). Mac-style floating windows, blur, rounded corners.
- Shell (top bar, dock, widget column, launcher, notifications) as separate
  layer-shell clients, so it works on any wlroots/Smithay compositor.
- Design source of truth: the PorcelainOS design deck (font: Red Hat Display,
  dark porcelain look, frosted panels). Ask for the latest version; do not
  recreate assets from screenshots.

## Status
- Image builds green on the bare fedora-bootc base with branding applied.
- No desktop yet: the image boots to a text login.
- No test hardware yet; a spare x86 laptop is coming.
