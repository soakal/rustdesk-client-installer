#!/usr/bin/env bash
# build.sh <profile>: stamps profiles/<profile>.conf into dist/<profile>/
#   install-unix.sh            Linux + macOS:  bash install-unix.sh
#   install-windows.ps1        admins/RMM:     powershell -ExecutionPolicy Bypass -File install-windows.ps1
#   Install-RustDesk-Windows.cmd  the one to hand to people: double-click (= launcher.cmd + the .ps1)
set -euo pipefail
export LC_ALL=C   # every character check below means plain ASCII, whatever the user's locale
# The tool (templates, guides) lives next to this script; profiles/, brand-src/ and dist/ live in RD_ROOT
# (a private repo that keeps the tool in tool/), or next to the script when RD_ROOT is unset.
tool=$(cd "$(dirname "$0")" && pwd)
export RD_ROOT=${RD_ROOT:-$tool}
cd "$RD_ROOT"
val() { sed -n "s/^$1=//p" "$2" | head -1; }
# Text that lands inside bash "...", PowerShell '...', sed and the cmd title: plain characters only.
plain() { [[ -z "$2" || "$2" =~ ^[A-Za-z0-9\ ._,-]+$ ]] || { echo "$1: letters, digits, space . _ , - only" >&2; exit 1; }; }
# check_brand <name>: everything about brand-src/<name>, so make.sh can ask again before saving anything.
check_brand() {
  [[ "$1" =~ ^[a-z0-9-]+$ ]] || { echo "BRAND: a-z 0-9 - only" >&2; exit 1; }
  local b="brand-src/$1"
  [ -f "$b/brand.conf" ] && [ -f "$b/icon.png" ] || { echo "no $b/brand.conf + icon.png" >&2; exit 1; }
  for k in BRAND_NAME TAGLINE; do plain "$k" "$(val $k "$b/brand.conf")"; done
  [[ "$(val CONSOLE_COLOR "$b/brand.conf")" =~ ^[A-Za-z]*$ && "$(val ANSI_COLOR "$b/brand.conf")" =~ ^[0-9\;]*$ ]] ||
    { echo "$b/brand.conf: CONSOLE_COLOR letters only, ANSI_COLOR digits and ; only" >&2; exit 1; }
  ! LC_ALL=C grep -v -E '^(#[ -~]*|[A-Z][A-Z0-9_]*=[ -~]*)?$' "$b/brand.conf" >/dev/null ||
    { echo "$b/brand.conf: only KEY=value and # comment lines, plain ASCII, allowed" >&2; exit 1; }
  python3 -c 'import sys; from PIL import Image; Image.open(sys.argv[1]).load()' "$b/icon.png" 2>/dev/null ||
    { echo "$b/icon.png: not a readable image (or python3 + Pillow missing)" >&2; exit 1; }
}
[ "${1:-}" != --check-brand ] || { check_brand "${2:-}"; exit 0; }
[[ "${1:-}" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "usage: build.sh <profile>  (letters, digits, - and _)" >&2; exit 1; }
conf="profiles/$1.conf"
[ -f "$conf" ] || { echo "no $conf" >&2; exit 1; }
# ACCESS=password (default): permanent password, unlocked by a passphrase at install.
# ACCESS=click: no password and no passphrase; each connection must be accepted on the computer.
access=$(val ACCESS "$conf"); access=${access:-password}
case $access in
  password) grep -q '^PASSWORD_ENC=.' "$conf" || { echo "PASSWORD_ENC empty: run ./make.sh $1 first" >&2; exit 1; } ;;
  click|embedded) { ! grep -q '^PASSWORD_ENC=.' "$conf" && [ "$(val TAILSCALE "$conf")" != key ]; } ||
           { echo "ACCESS=$access: PASSWORD_ENC must be empty and TAILSCALE not key (both need a passphrase)" >&2; exit 1; } ;;
  *) echo "ACCESS: password, click or embedded" >&2; exit 1 ;;
esac
# ACCESS=embedded: the password is NOT in the profile (profiles live in git). It comes from the environment
# variable named by PASSWORD_ENV at build time (e.g. `secret run RD_PW_X -- ./build.sh x`) and is stored,
# readable, inside the built installers: anyone with the file can read it. Keep those files private.
pwline= pwb64=
if [ "$access" = embedded ]; then
  pwvar=$(val PASSWORD_ENV "$conf")
  [[ "$pwvar" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { echo "ACCESS=embedded needs PASSWORD_ENV=<environment variable name>" >&2; exit 1; }
  pwval=${!pwvar:-}
  [ ${#pwval} -ge 8 ] || { echo "\$$pwvar is unset or shorter than 8 characters" >&2; exit 1; }
  [[ "$pwval" != *[\"\\]* ]] || { echo '$'"$pwvar"': no " or \ (Windows cannot pass them to RustDesk)' >&2; exit 1; }
  pwb64=$(printf '%s' "$pwval" | base64 | tr -d '\n')
  pwline="PASSWORD_B64=$pwb64"
  # Owner-only from the first byte, including temp files and an interrupted build; old copies go first,
  # since writing into an existing file keeps its old (maybe readable) mode.
  umask 077
  rm -f "dist/$1/install-unix.sh" "dist/$1/install-windows.ps1" "dist/$1/Install-RustDesk-Windows.cmd" "dist/$1/Install-RustDesk-Linux.deb"
fi
upg=$(val UPGRADE "$conf"); [[ -z "$upg" || "$upg" = latest ]] || { echo "UPGRADE: blank or latest" >&2; exit 1; }
mkdir -p "dist/$1"
# HELPER= in the profile is who the installer tells people to contact (no names by default).
helper=$(val HELPER "$conf"); helper=${helper:-your support person}; plain HELPER "$helper"
ver=$(val VERSION "$conf"); [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "VERSION: x.y.z, e.g. 1.5.4" >&2; exit 1; }
title=RustDesk
win=$(mktemp) unix=$(mktemp); trap 'rm -f "$win" "$unix" "$win.sha"' EXIT
# SHA-256 of each RustDesk download for this VERSION, as published by GitHub; the installers refuse
# anything that doesn't match (a tampered download, a bad mirror, TLS interception).
curl -fsSL "https://api.github.com/repos/rustdesk/rustdesk/releases/tags/$ver" | python3 -c '
import sys, json
names = {"SHA_EXE_X64": "x86_64.exe", "SHA_EXE_ARM64": "aarch64.exe", "SHA_DEB": "x86_64.deb",
         "SHA_RPM": "0.x86_64.rpm", "SHA_DMG_X64": "x86_64.dmg", "SHA_DMG_ARM64": "aarch64.dmg"}
ver = sys.argv[1]
d = {a["name"]: (a.get("digest") or "") for a in json.load(sys.stdin)["assets"]}
for key, suffix in names.items():
    dg = d.get(f"rustdesk-{ver}-{suffix}", "")
    if dg.startswith("sha256:"): print(f"{key}={dg[7:]}")
' "$ver" > "$win.sha" || { echo "could not fetch RustDesk $ver checksums from GitHub" >&2; exit 1; }
grep -q '^SHA_EXE_X64=' "$win.sha" || { echo "no published checksums for RustDesk $ver" >&2; exit 1; }
# Installer version (the tool's VERSION file) is shown in the installers and used to tag releases.
iver=$(tr -d '\r\n' < "$tool/VERSION"); [[ "$iver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "$tool/VERSION: x.y.z" >&2; exit 1; }
# Windows gets the embedded password in the .cmd launcher instead (outside the PowerShell text, see below).
{ cat "$conf"; cat "$win.sha"; echo "INSTALLER_VERSION=$iver"; } | tee "$unix" > "$win"; rm -f "$win.sha"
[ -z "$pwline" ] || echo "$pwline" >> "$unix"
brand=$(val BRAND "$conf")
if [ -n "$brand" ]; then
  # BRAND=<name> pulls in brand-src/<name>/brand.conf and its icon.png (shortcut/app-menu icon).
  check_brand "$brand"
  bdir="brand-src/$brand"
  title=$(val BRAND_NAME "$bdir/brand.conf")
  grep -v '^#' "$bdir/brand.conf" | tee -a "$unix" >> "$win"
  python3 - "$bdir/icon.png" >> "$win" 2>/dev/null <<'PY' || { echo "icon: python3 + Pillow needed" >&2; exit 1; }
import sys, io, base64; from PIL import Image
b = io.BytesIO(); Image.open(sys.argv[1]).save(b, 'ICO', sizes=[(16, 16), (32, 32), (48, 48), (256, 256)])
print('ICON_B64=' + base64.b64encode(b.getvalue()).decode())
PY
  python3 - "$bdir/icon.png" >> "$unix" <<'PY'
import sys, io, base64; from PIL import Image
b = io.BytesIO(); Image.open(sys.argv[1]).convert('RGBA').resize((256, 256), Image.LANCZOS).save(b, 'PNG', optimize=True)
print('ICON_PNG_B64=' + base64.b64encode(b.getvalue()).decode())
PY
fi
# Profile + brand text is pasted into the installers verbatim, so only KEY=value and # comment lines of
# printable ASCII: anything else (a stray line, or a CR PowerShell reads as a line break) could close the
# embedded block and run as code.
! LC_ALL=C grep -v -E '^(#[ -~]*|[A-Z][A-Z0-9_]*=[ -~]*)?$' "$unix" "$win" >/dev/null ||
  { echo "$conf / brand.conf: only KEY=value and # comment lines, plain ASCII, allowed" >&2; exit 1; }
stamp() { sed -e "/^__PROFILE__\$/{r $1" -e 'd}' -e "s|__HELPER__|$helper|g" "$tool/templates/$2" > "dist/$3/$2"; }
stamp "$unix" install-unix.sh "$1"
stamp "$win" install-windows.ps1 "$1"
# The embedded self-delete helper (hidden window + -EncodedCommand) only belongs in ACCESS=embedded builds:
# EDR tools flag that pattern, so every other build leaves it out entirely.
[ "$access" = embedded ] || sed -i '/^ *# BEGIN embedded-only/,/^ *# END embedded-only/d' "dist/$1/install-windows.ps1"
chmod +x "dist/$1/install-unix.sh"
# cmd.exe wants CRLF; the launcher's last line is the #__PS__ marker the PowerShell part is cut at.
# Embedded password: a "rem RDPW=" line in the launcher part, which the PowerShell script reads from the file at
# run time, so it is never part of the script text PowerShell may log. The standalone .ps1 can't carry it.
# Built with bash builtins only, so the password never appears in any process's command line.
{ while IFS= read -r line; do
    [ "$line" != "#__PS__" ] || [ -z "$pwb64" ] || printf 'rem RDPW=%s\n' "$pwb64"
    printf '%s\n' "${line//__TITLE__/$title}"
  done < "$tool/templates/launcher.cmd"
  cat "dist/$1/install-windows.ps1"; } | sed 's/$/\r/' > "dist/$1/Install-RustDesk-Windows.cmd"
[ "$access" != embedded ] || rm -f "dist/$1/install-windows.ps1"
# Linux double-click package (click/embedded only: a package can't ask for a passphrase). It holds the same
# install-unix.sh (root-only, 0700) and its postinst starts it in the background as RD_GUI, because it can't
# run apt itself while dpkg holds the lock. The password is never in postinst (world-readable in dpkg's db).
rm -f "dist/$1/Install-RustDesk-Linux.deb"
# Only with TAILSCALE=none: a Tailscale login would wait in the background for a URL nobody sees.
if { [ "$access" = click ] || [ "$access" = embedded ]; } && [ "$(val TAILSCALE "$conf")" = none ]; then
  command -v dpkg-deb >/dev/null || { echo "dpkg-deb needed for the Linux .deb" >&2; exit 1; }
  pkg=$(printf '%s' "${brand:-$1}" | tr 'A-Z_' 'a-z-' | tr -cd 'a-z0-9-')-remote-support
  d=$(mktemp -d); trap 'rm -f "$win" "$unix" "$win.sha"; rm -rf "$d"' EXIT
  mkdir -p "$d/DEBIAN" "$d/usr/lib/$pkg"
  cp "dist/$1/install-unix.sh" "$d/usr/lib/$pkg/install.sh"
  pver="$ver+$(date -u +%Y%m%d%H%M%S)"
  cat > "$d/DEBIAN/control" <<CTL
Package: $pkg
Version: $pver
Architecture: amd64
Maintainer: $title setup <noreply@localhost>
Depends: curl, systemd, libnotify-bin
Section: net
Priority: optional
Description: $title setup
 Sets up RustDesk remote support so $helper can help with this computer.
 Installing this downloads and configures RustDesk, then shows this
 computer's ID in a notification and in the RustDesk window.
CTL
  cat > "$d/DEBIAN/postinst" <<PI
#!/bin/sh
set -e
[ "\$1" = configure ] || exit 0
# Can't start in the background: fail the install visibly instead of leaving a wrapper that did nothing.
# By hand: sudo RD_PKG=$pkg RD_PKG_VER=$pver bash /usr/lib/$pkg/install.sh
systemd-run --no-block --collect --quiet --unit="$pkg-setup-\$\$" --setenv=RD_GUI=1 --setenv=RD_PKG=$pkg --setenv=RD_PKG_VER=$pver /bin/bash /usr/lib/$pkg/install.sh || {
  echo "Could not start the setup. Run: sudo RD_PKG=$pkg RD_PKG_VER=$pver bash /usr/lib/$pkg/install.sh" >&2; exit 1; }
exit 0
PI
  chmod 755 "$d" "$d/DEBIAN" "$d/usr" "$d/usr/lib" "$d/DEBIAN/postinst"; chmod 644 "$d/DEBIAN/control"
  chmod 700 "$d/usr/lib/$pkg" "$d/usr/lib/$pkg/install.sh"
  dpkg-deb --root-owner-group -Zxz --build "$d" "dist/$1/Install-RustDesk-Linux.deb" >/dev/null
fi
# Embedded-password installers carry a readable password: owner-only on disk.
[ "$access" != embedded ] || chmod 600 "dist/$1/install-unix.sh" "dist/$1/Install-RustDesk-Windows.cmd"
[ "$access" != embedded ] || [ ! -f "dist/$1/Install-RustDesk-Linux.deb" ] || chmod 600 "dist/$1/Install-RustDesk-Linux.deb"
"$tool/guides.sh" "$1"
echo "built dist/$1/ (installer $iver, RustDesk $ver: installers + guide/)"
