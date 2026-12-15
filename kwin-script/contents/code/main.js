// SPDX-License-Identifier: MIT
/*
 * vrr-manager - KWin 6 (Plasma 6) script, Wayland-safe.
 *
 * Emits D-Bus method calls whenever ANY window enters or leaves fullscreen:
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
 *   Scripts must connect to the fullScreenChanged signal on each window
 *   object. It fires both when entering and when leaving fullscreen; the
 *   direction is read from window.fullScreen.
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

// ---------------------------------------------------------------------------

// Guards against connecting the same window twice (would double-fire).
var attached = {};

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

function onFullScreenChanged(win) {
    var isFullscreen;
    try {
        isFullscreen = win.fullScreen;
    } catch (e) {
        return;
    }
    emit(win, isFullscreen ? 'FullscreenEntered' : 'FullscreenExited');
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
        onFullScreenChanged(target);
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
    for (var i = 0; i < windows.length; i++) {
        attach(windows[i]);
    }

    workspace.windowAdded.connect(function (win) {
        attach(win);
    });

    // If a fullscreen window is destroyed without leaving fullscreen first
    // (e.g. the player is closed while fullscreen), emit the "exited" event
    // so listeners can restore state.
    workspace.windowRemoved.connect(function (win) {
        var wasFullscreen = false;
        try {
            wasFullscreen = win.fullScreen;
        } catch (e) {
            wasFullscreen = false;
        }
        if (wasFullscreen) {
            emit(win, 'FullscreenExited');
        }
        detach(win);
    });

    if (DEBUG) {
        print('vrr-manager: loaded, tracking', windows.length, 'windows');
    }
}());