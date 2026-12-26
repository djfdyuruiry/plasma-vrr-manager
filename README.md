# plasma-vrr-manager

Automatically toggles VRR (FreeSync / Adaptive-Sync) when watched apps enter
and leave fullscreen on KDE Plasma 6 (Wayland).

Some applications (video players, emulators, older games) flicker or show
artifacts when VRR is active in fullscreen. This project detects fullscreen
transitions for a configurable list of apps and then:

- **on fullscreen enter:** sets the VRR policy of the output hosting the
  window to `never`
- **on fullscreen exit:** restores the VRR policy of every VRR-capable output
  to `automatic`

Changes are applied with `kscreen-doctor`, logged to the systemd journal and
surfaced as desktop notifications.

## How it works

```
KWin script                     listener (systemd user service)
──────────                     ───────────────────────────────
window enters/leaves fullscreen   dbus-monitor filters the D-Bus calls
  → emits D-Bus calls        →   against the watched app list, then
    FullscreenEntered/Exited     runs the configured bash commands
                                 → kscreen-doctor sets the VRR policy
```

1. The **KWin script** ([kwin-script/](kwin-script/)) hooks each window's
   `fullScreenChanged` signal (KWin 6 / Plasma 6) and emits
   `FullscreenEntered` / `FullscreenExited` method calls on the session
   bus. No service needs to own the bus name.
   - An exit event is also emitted if a fullscreen window is closed
     without leaving fullscreen first.
   - Fullscreen state is tracked per app (`resourceClass` + `pid`),
     not per window.
   - Some clients (mpv's Qt front-end mpc-qt) destroy and recreate
     their top-level window on every state change: the fullscreen
     window is removed ~16 ms after `fullScreenChanged` fires, and
     its replacement is born already fullscreen.
   - Window tracking therefore never reported the enter while
     `windowRemoved` reported an exit.
   - Every relevant event arms a 200 ms settle timer for the app;
     when it fires, the state is recomputed from
     `workspace.windowList()` and emitted only on a real change.
   - The listener applies the same rule per app+pid: duplicate
     `entered`/`exited` transitions are logged as `ignoring ...` and
     do not run the commands or notify.
   - `install.sh` reloads the script via
     `org.kde.kwin.Scripting.start()`: toggling the kwinrc key plus
     `reconfigure` does not reload an already loaded script.
2. The **listener** ([vrr-manager-listener.sh](vrr-manager-listener.sh))
   runs as a systemd user service
   ([vrr-manager.service](vrr-manager.service)). It watches the session
   bus with `dbus-monitor`.
   - It matches events against the `APPS` list in
     `~/.config/vrr-manager.env` and runs the configured commands.
   - It resolves `WAYLAND_DISPLAY`/`DISPLAY` from the user manager's
     environment at event time, so it works no matter when the
     service starts (including at boot, before the desktop session
     has finished importing session variables).
3. The default commands use `kscreen-doctor -j` + `jq` to find enabled,
   VRR-capable outputs and apply `vrrpolicy.never` / `vrrpolicy.automatic`.
   Both the commands and the watched app list are plain configuration, so you
   can adapt them to your setup without touching any code.

## Requirements

- KDE Plasma 6 on Wayland (KWin 6)
- `kscreen-doctor` — ships with Plasma (package `libkscreen`)
- Extra packages to install:
  - `jq` — JSON parsing used by the default VRR commands
  - `libnotify` — `notify-send`, for the desktop notifications

`dbus-monitor` (package `dbus`) and `kwriteconfig6` (package `kconfig`, part
of KDE Frameworks) ship with any Plasma desktop.

### Install the extra packages

| Distro          | Command                                        |
| --------------- | ---------------------------------------------- |
| Arch            | `sudo pacman -S --needed jq libnotify`         |
| Debian / Ubuntu | `sudo apt install jq libnotify-bin`            |
| Fedora          | `sudo dnf install jq libnotify`                |
| openSUSE        | `sudo zypper install jq libnotify-tools`       |

## Install

One-liner (downloads the latest `main`):

```bash
curl -fsSL https://raw.githubusercontent.com/djfdyuruiry/plasma-vrr-manager/main/install.sh | bash
```

or with wget:

```bash
wget -qO- https://raw.githubusercontent.com/djfdyuruiry/plasma-vrr-manager/main/install.sh | bash
```

Or from a clone — the installer also runs from a local checkout, needing no
network access:

```bash
git clone https://github.com/djfdyuruiry/plasma-vrr-manager.git
cd plasma-vrr-manager
./install.sh
```

The installer is idempotent: re-run it after pulling updates. It never
overwrites an existing `~/.config/vrr-manager.env`.

### What gets installed

| Path                                          | Purpose                                        |
| --------------------------------------------- | ---------------------------------------------- |
| `~/.local/share/kwin/scripts/vrr-manager/`    | KWin script (auto-enabled via `kwinrc`)        |
| `~/.local/bin/vrr-manager-listener`           | listener script run by the service             |
| `~/.config/vrr-manager.env`                   | configuration (created only if missing)        |
| `~/.config/systemd/user/vrr-manager.service`  | user unit (enabled at boot)                    |

## Configuration

`~/.config/vrr-manager.env` is sourced as bash by the listener:

```bash
# Comma-separated list of app ids to watch, matched against both the window's
# desktop file name and its WM_CLASS / wayland app-id.
APPS=mpv

# Bash commands run on fullscreen enter/exit. Defaults set VRR to 'never' on
# the fullscreen window's output, and restore 'automatic' everywhere on exit.
ENTER_FULLSCREEN_CMD="json=\"\$(kscreen-doctor -j)\" || exit 1; ..."
LEAVE_FULLSCREEN_CMD="json=\"\$(kscreen-doctor -j)\" || exit 1; ..."
```

- **APPS** — entries are matched against the window's desktop file name and
  its WM_CLASS / wayland app-id (e.g. `mpv`, `io.github.mpc_qt.mpc-qt`). The
  listener logs the `app=`/`class=` values it sees, which is the easiest way
  to find the right entry for an app.
- **ENTER_FULLSCREEN_CMD** — additionally receives `VRR_MANAGER_OUTPUT`, the
  connector name of the output hosting the fullscreen window (e.g. `DP-3`),
  or empty when it could not be determined.
- After editing the file, apply with:

  ```bash
  systemctl --user restart vrr-manager.service
  ```

## Verify it works

Follow the journal while you enter/leave fullscreen in a watched app:

```bash
journalctl --user-unit=vrr-manager.service -f
```

Or fire a test event without launching an app (replace `HDMI-A-1` with one of
your outputs from `kscreen-doctor -o`):

```bash
dbus-send --session --dest=org.djfdyuruiry.vrrmanager \
  /org/djfdyuruiry/vrrmanager \
  org.djfdyuruiry.vrrmanager.FullscreenEntered \
  string:"" string:"mpv" string:"mpv" string:"test" string:"1" string:"HDMI-A-1"

dbus-send --session --dest=org.djfdyuruiry.vrrmanager \
  /org/djfdyuruiry/vrrmanager \
  org.djfdyuruiry.vrrmanager.FullscreenExited \
  string:"" string:"mpv" string:"mpv" string:"test" string:"1" string:"HDMI-A-1"
```

(The payload is: desktopFileName, resourceClass, resourceName, caption, pid,
outputName — all strings.)

## Troubleshooting

- **Nothing happens on fullscreen:** check
  `journalctl --user-unit=vrr-manager.service`. The listener logs every
  fullscreen event of watched apps, plus OK/FAIL per command.
- **KWin script not loaded:** confirm *System Settings → Window Management →
  KWin Scripts* shows "VRR Manager" as enabled, or log out and back in after
  installing.
- **VRR policy not changing:** the output must be VRR-capable —
  `kscreen-doctor -o` shows a `Vrr:` line per output; `incapable` outputs are
  skipped by design.
- **Notifications missing:** `notify-send` needs a running notification
  daemon; Plasma provides one out of the box.

## Uninstall

One-liner (downloads the latest `main`):

```bash
curl -fsSL https://raw.githubusercontent.com/djfdyuruiry/plasma-vrr-manager/main/uninstall.sh | bash
```

or with wget:

```bash
wget -qO- https://raw.githubusercontent.com/djfdyuruiry/plasma-vrr-manager/main/uninstall.sh | bash
```

Or from a clone: `./uninstall.sh`.

The script stops and disables the service, unloads the KWin plugin
(`org.kde.kwin.Scripting.unloadScript`, no logout needed) and removes
all installed files.

Your configuration (`~/.config/vrr-manager.env`) is kept in case it
contains your own edits — pass `--purge` to remove it as well. The
script is idempotent, so it is also safe to run after a partial install.

## License

MIT — see [LICENSE](LICENSE).