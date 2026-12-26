#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# plasma-vrr-manager installer
#
# Installs the vrr-manager KWin script, the vrr-manager-listener systemd user
# service and its default configuration, then enables and starts everything.
#
# Idempotent: safe to re-run after pulling updates. An existing
# ~/.config/vrr-manager.env is never overwritten.
#
# Usage:
#   curl -fsSL <raw-url>/install.sh | bash     # one-liner, downloads files
#   wget -qO- <raw-url>/install.sh | bash      # one-liner, downloads files
#   ./install.sh                               # from a local clone (no network)
#
# Environment:
#   PLASMA_VRR_MANAGER_RAW_BASE  override the download base URL, e.g. to pin a
#                                branch or point at a fork:
#                                https://raw.githubusercontent.com/you/repo/BRANCH

set -Eeuo pipefail

RAW_BASE="${PLASMA_VRR_MANAGER_RAW_BASE:-https://raw.githubusercontent.com/djfdyuruiry/plasma-vrr-manager/main}"

# Repo files needed at install time, as paths relative to the repo root.
FILES=(
  'vrr-manager-listener.sh'
  'vrr-manager.service'
  'vrr-manager.env'
  'kwin-script/metadata.json'
  'kwin-script/contents/code/main.js'
)

KWIN_SCRIPT_DIR="${HOME}/.local/share/kwin/scripts/vrr-manager"
LISTENER_BIN="${HOME}/.local/bin/vrr-manager-listener"
CONFIG_FILE="${HOME}/.config/vrr-manager.env"
UNIT_FILE="${HOME}/.config/systemd/user/vrr-manager.service"

function info() { echo "plasma-vrr-manager: $*"; }
function err() { echo "plasma-vrr-manager: $*" >&2; }

if [[ "${1:-}" == '--help' || "${1:-}" == '-h' ]]; then
  script_path="${BASH_SOURCE[0]:-}"
  if [[ -n "${script_path}" && -f "${script_path}" ]]; then
    sed -n '3,20p' "${script_path}" | sed 's/^# \{0,1\}//'
  else
    echo 'Usage: install.sh  (installs plasma-vrr-manager; see the header'
    echo 'comment or the README for the environment variables it honours)'
  fi
  exit 0
fi

# --- Locate sources ---------------------------------------------------------
# Local clone wins when the repo files sit next to this script; otherwise
# download them from the raw repo URL into a temp dir.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-}")" >/dev/null 2>&1 && pwd)" || REPO_ROOT=''
SRC_DIR=''

if [[ -n "${REPO_ROOT}" && -f "${REPO_ROOT}/vrr-manager-listener.sh" \
  && -f "${REPO_ROOT}/kwin-script/contents/code/main.js" ]]; then
  SRC_DIR="${REPO_ROOT}"
  info "installing from local checkout: ${SRC_DIR}"
else
  SRC_DIR="$(mktemp -d)"
  trap 'rm -rf "${SRC_DIR}"' EXIT
  info "installing from ${RAW_BASE}"
  for rel in "${FILES[@]}"; do
    mkdir -p "${SRC_DIR}/$(dirname "${rel}")"
    url="${RAW_BASE}/${rel}"
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL "${url}" -o "${SRC_DIR}/${rel}"
    elif command -v wget >/dev/null 2>&1; then
      wget -q "${url}" -O "${SRC_DIR}/${rel}"
    else
      err 'curl or wget is required to download the install files'
      exit 1
    fi
    [[ -s "${SRC_DIR}/${rel}" ]] || { err "downloaded file is empty: ${url}"; exit 1; }
  done
fi

# --- Preflight --------------------------------------------------------------
missing=()
for cmd in kscreen-doctor jq dbus-monitor notify-send kwriteconfig6; do
  command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
done
if [[ "${#missing[@]}" -gt 0 ]]; then
  err "missing required commands: ${missing[*]}"
  err 'install them first (see the README): jq, libnotify are the extras;'
  err 'kscreen-doctor, dbus-monitor and kwriteconfig6 ship with KDE Plasma.'
  exit 1
fi

if [[ "${XDG_CURRENT_DESKTOP:-}" != *KDE* ]]; then
  err 'warning: XDG_CURRENT_DESKTOP does not mention KDE;'
  err 'this tool targets KDE Plasma 6 on Wayland.'
fi

# --- Install files ----------------------------------------------------------
info 'installing KWin script...'
install -Dm644 "${SRC_DIR}/kwin-script/metadata.json" "${KWIN_SCRIPT_DIR}/metadata.json"
install -Dm644 "${SRC_DIR}/kwin-script/contents/code/main.js" \
  "${KWIN_SCRIPT_DIR}/contents/code/main.js"

info 'installing listener...'
install -Dm755 "${SRC_DIR}/vrr-manager-listener.sh" "${LISTENER_BIN}"

info 'installing systemd user unit...'
install -Dm644 "${SRC_DIR}/vrr-manager.service" "${UNIT_FILE}"

if [[ -e "${CONFIG_FILE}" ]]; then
  info "keeping existing configuration: ${CONFIG_FILE}"
else
  install -Dm600 "${SRC_DIR}/vrr-manager.env" "${CONFIG_FILE}"
  info "wrote default configuration: ${CONFIG_FILE}"
fi

# --- Enable the KWin script -------------------------------------------------
# KWin only (re)loads installed script code via
# org.kde.kwin.Scripting.start() (which re-reads kwinrc and restarts
# every installed script).
#
# Toggling the kwinrc key plus org.kde.KWin.reconfigure does NOT reload
# an already loaded script, so an install that only did that silently
# kept running the old main.js until the next login. Unload any stale
# instance first, then start.
#
# dbus-send is used instead of qdbus so no extra package is required.
function reload_kwin_scripts() {
  dbus-send --session --dest=org.kde.KWin /Scripting \
    org.kde.kwin.Scripting.unloadScript string:vrr-manager \
    >/dev/null 2>&1 || true
  # unloadScript is asynchronous (deleteLater): starting before the old
  # instance is gone can leave the old code running. Wait until it reports
  # unloaded (best effort after ~10 s).
  local tries=10 loaded
  while [[ "${tries}" -gt 0 ]]; do
    loaded="$(dbus-send --session --print-reply --dest=org.kde.KWin \
      /Scripting org.kde.kwin.Scripting.isScriptLoaded string:vrr-manager \
      2>/dev/null || true)"
    case "${loaded}" in
      *'boolean true'*) sleep 1; tries=$((tries - 1)) ;;
      *) break ;;
    esac
  done
  dbus-send --session --print-reply --dest=org.kde.KWin /Scripting \
    org.kde.kwin.Scripting.start >/dev/null 2>&1
}

info 'enabling the vrr-manager KWin script...'
kwriteconfig6 --file kwinrc --group Plugins --key vrr-managerEnabled true
if ! reload_kwin_scripts; then
  err 'could not reach KWin over D-Bus (no desktop session?);'
  err 'the script will load at your next login.'
fi

# --- Enable and start the service -------------------------------------------
info 'enabling and starting the vrr-manager service...'
if systemctl --user daemon-reload 2>/dev/null; then
  systemctl --user enable --quiet vrr-manager.service
  if systemctl --user is-active --quiet vrr-manager.service; then
    systemctl --user restart vrr-manager.service
  else
    systemctl --user start vrr-manager.service
  fi
else
  err 'could not talk to the systemd user manager (no session bus?).'
  err 'once logged into your desktop, run:'
  err '  systemctl --user daemon-reload && systemctl --user enable --now vrr-manager.service'
fi

# --- Summary ----------------------------------------------------------------
info 'done.'
echo
echo "  KWin script:   ${KWIN_SCRIPT_DIR}"
echo "  Listener:      ${LISTENER_BIN}"
echo "  Configuration: ${CONFIG_FILE}"
echo "  Unit:          ${UNIT_FILE}"
echo
echo '  Follow along:  journalctl --user-unit=vrr-manager.service -f'
echo '  Watched apps:  edit APPS in the configuration file, then run:'
echo '                  systemctl --user restart vrr-manager.service'