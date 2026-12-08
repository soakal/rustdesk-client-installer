# RustDesk client installer

Builds double-click installers that set up the [RustDesk](https://github.com/rustdesk/rustdesk) remote-support
client on someone else's computer, already pointed at your server and with your permanent password, plus
plain-language guides with screenshots for the person running them.

- One **profile** per setup (family, a work team, a client). The RustDesk password (and optional Tailscale
  auth key) is encrypted inside the installer and unlocked by a passphrase you tell the person by phone.
- Works with RustDesk's public servers or your own server, with or without [Tailscale](https://tailscale.com).
- Optional **brand**: your name, colours and icon on the installer window and the desktop/app-menu shortcut.
- Windows (single `.cmd`, one UAC click), Linux (deb/rpm), macOS (untested).

## Make a profile

Needs bash, openssl, curl, python3 (+ Pillow for brands). Run in your own terminal, since it asks for secrets:

```bash
./make.sh family
```

It asks for:
1. The server config exported from RustDesk (Settings > Network > ID/Relay server > Export server config).
   Enter keeps the current one, `-` means RustDesk's public servers.
2. RustDesk version (it suggests the newest release; Enter takes it) and Tailscale mode (`login` / `key` / `none`).
3. Brand (a folder in `brand-src/`, or `none`) and who people should contact, e.g. `the IT desk`.
4. Access mode: `password` or `click` (click-to-accept, no secrets at all, nothing to type at install).
5. The RustDesk password, a Tailscale auth key (key mode only), and the unlock passphrase (16+ characters).
   Skipped for `click`.

Output in `dist/family/`:

| File | For |
|---|---|
| `Install-RustDesk-Windows.cmd` | Windows: the one to send. Double-click. |
| `Install-RustDesk-Linux.deb` | Linux (Ubuntu/Mint/Debian family), `click` and `embedded` profiles with `TAILSCALE=none` only: double-click, **Install**, computer password. Its postinst runs `install-unix.sh` in the background; the result shows as a desktop notification and the RustDesk window. Needs `dpkg-deb` at build time. |
| `install-unix.sh` | macOS, Fedora and other Linux: `bash install-unix.sh` |

Linux and Wayland: RustDesk can't reach a Wayland login screen, and each connection to a Wayland desktop needs someone to click Share. With GDM and GNOME's X11 session installed, the Linux installer sets `WaylandEnable=false` in GDM's `custom.conf` (after RustDesk took its settings; takes effect at the next restart, which the installer asks for). Undo: restore `custom.conf.before-rustdesk` (or delete `custom.conf` if `custom.conf.rustdesk-created` exists) and restart. Where GNOME has no X11 (Ubuntu 25.10+, Fedora 41+) it only warns.

| `install-windows.ps1` | Admins/RMM: `powershell -ExecutionPolicy Bypass -File install-windows.ps1` |
| `guide/windows.md`, `guide/linux.md`, `guide/mac.md` | Step-by-step guides to send with it (with the `.deb`, `guide/linux.md` is the double-click guide and `guide/linux-terminal.md` the Terminal one) |

Non-secret lines in a profile can be edited by hand, then `./build.sh family`.
Just the guides (no passwords needed): `./guides.sh family [out-dir]`.

## Profile fields (`profiles/<name>.conf`)

| Field | Meaning |
|---|---|
| `ID_SERVER`, `RELAY_SERVER`, `KEY` | Your server. All 3 blank = RustDesk's public servers. |
| `VERSION` | RustDesk release, e.g. `1.5.0` |
| `TAILSCALE` | `key` (joins with the auth key), `login` (whoever opens the printed link approves the machine), `none` |
| `HELPER` | Who the installer and guides say to contact (default `your support person`) |
| `BRAND` | Folder in `brand-src/` (blank = plain) |
| `ACCESS` | Unset (older profiles): like `password`, and RustDesk's accept mode on the computer is left alone. `password`: connect any time with the profile's password, unlocked by the passphrase at install; sets accept mode to RustDesk's default (password or click). `click`: no password and no passphrase; each connection pops up on the computer and someone clicks **Accept** (sets accept mode to click only and replaces any old password with a random unknown one). `embedded`: password or click, no passphrase; the password is stored **readable** in the installer (see `PASSWORD_ENV`). `click` and `embedded` can't be used with `TAILSCALE=key`. Set `click`/`embedded` by editing the profile. |
| `PASSWORD_ENV` | `ACCESS=embedded` only: name of the environment variable holding the password at build time, e.g. `secret run RD_PW_FAMILY -- ./build.sh family`. The password never goes in the profile. Anyone with the built installer can read it, so send it privately; the built files are made owner-only. After a successful run the Windows `.cmd`, `install-unix.sh` and the Linux `.deb` in the user's Downloads delete themselves (best effort). |
| `UPGRADE` | Blank: install the profile's `VERSION`. `latest`: at install time use the newest RustDesk release if it is newer than `VERSION`, at least 7 days old, and has a SHA-256 published by GitHub for that exact file; otherwise `VERSION` is used. Either way, on every OS an already-installed RustDesk that is as new or newer is left in place and only its settings (and shortcut/menu entry) are updated; an older one is upgraded. |
| `PASSWORD_ENC`, `TS_AUTHKEY_ENC` | Written by `make.sh`. Never edit by hand. |

Examples: `profiles/*.conf.example`.

## Brands (`brand-src/<name>/`)

`brand.conf` (`BRAND_NAME`, `TAGLINE`, `CONSOLE_COLOR` = a Windows console colour name, `ANSI_COLOR` = a
terminal colour code), `icon.png` (square, 256 px or more) and optionally `img/` with screenshots that
replace the plain ones in the guides. See `brand-src/example/`. The RustDesk app itself keeps its own name
and logo; only the installer window and the shortcut are branded.

## Sending an installer

1. **Tailscale: use `key` mode** for anyone but yourself, with a pre-approved, reusable auth key (rebuild when
   it expires). In `login` mode whoever opens the link enrolls the machine, possibly into their own account.
2. Send **one file** via a Google Drive / Dropbox / OneDrive link (mail services refuse `.cmd` and `.sh`),
   plus the guide for their system.
3. **Tell the passphrase by phone or in person**, never in the same message as the file. The file may float
   around for years and can be attacked offline.
4. They send you the ID; connect with the profile's RustDesk password.
5. One password per profile: everyone set up from a profile shares it, so make separate profiles for
   separate groups.

## Security notes

- Secrets: AES-256-CBC, PBKDF2-SHA256 600k iterations (`openssl enc`), passphrase 16+ characters.
- RustDesk downloads are checked against the SHA-256 GitHub publishes for that release (stamped in at build
  time); the Tailscale MSI must carry a valid Tailscale Inc signature. Linux Tailscale uses the official
  `install.sh` (signed package repositories).
- The Windows launcher runs the installer from memory; nothing is left in temp folders.

## Private overlay (keeping your profiles and brands in another repo)

Set `RD_ROOT` to a folder with your own `profiles/`, `brand-src/` (and `dist/` is written there):
`RD_ROOT=~/my-setup ./build.sh family`. A private repo can carry this tool in `tool/` (git subtree) with
two-line `make.sh`/`build.sh` wrappers that set `RD_ROOT`.

## Known limits

- macOS: untested. Install and open the Tailscale app first (its VPN prompt needs a person); the installer
  opens RustDesk and waits for *Install service* to be clicked; then allow Screen Recording + Accessibility.
- The RustDesk password is briefly visible to other processes on the machine while it is being set
  (RustDesk only takes it as a command-line argument).
- Linux: x86_64 only. Someone must be logged in to the desktop when it runs (it can be run over SSH while
  they are): RustDesk keeps its settings per desktop user, and refuses to continue otherwise.

## License

MIT. Downloads RustDesk (AGPL-3.0) and Tailscale from their official releases at install time; nothing
from either project is redistributed or modified. Not affiliated with RustDesk or Tailscale.
