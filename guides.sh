#!/usr/bin/env bash
# guides.sh <profile> [out-dir]: render the Windows, Linux and Mac guides for a profile, with its support
# contact (HELPER) and brand name filled in and the brand's screenshots (brand-src/<brand>/img/) laid over
# the plain ones (guides/img/). Needs no passwords. Default output: dist/<profile>/guide/ (build.sh runs this).
set -euo pipefail
tool=$(cd "$(dirname "$0")" && pwd)
export RD_ROOT=${RD_ROOT:-$tool}
cd "$RD_ROOT"
[[ "${1:-}" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "usage: guides.sh <profile> [out-dir]" >&2; exit 1; }
conf="profiles/$1.conf"
[ -f "$conf" ] || { echo "no $conf" >&2; exit 1; }
val() { sed -n "s/^$1=//p" "$2" | head -1; }
helper=$(val HELPER "$conf"); helper=${helper:-your support person}
access=$(val ACCESS "$conf"); access=${access:-password}
brand=$(val BRAND "$conf"); title=RustDesk
[ -z "$brand" ] || title=$(val BRAND_NAME "brand-src/$brand/brand.conf")
g=${2:-dist/$1/guide}; mkdir -p "$g/img"
# Click/embedded profiles also get a Linux .deb (build.sh), so their Linux guide is the double-click one.
lin=linux; { [ "$access" != click ] && [ "$access" != embedded ]; } || [ "$(val TAILSCALE "$conf")" != none ] || lin=linux-deb
# With the .deb, linux.md is the double-click guide and linux-terminal.md the Terminal one (Fedora etc.).
for os in windows linux mac linux-terminal; do
  src=$os out=$os
  case $os in linux) src=$lin ;; linux-terminal) [ "$lin" = linux-deb ] || continue; src=linux ;; esac
  python3 - "$tool/guides/$src.md" "$helper" "$title" "$access" > "$g/$out.md" <<'PY'
import re, sys
text, helper, title, access = open(sys.argv[1]).read(), sys.argv[2], sys.argv[3], sys.argv[4]
# <!--pass--> blocks are only for passphrase (password) profiles, <!--click--> blocks only for ACCESS=click.
# (ACCESS=embedded has no passphrase either, but no click step.)
drops = {"click": ["pass"], "embedded": ["pass", "click"]}.get(access, ["click"])
for tag in ("pass", "click"):
    text = re.sub(rf"<!--{tag}-->\n.*?<!--/{tag}-->\n?", "", text, flags=re.S) if tag in drops else re.sub(rf"<!--/?{tag}-->\n", "", text)
text = re.sub(r"\n{3,}", "\n\n", text).rstrip("\n") + "\n"   # a dropped block leaves an extra blank line
# Renumber the steps left, and every "Step N" that points at one, so a dropped step leaves no gap.
new = {old: str(i) for i, old in enumerate(re.findall(r"\*\*Step (\d+)\.", text), 1)}
text = re.sub(r"\bStep (\d+)\b", lambda m: "Step " + new.get(m.group(1), m.group(1)), text)
if helper != "your support person":
    text = re.sub(r"[Yy]our(\s+)support(\s+)person", lambda m: helper if m.group(0)[0] == "y" else helper[0].upper() + helper[1:], text)
if title != "RustDesk":
    text = text.replace("remote help", title, 1)
sys.stdout.write(text)
PY
done
cp "$tool"/guides/img/*.png "$g/img/"
[ -z "$brand" ] || [ ! -d "brand-src/$brand/img" ] || cp "brand-src/$brand"/img/*.png "$g/img/"
echo "guides: $g/"
