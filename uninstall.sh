#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# plasma-vrr-manager uninstaller
#
# Stops and disables the vrr-manager systemd user service, disables the
# vrr-manager KWin script and removes everything install.sh installed.
#
# Idempotent: safe to run even if nothing (or only part) is installed.
#
# Your configuration (~/.config/vrr-manager.env) is kept unless --purge
# is given, since it may contain your own edits.
#
# Usage:
#   curl -fsSL <raw-url>/uninstall.sh | bash        # one-liner
#   wget -qO- <raw-url>/uninstall.sh | bash         # one-liner
#   ./uninstall.sh [--purge]                        # from a local clone
#
# Options:
#   --purge   also remove ~/.config/vrr-manager.env

set -Eeuo pipefail

KWIN_SCRIPT_DIR="${HOME}/.local/share/kwin/scripts/vrr-manager"
LISTENER_BIN="${HOME}/.local/bin/vrr-manager-listener"
CONFIG_FILE="${HOME}/.config/vrr-manager.env"
UNIT_FILE="${HOME}/.config/systemd/user/vrr-manager.service"

function info() { echo "plasma-vrr-manager: $*"; }
function err() { echo "plasma-vrr-manager: $*" >&2; }

case "${1:-}" in
  -h|--help)
    script_path="${BASH_SOURCE[0]:-}"
    if [[ -n "${script_path}" && -f "${script_path}" ]]; then
      sed -n '3,19p' "${script_path}" | sed 's/^# \{0,1\}//'
    else
      echo 'Usage: uninstall.sh [--purge]  (see the header comment or README)'
    fi
    exit 0
    ;;
esac

PURGE=0
for arg in "$@"; do
  case "${arg}" in
    --purge) PURGE=1 ;;
    *)
      err "unknown option: ${arg} (try --help)"
      exit 1
      ;;
  esac
done

# --- Stop and disable the service --------------------------------------------
if systemctl --user daemon-reload 2>/dev/null; then
  if [[ -e "${UNIT_FILE}" ]]; then
    info 'stopping and disabling the vrr-manager service...'
    systemctl --user disable --now vrr-manager.service
  else
    info 'service unit not installed, nothing to disable'
  fi
else
  err 'could not talk to the systemd user manager (no session bus?).'
  err 'once logged into your desktop, run:'
  err '  systemctl --user disable --now vrr-manager.service'
fi

# --- Disable the KWin script --------------------------------------------------
# Unload via org.kde.kwin.Scripting: kwinrc + reconfigure alone does not
# drop an already loaded script. dbus-send is used rather than qdbus
# (qt5-tools) so no extra package is required.
if command -v kwriteconfig6 >/dev/null 2>&1; then
  info 'disabling the vrr-manager KWin script...'
  kwriteconfig6 --file kwinrc --group Plugins --key vrr-managerEnabled false
  if ! dbus-send --session --print-reply --dest=org.kde.KWin /Scripting \
    org.kde.kwin.Scripting.unloadScript string:vrr-manager >/dev/null 2>&1; then
    err 'could not reach KWin over D-Bus; the script stays loaded until your'
    err 'next login (or toggle it off in the KWin Script settings).'
  fi
else
  err 'kwriteconfig6 not found; if the "VRR Manager" KWin script is still'
  err 'enabled, disable it in System Settings -> Window Management ->'
  err 'KWin Scripts.'
fi

# --- Remove installed files ----------------------------------------------------
info 'removing installed files...'
rm -f "${LISTENER_BIN}" "${UNIT_FILE}"
rm -rf "${KWIN_SCRIPT_DIR}"
# Make systemd forget the removed unit (no-op when the bus is unreachable).
systemctl --user daemon-reload 2>/dev/null || true

# --- Configuration --------------------------------------------------------------
if [[ "${PURGE}" -eq 1 ]]; then
  rm -f "${CONFIG_FILE}"
  info 'removed configuration (--purge)'
else
  info "kept configuration: ${CONFIG_FILE} (remove it with --purge or manually)"
fi

info 'uninstall complete.'