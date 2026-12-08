#!/usr/bin/env bash
# RustDesk (+ Tailscale) installer for Linux and macOS.   Run:  bash <this file>
# It asks for your computer password itself (sudo), then the unlock passphrase (not for ACCESS=click).
# (The Linux .deb build.sh makes runs this from its postinst with RD_GUI=1: no Terminal, so the result goes to
# a desktop notification and RustDesk's window opens to show the ID.)
# Built by build.sh: the profile below is stamped in, secrets are encrypted.
set -euo pipefail
[ "$(id -u)" = 0 ] || exec sudo -p 'Type the password you use to log in to this computer (nothing shows as you type), then press Enter: ' -- bash "$0" "$@"
umask 022   # menu entry/icon must be readable by the desktop user
tmp=$(mktemp -d)
# exit 3 = something the person can fix themselves (message already printed); anything else gets the banner.
# The uid of the person at the screen (Linux): the active, local, graphical session of a real user. Once
# found it is kept (DESK_UID), so a user switch mid-run can't send the result to someone else.
DESK_UID=
desk_user() {
  local s
  [ -z "$DESK_UID" ] || { echo "$DESK_UID"; return 0; }
  for s in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{print $1}'); do
    [ "$(loginctl show-session "$s" -p Class --value 2>/dev/null)" = user ] || continue
    [ "$(loginctl show-session "$s" -p Active --value 2>/dev/null)" = yes ] || continue
    # The .deb runs unattended: only the local screen. From Terminal, a remote desktop (xrdp) session is fine.
    [ -z "${RD_GUI:-}" ] || [ "$(loginctl show-session "$s" -p Remote --value 2>/dev/null)" = no ] || continue
    case $(loginctl show-session "$s" -p Type --value 2>/dev/null) in x11|wayland) ;; *) continue;; esac
    loginctl show-session "$s" -p User --value; return 0
  done
  return 1
}
# RD_GUI (the .deb) has no window to print to: a desktop notification for the logged-in user. Never fatal.
notify() {
  [ -n "${RD_GUI:-}" ] || return 0
  local uid u; uid=$(desk_user) || return 0; u=$(id -nu "$uid" 2>/dev/null) || return 0
  timeout 10 runuser -u "$u" -- env DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
    notify-send -u critical -a "${BRAND_NAME:-RustDesk}" -i "${BRAND:+$BRAND-support}" "${BRAND_NAME:-RustDesk}" "$1" 2>/dev/null || true
}
MSG=
# RD_PKG (the .deb): remove that wrapper package at the end, success or not. App Center can't reinstall an
# installed package, so this keeps "open the file again, click Install" working for a retry. RustDesk stays.
# Only this exact build (RD_PKG_VER): a newer copy installed meanwhile is left alone.
unwrap() {
  [ -n "${RD_PKG:-}" ] && [ -n "${RD_PKG_VER:-}" ] || return 0
  [ "$(dpkg-query -W -f='${Version}' "$RD_PKG" 2>/dev/null)" = "$RD_PKG_VER" ] || return 0
  DEBIAN_FRONTEND=noninteractive timeout 300 apt-get -o DPkg::Lock::Timeout=240 remove -y -qq "$RD_PKG=$RD_PKG_VER" >/dev/null 2>&1 && return 0
  # Still locked (e.g. updates running): try again in the background in 2 minutes, same version check.
  echo "Could not remove $RD_PKG yet; retrying in the background." >&2
  systemd-run --on-active=120 --collect --quiet --setenv=DEBIAN_FRONTEND=noninteractive /bin/sh -c \
    "[ \"\$(dpkg-query -W -f='\${Version}' '$RD_PKG')\" = '$RD_PKG_VER' ] && apt-get -o DPkg::Lock::Timeout=1800 remove -y -qq '$RD_PKG=$RD_PKG_VER'" >/dev/null 2>&1 || true
}
LOCK= OLD_APP=
# Mac upgrade: the previous app stays in OLD_APP until all settings are in; any failure before that puts it back.
restore_app() {
  [ -n "$OLD_APP" ] && [ -d "$OLD_APP" ] || return 0
  rm -rf /Applications/RustDesk.app && mv "$OLD_APP" /Applications/RustDesk.app &&
    echo "(The previous RustDesk version was put back.)" >&2
  launchctl kickstart -k system/com.carriez.RustDesk_service 2>/dev/null || true
}
trap 'rc=$?; rm -rf "$tmp"; [ "$rc" = 0 ] || restore_app; [ -z "$LOCK" ] || rmdir "$LOCK" 2>/dev/null || true; [ "$rc" = 0 ] || { [ "$rc" = 3 ] || { echo; echo "*** SOMETHING WENT WRONG. Take a photo of this window and send it to __HELPER__. ***" >&2; }; notify "Setup did not finish. ${MSG:-Something went wrong.} Tell __HELPER__."; }; unwrap' EXIT
oops() { MSG=$*; echo "$*" >&2; exit 3; }
say() { echo; echo "==> $*"; }
# Run a noisy installer step quietly; show its output only if it fails.
quiet() { "$@" > "$tmp/log" 2>&1 || { cat "$tmp/log" >&2; return 1; }; }

PROFILE=$(cat <<'__END_PROFILE__'
__PROFILE__
__END_PROFILE__
)
get() { printf '%s\n' "$PROFILE" | sed -n "s/^$1=//p" | head -1; }

BRAND=$(get BRAND); BRAND_NAME=$(get BRAND_NAME)
if [ -n "$BRAND_NAME" ]; then
  c=$(get ANSI_COLOR); bar="=================================================================="; tag=$(get TAGLINE)
  printf '\033[%sm%s\033[0m\n  \033[1m%s%s\033[0m\n\033[%sm%s\033[0m\n' "$c" "$bar" "$BRAND_NAME" "${tag:+  -  $tag}" "$c" "$bar"
fi
echo "Installer $(get INSTALLER_VERSION) - RustDesk $(get VERSION)"
echo "This sets up RustDesk so __HELPER__ can help you with this computer. It takes a few minutes."
ACCESS=$(get ACCESS); TS_MODE=$(get TAILSCALE); TSKEY=
# ACCESS: password (passphrase-locked, also the default when unset), click (no password; each connection is
# accepted by a click here), embedded (password stored in this file; no passphrase).
if [ "$ACCESS" = click ]; then
  # No secrets in this installer. A random password nobody knows (also replacing any older known one);
  # it only lets us confirm the service took the settings. Connections must be accepted by a click.
  PW=$(head -c 24 /dev/urandom | base64 | tr '+/=' xxx)
  APPROVE=click
elif [ "$ACCESS" = embedded ]; then
  PW=$(get PASSWORD_B64 | base64 -d)
  APPROVE=
else
  say "First, the unlock passphrase"
  # RD_UNLOCK in the environment skips the prompt (unattended/RMM use, run as root: sudo drops it).
  [ -n "${RD_UNLOCK:-}" ] || { read -rsp "Type the passphrase __HELPER__ gave you (nothing shows as you type), then press Enter: " RD_UNLOCK </dev/tty; echo; }
  export RD_UNLOCK
  unlock() {
    local t; t=$(printf '%s' "$1" | openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 -a -A -pass env:RD_UNLOCK 2>/dev/null) &&
      [ "${t#ok:}" != "$t" ] && printf '%s' "${t#ok:}"
  }
  bad_pass="That passphrase didn't work. Run this again and type it carefully - capital letters matter."
  PW=$(unlock "$(get PASSWORD_ENC)") || oops "$bad_pass"
  [ "$TS_MODE" != key ] || TSKEY=$(unlock "$(get TS_AUTHKEY_ENC)") || oops "$bad_pass"
  unset RD_UNLOCK   # decrypted everything we need; don't hand the passphrase to apt, curl|sh, etc.
  APPROVE=
fi
VER=$(get VERSION)
OS=$(uname -s)
# Only x86_64 packages are stamped in; refuse before changing anything.
[ "$OS" = Darwin ] || [ "$(uname -m)" = x86_64 ] || oops "This installer only supports Intel/AMD Linux computers. Tell __HELPER__."

# --- Tailscale ---
if [ "$TS_MODE" != none ]; then
  say "Setting up the secure connection (Tailscale)"
  ts=tailscale
  if [ "$OS" = Darwin ]; then
    ts=/Applications/Tailscale.app/Contents/MacOS/Tailscale
    # The Mac app needs its VPN/system-extension prompts clicked by a person, so no silent install.
    [ -x "$ts" ] || oops "Please install the Tailscale app first: open the App Store, search for Tailscale, click Get, open it once and click Allow. Then run this again."
  elif ! command -v tailscale >/dev/null; then
    quiet sh -c 'curl -fsSL https://tailscale.com/install.sh | sh'
  fi
  if ! "$ts" status >/dev/null 2>&1; then
    if [ "$TS_MODE" = key ]; then
      printf '%s' "$TSKEY" > "$tmp/k"; chmod 600 "$tmp/k"
      quiet "$ts" up --auth-key="file:$tmp/k"; rm -f "$tmp/k"
    else
      echo "A web link will appear below. Send it to __HELPER__ (a photo of this window is fine) and wait here."
      echo "This continues by itself once __HELPER__ opens the link."
      "$ts" up
    fi
  fi
fi

# Wayland: RustDesk can't show the login screen, and every connection needs someone here to click "Share".
# With GDM and GNOME's own X11 session installed (Ubuntu 24.04, Debian 12, Fedora <= 40...), turn Wayland off
# at the login screen: after the next restart it works with nobody at the computer. GNOME without X11
# (Ubuntu 25.10+, Fedora 41+) can't: say so. Other login managers (LightDM on Mint: X11 already) are left
# alone. Runs only after RustDesk took every setting. Undo: put back custom.conf.before-rustdesk (or delete
# custom.conf if there was none: custom.conf.rustdesk-created marks that) and restart.
WAYLAND_NOTE=
wl_off() {   # stdin: GDM custom.conf; stdout: same with WaylandEnable=false in [daemon]
  awk 'function put() { if (!done) { print "WaylandEnable=false"; done = 1 } }
    /^[[:space:]]*\[/ { if (sec) put(); sec = ($0 ~ /^[[:space:]]*\[daemon\][[:space:]]*$/) }
    sec && /^[#;[:space:]]*WaylandEnable[[:space:]]*=/ { put(); next }
    { print }
    END { if (sec) put(); if (!done) { print "[daemon]"; print "WaylandEnable=false" } }'
}
wl_effective() {   # stdin: custom.conf; prints the last WaylandEnable value in [daemon] (blank = default: on)
  awk '/^[[:space:]]*\[/ { sec = ($0 ~ /^[[:space:]]*\[daemon\][[:space:]]*$/) }
    sec && /^[[:space:]]*WaylandEnable[[:space:]]*=/ { v = $0; sub(/^[^=]*=[[:space:]]*/, "", v); sub(/[[:space:]]*$/, "", v) }
    END { print v }'   # GDM only takes lowercase true/false
}
wayland_now() {   # is any graphical session running Wayland right now?
  local s
  for s in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{print $1}'); do
    loginctl show-session "$s" -p Type --value 2>/dev/null
  done | grep -qx wayland
}
wayland_fix() {
  local conf= d new gx= bin
  # Config folder of the GDM that actually runs: Debian/Ubuntu's gdm3 -> /etc/gdm3, Fedora's gdm -> /etc/gdm.
  bin=$(systemctl show -p ExecStart --value display-manager 2>/dev/null | sed -n 's/.*path=\([^ ;]*\).*/\1/p' || true)
  case ${bin##*/} in gdm3) conf=/etc/gdm3/custom.conf ;; gdm) conf=/etc/gdm/custom.conf ;; esac
  if [ -z "$conf" ] || [ ! -d "${conf%/*}" ]; then
    ! wayland_now || WAYLAND_NOTE="This computer uses Wayland: when __HELPER__ connects, someone here may need to click Share."
    return 0
  fi
  # This GDM must still be able to start X11 (gdm-x-session; GDM 49+ dropped it), with GNOME's own X session
  # and an X server installed - not just any X session file (e.g. XFCE next to an X-less GNOME).
  for d in ubuntu-xorg ubuntu gnome-xorg gnome; do
    [ -f "/usr/share/xsessions/$d.desktop" ] && grep -q 'gnome-session' "/usr/share/xsessions/$d.desktop" && gx=1
  done
  if [ -z "$gx" ] || ! { [ -x /usr/libexec/gdm-x-session ] || [ -x /usr/lib/gdm3/gdm-x-session ] || [ -x /usr/lib/gdm/gdm-x-session ]; } ||
     ! { [ -x /usr/lib/xorg/Xorg ] || [ -x /usr/libexec/Xorg ] || [ -x /usr/bin/Xorg ]; }; then
    WAYLAND_NOTE="This computer can only use Wayland: when __HELPER__ connects, someone here must click Share."
    return 0
  fi
  local fail="Could not switch the login screen to X11, so someone here may need to click Share when __HELPER__ connects."
  # One installer at a time from here (shared staging/backup names); released when the function returns.
  # /run is root-only (unlike /run/lock), so nobody else can pre-create or redirect the lock file.
  exec 9>/run/rustdesk-gdm.lock && flock -w 120 9 || { exec 9>&-; WAYLAND_NOTE=$fail; echo "($fail)"; return 0; }
  if [ -e "$conf" ] && ! cat "$conf" > "$tmp/gdm.orig"; then
    exec 9>&-; WAYLAND_NOTE=$fail; echo "($fail)"; return 0
  fi
  [ -e "$conf" ] || : > "$tmp/gdm.orig"
  if [ "$(wl_effective < "$tmp/gdm.orig")" != false ]; then
    new="$conf.rustdesk-new"
    # Keep the first original across retries, published only once completely copied; then stage the new file
    # beside the live one (same metadata) and rename it in, so the live file is never partial.
    if { [ ! -e "$conf" ] || [ -e "$conf.before-rustdesk" ] ||
         { cp -p "$conf" "$conf.before-rustdesk.part" && mv -f "$conf.before-rustdesk.part" "$conf.before-rustdesk"; }; } &&
       { [ -e "$conf" ] || [ -e "$conf.rustdesk-created" ] || : > "$conf.rustdesk-created"; } &&
       { [ ! -e "$conf" ] || cp -p "$conf" "$new"; } &&
       wl_off < "$tmp/gdm.orig" > "$tmp/gdm.conf" && cat "$tmp/gdm.conf" > "$new" &&
       chmod 644 "$new" && mv -f "$new" "$conf"; then :
    else
      rm -f "$new" "$conf.before-rustdesk.part"
      exec 9>&-; WAYLAND_NOTE=$fail; echo "($fail)"; return 0
    fi
  fi
  exec 9>&-
  # Set now or earlier: a restart is still due while someone is on Wayland.
  if wayland_now; then
    if [ "$ACCESS" = click ]; then WAYLAND_NOTE="Restart this computer once, so remote help works properly."
    else WAYLAND_NOTE="Restart this computer once, so remote help works even when nobody is at it."; fi
  fi
}

# --- RustDesk ---
# Which package this computer needs, and the stamped (build-time) SHA-256 for it.
if [ "$OS" = Darwin ]; then
  arch=$([ "$(uname -m)" = arm64 ] && echo aarch64 || echo x86_64)
  suffix="$arch.dmg"; shakey=$([ "$arch" = aarch64 ] && echo SHA_DMG_ARM64 || echo SHA_DMG_X64); pm=mac
elif command -v apt-get >/dev/null; then
  suffix="x86_64.deb"; shakey=SHA_DEB; pm=apt
elif command -v dnf >/dev/null; then
  suffix="0.x86_64.rpm"; shakey=SHA_RPM; pm=dnf
else
  oops "This kind of Linux isn't supported (needs apt or dnf). Tell __HELPER__."
fi
WANT=$(get "$shakey")
# ver_ge A B: is version A >= version B (numbers separated by dots; works in macOS's old bash too)?
ver_ge() {
  local IFS=. i; local -a a b; a=($1); b=($2)
  for i in 0 1 2 3; do
    [ "${a[i]:-0}" -gt "${b[i]:-0}" ] && return 0
    [ "${a[i]:-0}" -lt "${b[i]:-0}" ] && return 1
  done
  return 0
}
isver() { [[ "$1" =~ ^[0-9]+(\.[0-9]+){1,3}$ ]]; }
# UPGRADE=latest: the newest RustDesk release if it is newer than VERSION, out for at least 7 days, and has a
# SHA-256 published for exactly this file. Any problem quietly keeps the stamped VERSION and its hash.
if [ "$(get UPGRADE)" = latest ]; then
  if curl -fsSL --max-time 20 -H 'User-Agent: rustdesk-client-installer' -o "$tmp/rel.json" \
       https://api.github.com/repos/rustdesk/rustdesk/releases/latest 2>/dev/null; then
    if [ "$OS" = Darwin ]; then
      # macOS has no python3 by default; its JavaScript for Automation can read JSON.
      cat > "$tmp/pick.js" <<'JXA'
ObjC.import('Foundation');
function run(argv) {
  var r = JSON.parse($.NSString.stringWithContentsOfFileEncodingError(argv[0], $.NSUTF8StringEncoding, null).js);
  var tag = String(r.tag_name), name = 'rustdesk-' + tag + '-' + argv[1];
  var a = (r.assets || []).filter(function (x) { return x.name === name; });
  var old = (Date.now() - Date.parse(r.published_at)) >= 7 * 86400000;
  return (a.length === 1 && old && /^sha256:[0-9a-f]{64}$/.test(a[0].digest || '')) ? tag + ' ' + a[0].digest.slice(7) : '';
}
JXA
      pick=$(osascript -l JavaScript "$tmp/pick.js" "$tmp/rel.json" "$suffix" 2>/dev/null || true)
    else
      pick=$(python3 - "$tmp/rel.json" "$suffix" 2>/dev/null <<'PY' || true
import sys, json, re, datetime
r = json.load(open(sys.argv[1])); tag = str(r.get("tag_name", "")); name = f"rustdesk-{tag}-{sys.argv[2]}"
a = [x for x in r.get("assets", []) if x.get("name") == name]
pub = datetime.datetime.fromisoformat(r["published_at"].replace("Z", "+00:00"))
old = datetime.datetime.now(datetime.timezone.utc) - pub >= datetime.timedelta(days=7)
d = (a[0].get("digest") or "") if len(a) == 1 else ""
if old and re.fullmatch(r"sha256:[0-9a-f]{64}", d): print(tag, d[7:])
PY
)
    fi
    t=${pick%% *}; h=${pick#* }
    if [ -n "$pick" ] && isver "$t" && [[ "$h" =~ ^[0-9a-f]{64}$ ]] && ! ver_ge "$VER" "$t"; then VER=$t; WANT=$h; fi
  fi
fi
# What is installed now (blank = nothing).
if [ "$pm" = mac ]; then
  # One setup at a time (a stale lock from a killed run expires after 30 minutes).
  LOCK=/Applications/.RustDesk.setup.lock
  find "$LOCK" -maxdepth 0 -mmin +30 -exec rmdir {} \; 2>/dev/null || true
  mkdir "$LOCK" 2>/dev/null || { LOCK=; oops "Another RustDesk setup is running. Wait a few minutes, then run this again."; }
  # An earlier run interrupted mid-swap: put its saved copy back first.
  if [ ! -e /Applications/RustDesk.app ]; then
    for o in /Applications/.RustDesk.old.*.app; do [ -d "$o" ] && mv "$o" /Applications/RustDesk.app && break; done
  fi
fi
case $pm in
  mac) HAVE=$( [ -d /Applications/RustDesk.app ] && /usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' /Applications/RustDesk.app/Contents/Info.plist 2>/dev/null || true) ;;
  apt) HAVE=$(dpkg-query -W -f='${Status} ${Version}' rustdesk 2>/dev/null | awk '$3 == "installed" {print $4}' || true) ;;
  dnf) HAVE=$(rpm -q --qf '%{VERSION}' rustdesk 2>/dev/null) || HAVE= ;;   # not installed: message on stdout, exit 1
esac
HAVE=${HAVE%%[-+~]*}   # drop packaging suffixes like 1.5.4-1
[ -z "$HAVE" ] || isver "$HAVE" || oops "Could not tell which RustDesk version is installed ($HAVE). Tell __HELPER__."
if [ -n "$HAVE" ] && ver_ge "$HAVE" "$VER"; then
  say "RustDesk $HAVE is already installed and up to date - only updating its settings."
else
  if [ -n "$HAVE" ]; then say "Updating RustDesk $HAVE to $VER (about a minute)"; else say "Downloading and installing RustDesk (about a minute)"; fi
  # Refuse a download whose SHA-256 differs from the one GitHub published for this release.
  pkg="$tmp/rd.${suffix##*.}"
  curl -fsSL -o "$pkg" "https://github.com/rustdesk/rustdesk/releases/download/$VER/rustdesk-$VER-$suffix"
  got=$( { sha256sum "$pkg" 2>/dev/null || shasum -a 256 "$pkg"; } | cut -d' ' -f1)
  [ -n "$WANT" ] && [ "$got" = "$WANT" ] || { echo "The RustDesk download did not pass its safety check. Try again later." >&2; exit 1; }
  case $pm in
    mac)
      mnt=$(hdiutil attach "$pkg" -nobrowse | awk -F'\t' '/\/Volumes/{print $NF}')
      [ -d "$mnt/RustDesk.app" ] || { hdiutil detach "$mnt" -quiet || true; echo "The RustDesk download looks wrong." >&2; exit 1; }
      # Stage next to the old app first, so a failed copy never leaves the Mac without RustDesk; keep the old one
      # aside until the new one is in place, and put it back if the swap fails.
      new="/Applications/.RustDesk.new.$$.app" old="/Applications/.RustDesk.old.$$.app"
      rm -rf "$new" "$old"
      cp -R "$mnt/RustDesk.app" "$new" || { rm -rf "$new"; hdiutil detach "$mnt" -quiet || true; echo "Could not copy RustDesk." >&2; exit 1; }
      hdiutil detach "$mnt" -quiet || true
      [ -x "$new/Contents/MacOS/RustDesk" ] || { rm -rf "$new"; echo "The RustDesk download looks wrong." >&2; exit 1; }
      pkill -x RustDesk 2>/dev/null || true
      if [ -e /Applications/RustDesk.app ]; then mv /Applications/RustDesk.app "$old" || { rm -rf "$new"; echo "Could not replace RustDesk (is it still open?)." >&2; exit 1; }; fi
      # The name is free now (we hold the lock), so mv renames rather than moving into an existing folder.
      if [ -e /Applications/RustDesk.app ] || ! mv "$new" /Applications/RustDesk.app ||
         [ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' /Applications/RustDesk.app/Contents/Info.plist 2>/dev/null)" != "$VER" ]; then
        rm -rf "$new"
        if [ -e "$old" ]; then
          rm -rf /Applications/RustDesk.app; mv "$old" /Applications/RustDesk.app
          echo "Could not replace RustDesk; the old version is back in place." >&2
        else
          rm -rf /Applications/RustDesk.app; echo "Could not install RustDesk (the copied app looks wrong)." >&2
        fi
        exit 1
      fi
      OLD_APP=$old   # deleted only after every setting is in (below); restored on any failure before that
      # Restart the background service (if installed) so it runs the new copy.
      launchctl kickstart -k system/com.carriez.RustDesk_service 2>/dev/null || true ;;
    apt)
      chmod 711 "$tmp"   # apt's sandbox user must be able to reach the package
      # Wait for another package install (e.g. the .deb that started this setup) instead of failing on the lock.
      DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a quiet apt-get -o DPkg::Lock::Timeout=600 install -y "$pkg" ;;
    dnf) quiet dnf install -y "$pkg" ;;
  esac
fi
[ "$OS" = Darwin ] && rd=/Applications/RustDesk.app/Contents/MacOS/RustDesk || rd=rustdesk
[ "$OS" = Darwin ] || quiet systemctl enable --now rustdesk
# Mac: --install-service does nothing there; only the button in the app installs the service settings need.
svc=/Library/LaunchDaemons/com.carriez.RustDesk_service.plist
if [ "$OS" = Darwin ] && [ ! -f "$svc" ]; then
  say "One click needed: RustDesk is opening. Click 'Install service' in its window (type your computer password if asked)."
  sudo -u "${SUDO_USER:-root}" open -a /Applications/RustDesk.app || true
  for _ in $(seq 150); do [ -f "$svc" ] && break; sleep 2; done
  [ -f "$svc" ] || oops "'Install service' wasn't clicked in RustDesk. Run this again."
fi

# Linux keeps RustDesk's settings per logged-in desktop user. With nobody logged in they are accepted
# (Done!) but lost at the next login, so wait for the desktop user's RustDesk to be running.
# A login screen (gdm/sddm/lightdm) can run one too, so it must belong to a real desktop session's user.
desktop_rd() {
  local u; u=$(desk_user) || return 1
  ps -C rustdesk -o uid=,args= | awk -v u="$u" '$1 == u && /--server/' | grep -q . && DESK_UID=$u
}
if [ "$OS" = Linux ]; then
  for _ in $(seq 15); do desktop_rd && break; sleep 2; done
  desktop_rd || oops "Log in to this computer's desktop first (someone must be signed in on the screen), then run this again."
fi

say "Applying settings"
# An embedded password may be weak, so it goes in only after every setting below is confirmed: until then a
# random unknown one stands in, and a failure part-way never leaves it active on old (e.g. public) servers.
PROBE=$PW
[ "$ACCESS" != embedded ] || PROBE=$(head -c 24 /dev/urandom | base64 | tr '+/=' xxx)
# RustDesk exits 0 even when a setting fails. Only "Done!" proves the password reached the running service,
# so retry while it starts, and do it first so the options below also go to the service, not a stray file.
for _ in $(seq 15); do
  out=$("$rd" --password "$PROBE" 2>&1 || true)
  case $out in *Done!*) break;; esac
  sleep 2
done
case $out in *Done!*) ;; *)
  echo "$out" >&2
  [ "$OS" = Darwin ] || echo "RustDesk didn't take its settings. Run this from the desktop (not over SSH) while logged in." >&2
  exit 1;; esac
# Blank = clear, so switching to a profile with public servers or no key drops the old values. Silent = success.
# Read each one back too: RustDesk can drop a write without saying so.
# approve-mode first: click = only a click on this computer lets anyone in; blank = RustDesk's default
# (password or click). Profiles without ACCESS leave whatever this computer already has.
opts="custom-rendezvous-server:ID_SERVER relay-server:RELAY_SERVER key:KEY"
[ -z "$ACCESS" ] || opts="approve-mode: $opts"
# verification-method blank = both one-time and permanent passwords work.
[ -z "$ACCESS" ] || [ "$ACCESS" = click ] || opts="verification-method: $opts"
for opt in $opts; do
  k=${opt%%:*}; case $k in approve-mode) v=$APPROVE;; verification-method) v=;; *) v=$(get "${opt#*:}");; esac
  # stdout only: its messages are println, stderr may carry GTK/loader noise
  out=$("$rd" --option "$k" "$v" 2>/dev/null) && [ -z "$out" ] || { echo "${out:-RustDesk did not take setting $k}" >&2; exit 1; }
  # Read it back too: RustDesk can drop a write without saying so, and can lag a moment after a change.
  for _ in 1 2 3 4 5; do got=$("$rd" --option "$k" 2>/dev/null) && [ "$got" = "$v" ] && break; sleep 1; done
  [ "$got" = "$v" ] || { echo "RustDesk did not keep setting $k" >&2; exit 1; }
done
# Ask the service once more (this also sets the real password): if it stopped answering mid-way, the
# options above went to a local file instead.
case $("$rd" --password "$PW" 2>&1 || true) in *Done!*) ;; *) echo "RustDesk stopped answering while taking its settings." >&2; exit 1;; esac
# Mac upgrade: the new version took every setting, so the old copy can go.
[ -z "$OLD_APP" ] || { rm -rf "$OLD_APP"; OLD_APP=; }
[ "$OS" != Linux ] || wayland_fix
# The server can reject a reused ID (e.g. a reimaged PC) and RustDesk then picks a new one.
# Linux registers once someone is logged in to a desktop, so the ID may still change after that.
sleep 20
ID=$("$rd" --get-id 2>/dev/null || true)
# Linux: an app-menu entry with the brand's name and icon (RustDesk's own entry stays). Never fatal.
if [ "$OS" = Linux ] && [ -n "$BRAND_NAME" ]; then
  { get ICON_PNG_B64 | base64 -d > "/usr/share/icons/hicolor/256x256/apps/$BRAND-support.png" &&
    printf '[Desktop Entry]\nType=Application\nName=%s\nExec=rustdesk\nIcon=%s-support\nCategories=Network;RemoteAccess;\n' \
      "$BRAND_NAME" "$BRAND" > "/usr/share/applications/$BRAND-support.desktop" &&
    { gtk-update-icon-cache -q /usr/share/icons/hicolor 2>/dev/null || true; }
  } || echo "(Could not add the $BRAND_NAME menu entry. RustDesk still works.)"
fi
echo
printf '\033[32m%s\n  ALL DONE. Tell __HELPER__ this number:  %s\n%s\033[0m\n' "==================================================================" \
  "${ID:-(open RustDesk and read the number under 'Your ID')}" "=================================================================="
[ "$OS" != Darwin ] || echo "One more thing on a Mac: in RustDesk, click Allow/Open System Settings on the Screen Recording and Accessibility pop-ups."
[ "$ACCESS" != click ] || echo "When __HELPER__ connects, a RustDesk box pops up here: click Accept to let them in."
# Embedded: this file holds the password, so it removes itself after success, like the Windows one. With RD_GUI
# also the downloaded .deb: only the exact name build.sh gives it, and as that user (never root's rights in
# their home; rm on a symlink removes only the link).
if [ "$ACCESS" = embedded ]; then
  # (.deb: its own version-checked removal deletes the packaged copy; a newer build may share this path.)
  [ -n "${RD_PKG:-}" ] || [ ! -f "$0" ] || rm -f -- "$0"
  if [ -n "${RD_GUI:-}" ] && uid=$(desk_user) && u=$(id -nu "$uid") && h=$(getent passwd "$uid" | cut -d: -f6); then
    timeout 10 runuser -u "$u" -- rm -f -- "$h/Downloads/Install-RustDesk-Linux.deb" 2>/dev/null || true
  fi
  [ -n "${RD_PKG:-}" ] || echo "(This setup file deleted itself. You do not need it again.)"
fi
[ -z "$WAYLAND_NOTE" ] || printf '\033[33m%s\033[0m\n' "$WAYLAND_NOTE"
echo "You can close this window now."
if [ -n "${RD_GUI:-}" ]; then
  notify "Ready. Tell __HELPER__ this number: ${ID:-(open RustDesk and read Your ID)}.${WAYLAND_NOTE:+ $WAYLAND_NOTE}"
  # Open RustDesk on the desktop so the ID is on screen too (the user's own systemd has their display).
  { uid=$(desk_user) && u=$(id -nu "$uid") &&
    timeout 15 systemd-run --user --machine="$u@.host" --collect --quiet rustdesk; } >/dev/null 2>&1 || true
fi
