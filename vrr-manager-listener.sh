#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# vrr-manager-listener
#
# Listens for fullscreen D-Bus events emitted by the vrr-manager KWin script
# and runs the configured commands when a watched app enters/leaves fullscreen.
#
# Configuration is read from ~/.config/vrr-manager.env:
#   APPS                  comma-separated list of app ids to watch
#   ENTER_FULLSCREEN_CMD  bash command run when a watched app enters fullscreen
#   LEAVE_FULLSCREEN_CMD  bash command run when a watched app leaves fullscreen
#
# Results are logged to stdout/stderr, which the vrr-manager systemd user
# service captures in the journal. Query with:
#   journalctl --user-unit=vrr-manager.service
# Outcomes are also surfaced as desktop notifications via notify-send.

set -euo pipefail

CONFIG_FILE="${VRR_MANAGER_CONFIG:-${HOME}/.config/vrr-manager.env}"
BUS_INTERFACE='org.djfdyuruiry.vrrmanager'
# Number of string arguments the KWin script sends per event:
#   desktopFileName resourceClass resourceName caption pid outputName
EXPECTED_ARGS=6
# Plasma shows critical-urgency notifications persistently (they ignore
# timeouts), so dismiss them automatically after this many seconds.
NOTIFY_DISMISS_SECONDS=3

function fail_missing_config() {
  echo "vrr-manager: ${1:?} not set in ${CONFIG_FILE}" >&2
  exit 1
}

if [[ ! -f "${CONFIG_FILE}" ]]; then
  echo "vrr-manager: config file not found: ${CONFIG_FILE}" >&2
  exit 1
fi

# shellcheck source=/dev/null
source "${CONFIG_FILE}"

[[ -n "${APPS:-}" ]] || fail_missing_config APPS
[[ -n "${ENTER_FULLSCREEN_CMD:-}" ]] || fail_missing_config ENTER_FULLSCREEN_CMD
[[ -n "${LEAVE_FULLSCREEN_CMD:-}" ]] || fail_missing_config LEAVE_FULLSCREEN_CMD

for cmd in dbus-monitor notify-send; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "vrr-manager: required command not found: ${cmd}" >&2
    exit 1
  fi
done

function notify_user() {
  local urgency="$1" summary="$2" body="$3"
  notify-send -u "${urgency}" -a vrr-manager "${summary}" "${body}" 2>/dev/null || true
}

# Send a critical notification that is dismissed again after
# NOTIFY_DISMISS_SECONDS: critical popups are persistent in Plasma, so
# the listener has to close them itself via the standard
# CloseNotification D-Bus method.
#
# The dismissal runs in the background so the event loop is not
# blocked while waiting.
function notify_critical_dismissable() {
  local summary="$1" body="$2" notificationId
  notificationId="$(notify-send -p -u critical -a vrr-manager "${summary}" "${body}" 2>/dev/null)" || true
  [[ -n "${notificationId}" ]] || return 0
  (
    sleep "${NOTIFY_DISMISS_SECONDS}"
    dbus-send --session --print-reply \
      --dest=org.freedesktop.Notifications \
      /org/freedesktop/Notifications \
      org.freedesktop.Notifications.CloseNotification "uint32:${notificationId}" \
      >/dev/null \
      || echo "vrr-manager: failed to dismiss notification ${notificationId}" >&2
  ) &
}

# Match an app against the APPS csv. Entries are compared against both the
# window's desktop file name and its WM_CLASS / wayland app-id, because
# desktopFileName can be empty for some windows.
function is_watched_app() {
  local desktop_file="$1" resource_class="$2" entry
  local IFS=','
  # shellcheck disable=SC2086 # word splitting on commas is intended
  for entry in ${APPS}; do
    entry="${entry#"${entry%%[![:space:]]*}"}" # trim leading whitespace
    entry="${entry%"${entry##*[![:space:]]}"}" # trim trailing whitespace
    [[ -n "${entry}" ]] || continue
    if [[ "${entry}" == "${desktop_file}" || "${entry}" == "${resource_class}" ]]; then
      return 0
    fi
  done
  return 1
}

# This service starts at boot (WantedBy=default.target), before the
# desktop session has imported WAYLAND_DISPLAY/DISPLAY into the user
# manager's environment, and systemd does not push later environment
# updates to already running services.
#
# Resolve the session's display variables from the user manager's
# environment at event time so that the configured commands
# (kscreen-doctor etc.) can talk to the compositor.
#
# Re-resolving on every event means a re-login with a fresh wayland
# socket is picked up without a service restart.
function resolve_session_env() {
  local key value
  while IFS='=' read -r key value; do
    case "${key}" in
      WAYLAND_DISPLAY|DISPLAY|XDG_CURRENT_DESKTOP|XDG_SESSION_TYPE)
        if [[ -n "${value}" ]]; then
          export "${key}=${value}"
        fi
        ;;
    esac
  done < <(systemctl --user show-environment 2>/dev/null)
}

function run_command() {
  local kind="$1" app="$2" command="$3" output="$4"
  local ok=0

  resolve_session_env

  if [[ -z "${WAYLAND_DISPLAY:-}" && -z "${DISPLAY:-}" ]]; then
    # No compositor to talk to. Running the command would only crash:
    # kscreen-doctor aborts when no Qt platform plugin can load, which dumps
    # core and launches a DrKonqi crash dialog. Fail cleanly instead.
    echo "vrr-manager: no session display (WAYLAND_DISPLAY/DISPLAY unset), skipping command" >&2
    ok=1
  elif [[ "${kind}" == "entered" ]]; then
    # Target only the output hosting the fullscreen window; an empty output
    # name (unknown) makes the command fall back to all VRR-capable outputs.
    VRR_MANAGER_OUTPUT="${output}" bash -c "${command}" || ok=$?
  else
    # Restore VRR on all VRR-capable outputs regardless of where the window is.
    bash -c "${command}" || ok=$?
  fi

  if [[ "${ok}" -eq 0 ]]; then
    echo "vrr-manager: OK ${kind} fullscreen command succeeded for '${app}'"
    if [[ "${kind}" == "entered" ]]; then
      notify_critical_dismissable \
        "VRR Disabled" \
        "Detected fullscreen instance of ${app}. VRR turned off to prevent flickering"
    else
      notify_user normal \
        "VRR Restored" \
        "${app} is no longer fullscreen. VRR restored to automatic"
    fi
  else
    echo "vrr-manager: FAIL ${kind} fullscreen command failed for '${app}'" >&2
    notify_critical_dismissable \
      "VRR Change Failed" \
      "Could not update VRR when ${app} ${kind} fullscreen. See journalctl --user-unit=vrr-manager.service"
  fi
}

# Apps (keyed by "app:pid") for which an 'entered' has been handled
# and the matching 'exited' has not yet arrived.
#
# Transitions that do not match the current state are dropped: acting
# on a spurious 'exited' restored VRR and sent a "VRR Restored"
# notification while the window was still fullscreen.
#
# The KWin script already settles transitions before emitting; this is
# the second line of defence, e.g. for synthetic events.
declare -A fullscreen_windows=()

function handle_event() {
  local kind="$1" desktop_file="$2" resource_class="$3"
  local resource_name="$4" caption="$5" pid="$6" output_name="$7"

  is_watched_app "${desktop_file}" "${resource_class}" || return 0

  local app="${desktop_file:-${resource_class}}"
  local state_key="${app}:${pid}"
  if [[ "${kind}" == "entered" ]]; then
    if [[ -n "${fullscreen_windows[${state_key}]:-}" ]]; then
      echo "vrr-manager: ignoring duplicate entered fullscreen for '${app}' (pid='${pid}')"
      return 0
    fi
    fullscreen_windows["${state_key}"]=1
  elif [[ -z "${fullscreen_windows[${state_key}]:-}" ]]; then
    echo "vrr-manager: ignoring exited fullscreen for '${app}' (pid='${pid}') - no matching entered event"
    return 0
  else
    unset 'fullscreen_windows["${state_key}"]'
  fi

  local command
  if [[ "${kind}" == "entered" ]]; then
    command="${ENTER_FULLSCREEN_CMD}"
  else
    command="${LEAVE_FULLSCREEN_CMD}"
  fi

  echo "vrr-manager: ${kind} fullscreen: app='${app}' class='${resource_class}' name='${resource_name}' pid='${pid}' output='${output_name}' caption='${caption}'"
  run_command "${kind}" "${app}" "${command}" "${output_name}"
  return 0
}

echo "vrr-manager: listening for fullscreen events on interface '${BUS_INTERFACE}'"
echo "vrr-manager: watching apps: ${APPS}"

# dbus-monitor prints a header line for each event, then one indented
# line per argument. The header's leading token is the message type,
# which varies by daemon: "method call" on dbus-daemon, but "signal"
# on dbus-broker.
#
# dbus-broker broadcasts method calls sent to the unowned
# org.djfdyuruiry.vrrmanager name. So identify our events by their
# member= field, not the type token. Buffer the argument lines and
# act once the full payload has arrived.
in_event=0
kind=''
args=()

dbus-monitor --session "interface='${BUS_INTERFACE}'" 2>/dev/null |
while IFS= read -r line; do
  case "${line}" in
    '   string '*)
      # Indented line: an argument of the current event. Matched before the
      # header case so an argument can never be mistaken for a header.
      if [[ "${in_event}" -eq 1 ]]; then
        val="${line#   string }" # strip the type token
        val="${val#\"}"          # strip leading quote
        val="${val%\"}"          # strip trailing quote
        args+=("${val}")
        if [[ "${#args[@]}" -ge "${EXPECTED_ARGS}" ]]; then
          handle_event "${kind}" "${args[0]}" "${args[1]}" "${args[2]}" "${args[3]}" "${args[4]}" "${args[5]}"
          in_event=0
          args=()
        fi
      fi
      ;;
    *'member=FullscreenEntered'*|*'member=FullscreenExited'*)
      # Header of one of our events. A new header ends any pending event.
      if [[ "${in_event}" -eq 1 && "${#args[@]}" -ge "${EXPECTED_ARGS}" ]]; then
        handle_event "${kind}" "${args[0]}" "${args[1]}" "${args[2]}" "${args[3]}" "${args[4]}" "${args[5]}"
      fi
      in_event=0
      args=()
      if [[ "${line}" == *"member=FullscreenEntered"* ]]; then
        in_event=1
        kind='entered'
      else
        in_event=1
        kind='exited'
      fi
      ;;
    *)
      # Any other line (NameAcquired/NameLost, etc.): flush defensively.
      if [[ "${in_event}" -eq 1 && "${#args[@]}" -ge "${EXPECTED_ARGS}" ]]; then
        handle_event "${kind}" "${args[0]}" "${args[1]}" "${args[2]}" "${args[3]}" "${args[4]}" "${args[5]}"
      fi
      in_event=0
      args=()
      ;;
  esac
done