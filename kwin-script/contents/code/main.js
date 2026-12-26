// SPDX-License-Identifier: MIT
/*
 * vrr-manager - KWin 6 (Plasma 6) script, Wayland-safe.
 *
 * Emits D-Bus method calls whenever an app enters or leaves fullscreen.
 *
 *   org.djfdyuruiry.vrrmanager.FullscreenEntered(desktopFileName, resourceClass,
 *                                           resourceName, caption, pid, outputName)
 *   org.djfdyuruiry.vrrmanager.FullscreenExited(desktopFileName, resourceClass,
 *                                          resourceName, caption, pid, outputName)
 *
 * outputName is the connector name of the output hosting the window (e.g.
 * "DP-3"), or empty when unknown. The listener uses it to disable VRR only on
 * the hosting output; it is ignored on exit (restore always targets all).
 *
 * The companion vrr-manager-listener (systemd user service) watches these
 * calls with dbus-monitor, filters them against the app list in
 * ~/.config/vrr-manager.env and runs the configured VRR commands.
 *
 * KWin scripts cannot spawn processes directly, hence the D-Bus bridge. No
 * service needs to own the bus name: the listener simply watches the session
 * bus for calls to it.
 *
 * Why per-window fullScreenChanged:
 *   Plasma 6 removed the old workspace-level clientFullScreenSet signal.
 *
 * Scripts must connect to the fullScreenChanged signal on each window
 * object. It fires both when entering and when leaving fullscreen; the
 * direction is read from window.fullScreen.
 *
 * State is tracked per app (resourceClass + pid), not per window,
 * because some clients (mpv's Qt front-end mpc-qt) destroy and
 * recreate their top-level window on every state change.
 *
 * The fullscreen window is removed ~16 ms after
 * fullScreenChanged fires, and its replacement is born already
 * fullscreen.
 *
 * So fullScreenChanged never fires for it: tracking windows
 * individually never reports the enter, while windowRemoved
 * reports an exit that was never paired.
 *
 * Instead, every relevant event (windowAdded, fullScreenChanged,
 * windowRemoved) arms a short settle timer for the app. When it
 * fires, the app's fullscreen state is recomputed from
 * workspace.windowList() and emitted only on a real change.
 *
 * No app filtering happens here on purpose: the list of watched apps lives
 * in ~/.config/vrr-manager.env (APPS=...) so it can be changed without
 * touching (or reinstalling) the KWin script.
 */

// --- Configuration ---------------------------------------------------------

// D-Bus destination. No service needs to actually own this name: the
// listener simply watches the session bus for calls to it via dbus-monitor.
var BUS_SERVICE   = 'org.djfdyuruiry.vrrmanager';
var BUS_PATH      = '/org/djfdyuruiry/vrrmanager';
var BUS_INTERFACE = 'org.djfdyuruiry.vrrmanager';

// Set to true to emit print() diagnostics to the journal. View with:
//   journalctl -f QT_CATEGORY=js QT_CATEGORY=kwin_scripting
var DEBUG = false;

// ms to wait after a window event before recomputing the app's fullscreen
// state. Coalesces the destroy/recreate churn around a transition; a
// genuine exit inside the window is coalesced away, which is harmless:
// VRR is simply left disabled until the next transition.
var SETTLE_MS = 200;

// ---------------------------------------------------------------------------

// Guards against connecting the same window twice (would double-fire).
var attached = {};

// Last fullscreen state emitted per app, keyed by "resourceClass:pid".
var emittedState = {};
// One settle timer per app key, and the most recently seen window for that
// key (used as the payload source for FullscreenExited, when no window for
// the app is fullscreen any more).
var settleTimers = {};
var lastWindow = {};

// Safe property read: never throws, always returns a string.
function field(win, name) {
    var value;
    try {
        value = win[name];
    } catch (e) {
        return '';
    }
    if (value === null || typeof value === 'undefined') {
        return '';
    }
    return String(value);
}

// Connector name of the output hosting the window's center (e.g. "DP-3"),
// or '' when the window has no output (e.g. it is being destroyed).
function outputName(win) {
    var name;
    try {
        name = win.output.name;
    } catch (e) {
        return '';
    }
    if (name === null || typeof name === 'undefined') {
        return '';
    }
    return String(name);
}

function currentFullscreen(win) {
    try {
        return !!win.fullScreen;
    } catch (e) {
        return null;
    }
}

// Identity of the app a window belongs to: fullscreen state is an
// app-level property here, because window objects are transient for some
// clients (see header).
function appKey(win) {
    return field(win, 'resourceClass') + ':' + field(win, 'pid');
}

// Send a fullscreen event over D-Bus. Payload order (all strings):
//   desktopFileName, resourceClass, resourceName, caption, pid, outputName
function emit(win, method) {
    var desktopFile = field(win, 'desktopFileName');
    var resourceClass = field(win, 'resourceClass');
    var resourceName = field(win, 'resourceName');
    var caption = field(win, 'caption');
    var pid = field(win, 'pid');
    var output = outputName(win);

    if (DEBUG) {
        print('vrr-manager:', method, desktopFile, resourceClass, caption, 'output=' + output);
    }

    callDBus(BUS_SERVICE, BUS_PATH, BUS_INTERFACE, method,
             desktopFile, resourceClass, resourceName, caption, pid, output);
}

// The window to use as the event payload for an app, if any: prefer a
// fullscreen one (for FullscreenEntered, it carries the hosting output),
// otherwise the most recently seen window for the app.
function representativeWindow(key) {
    var windows = [];
    try {
        windows = workspace.windowList();
    } catch (e) {
        windows = [];
    }
    for (var i = 0; i < windows.length; i++) {
        if (appKey(windows[i]) === key && currentFullscreen(windows[i]) === true) {
            return windows[i];
        }
    }
    return lastWindow[key] || null;
}

// Recompute the app's fullscreen state from the live window list and emit
// only if it differs from the last state emitted for the app.
function emitIfChanged(key) {
    var isFullscreen = false;
    var windows = [];
    try {
        windows = workspace.windowList();
    } catch (e) {
        windows = [];
    }
    for (var i = 0; i < windows.length; i++) {
        if (appKey(windows[i]) === key && currentFullscreen(windows[i]) === true) {
            isFullscreen = true;
            break;
        }
    }
    if (emittedState[key] === isFullscreen) {
        return;
    }
    var win = representativeWindow(key);
    if (!win) {
        return;
    }
    emittedState[key] = isFullscreen;
    emit(win, isFullscreen ? 'FullscreenEntered' : 'FullscreenExited');
}

// Arm (or re-arm) the app's settle timer. QTimer is the KWin scripting
// debounce primitive; if it is unavailable, recompute immediately instead
// of dropping the event.
function scheduleRecompute(win) {
    var key = appKey(win);
    lastWindow[key] = win;
    var timer = settleTimers[key];
    if (!timer) {
        try {
            timer = new QTimer();
            timer.singleShot = true;
            timer.interval = SETTLE_MS;
            timer.timeout.connect(function () {
                emitIfChanged(key);
            });
            settleTimers[key] = timer;
        } catch (e) {
            emitIfChanged(key);
            return;
        }
    }
    timer.start();
}

function internalId(win) {
    var id = '';
    try {
        id = String(win.internalId);
    } catch (e) {
        id = '';
    }
    return id;
}

function attach(win) {
    if (!win) {
        return;
    }

    var id = internalId(win);
    if (id && attached[id]) {
        return;
    }

    var signal;
    try {
        signal = win.fullScreenChanged;
    } catch (e) {
        return;
    }
    if (!signal || typeof signal.connect !== 'function') {
        return;
    }

    // Capture this window in a closure so the handler sees the right object.
    var target = win;
    signal.connect(function () {
        scheduleRecompute(target);
    });

    if (id) {
        attached[id] = true;
    }
}

function detach(win) {
    var id = internalId(win);
    if (id) {
        delete attached[id];
    }
}

// Track windows that already exist, plus any that appear or disappear later.
(function init() {
    var windows = [];
    try {
        windows = workspace.windowList();
    } catch (e) {
        windows = [];
    }
    // Baseline: do not emit for the state an app is already in when the
    // script loads.
    for (var i = 0; i < windows.length; i++) {
        var key = appKey(windows[i]);
        lastWindow[key] = windows[i];
        if (currentFullscreen(windows[i]) === true) {
            emittedState[key] = true;
        } else if (!(key in emittedState)) {
            emittedState[key] = false;
        }
    }
    for (var j = 0; j < windows.length; j++) {
        attach(windows[j]);
    }

    workspace.windowAdded.connect(function (win) {
        attach(win);
        // A window may be born already fullscreen (mpc-qt recreates its
        // window in the new state), in which case fullScreenChanged never
        // fires for it. Recompute so the enter is still reported.
        scheduleRecompute(win);
    });

    // A removed window may be the last fullscreen one for its app
    // (e.g. the player was closed while fullscreen), or it may simply
    // have been replaced by a fullscreen successor.
    //
    // Recompute from the live window list after the settle delay
    // either way, rather than emitting an exit unconditionally.
    workspace.windowRemoved.connect(function (win) {
        detach(win);
        scheduleRecompute(win);
    });

    if (DEBUG) {
        print('vrr-manager: loaded, tracking', windows.length, 'windows');
    }
}());
