pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import qs.Common
import qs.Services

Singleton {
    id: root
    readonly property var log: Log.scoped("InfinityDeskService")

    property bool active: false
    // Window tables as `desk.windows()` gives them: { id, app_id, title, x, y, width, height,
    // focused, fullscreen, urgent, cluster, output }.
    property var windows: []
    // Monitor tables as `desk.outputs()` gives them: { name, focused, ... }.
    property var outputs: []
    property bool inOverview: false
    readonly property string focusedOutput: outputs.find(o => o.focused)?.name ?? ""

    signal keyboardLayoutChanged
    signal configReloaded
    signal configError(string message)

    // The window last focused in each cluster, to go back to it.
    property var _lastFocused: ({})
    onWindowsChanged: {
        const focused = windows.find(w => w.focused);
        if (focused)
            _lastFocused[focused.cluster] = focused.id;
    }

    // InfinityDesk's socket wants the request's writing side closed, which Quickshell's Socket
    // cannot do, so `infinitydesk msg` does the talking.
    Process {
        id: events
        command: ["infinitydesk", "msg", "events"]
        running: root.active
        stdout: SplitParser {
            onRead: line => root._handleEvent(line)
        }
        onExited: exitCode => {
            if (root.active)
                restartTimer.restart();
        }
    }

    Timer {
        id: restartTimer
        interval: 1000
        onTriggered: events.running = root.active
    }

    function _handleEvent(line) {
        if (!line.startsWith("{"))
            return;
        let event;
        try {
            event = JSON.parse(line);
        } catch (e) {
            log.warn("Failed to parse event:", e);
            return;
        }
        switch (event.event) {
        case "state":
            windows = event.windows;
            refresh();
            return;
        case "view.overview":
            inOverview = event.on === true;
            return;
        case "window.title":
            windows = windows.map(w => event.windows.find(e => e.id === w.id) ?? w);
            return;
        case "keyboard.layout":
            keyboardLayoutChanged();
            return;
        case "config.reloaded":
            configReloaded();
            return;
        case "config.error":
            configError(event.message ?? "");
            return;
        case "desk.start":
            return;
        default:
            // Events name only the windows involved; docking, closing or focusing changes others too.
            refresh();
        }
    }

    function refresh() {
        query("return desk.windows(), desk.outputs()", values => {
            windows = values[0];
            outputs = values[1];
        }, "infinitydeskRefresh");
    }

    // Runs Lua in InfinityDesk (like a function given to desk.bind) and calls back with what it
    // returned, one value per result. A query with an id runs once for a burst of calls.
    function query(lua, callback, id) {
        Proc.runCommand(id ?? null, ["infinitydesk", "msg", "eval", lua], (output, exitCode) => {
            if (exitCode !== 0) {
                log.warn("infinitydesk msg eval failed:", output);
                return;
            }
            let values;
            try {
                values = output.split("\n").filter(l => l !== "").map(l => JSON.parse(l));
            } catch (e) {
                log.warn("Failed to parse reply:", e);
                return;
            }
            callback(values);
        }, id ? 30 : 0);
    }

    // Keys act on the current monitor, so the overview of another one needs it current first.
    function toggleOverview(screenName) {
        const focus = screenName && screenName !== focusedOutput ? `desk.focus_output(${JSON.stringify(screenName)}) ` : "";
        action(focus + "desk.run(desk.overview)");
    }

    // The shortcuts in effect (desk.binds()) in the form `dms keybinds show` gives.
    function loadCheatsheet(callback) {
        query("return desk.binds()", values => {
            const binds = {};
            for (const bind of values[0]) {
                const [category, desc] = _describe(bind.action, bind.arg ?? "");
                if (!binds[category])
                    binds[category] = [];
                binds[category].push({
                    "key": bind.keys,
                    "desc": desc,
                    "action": bind.arg ? bind.action + " " + bind.arg : bind.action
                });
            }
            callback({
                "title": I18n.tr("InfinityDesk Keybinds"),
                "provider": "infinitydesk",
                "binds": binds
            });
        });
    }

    function _describe(action, arg) {
        switch (action) {
        case "spawn":
            return ["Execute", arg];
        case "focus":
            return ["Focus", I18n.tr("Focus window %1").arg(arg)];
        case "swap":
            return ["Move/Resize", I18n.tr("Swap window %1").arg(arg)];
        case "resize":
            return ["Move/Resize", I18n.tr("Resize window %1").arg(arg)];
        case "close_window":
            return ["Window", I18n.tr("Close window")];
        case "fullscreen":
            return ["Window", I18n.tr("Toggle fullscreen")];
        case "layout_menu":
            return ["Layout", I18n.tr("Layout templates")];
        case "center":
            return ["Layout", I18n.tr("Center cluster")];
        case "align":
            return ["Layout", I18n.tr("Align cluster")];
        case "pan":
            return ["Overview", I18n.tr("Move view %1").arg(arg)];
        case "zoom_in":
            return ["Overview", I18n.tr("Zoom in")];
        case "zoom_out":
            return ["Overview", I18n.tr("Zoom out")];
        case "overview":
            return ["Overview", I18n.tr("Toggle overview")];
        case "recent_windows":
            return ["Alt-Tab", I18n.tr("Recent windows")];
        case "screens_off":
            return ["System", I18n.tr("Turn screens off")];
        case "toggle_shortcuts_inhibit":
            return ["System", I18n.tr("Toggle shortcuts inhibit")];
        case "quit":
            return ["System", I18n.tr("Quit InfinityDesk")];
        case "drag_move":
            return ["Other", I18n.tr("Drag cluster or view")];
        case "drag_resize":
            return ["Other", I18n.tr("Drag to resize window")];
        case "drag_select":
            return ["Other", I18n.tr("Drag to select")];
        case "drag_pan":
            return ["Other", I18n.tr("Drag view")];
        case "scroll_zoom":
            return ["Other", I18n.tr("Scroll to zoom")];
        case "function":
            return ["Other", I18n.tr("Lua function")];
        default:
            return ["Other", action];
        }
    }

    function focusCluster(cluster) {
        const last = windows.find(w => w.id === _lastFocused[cluster] && w.cluster === cluster);
        action(`desk.window_focus(${last ? last.id : Number(cluster)})`);
    }

    // The Lua for an action as DMS writes it ("spawn kitty", "focus left", "close_window"), or ""
    // for one InfinityDesk has no Lua for (a Lua function).
    function luaAction(action) {
        if (action.startsWith("spawn "))
            return `desk.spawn(${JSON.stringify(action.slice(6))})`;
        const match = action.match(/^([a-z_]+)(?: (left|right|up|down))?$/);
        if (!match || match[1] === "function")
            return "";
        return match[2] ? `desk.${match[1]}("${match[2]}")` : `desk.${match[1]}`;
    }

    // Shortcuts edited in DMS live in dms/binds.lua next to init.lua: the first lines keep them
    // as JSON ({ binds: [{ key, action, desc }], unbinds: [key] }), the rest is the Lua for them.
    readonly property string _bindsMarker: "-- dms-binds: "

    function _normalKey(key) {
        const parts = key.split("+").map(p => p.toLowerCase().replace(/^mod$/, "super"));
        const last = parts.pop();
        return parts.sort().concat([last]).join("+");
    }

    function _bindsText(data) {
        const lines = ["-- Shortcuts set in DMS (InfinityDMS). DMS rewrites this file; change them in its settings.", _bindsMarker + JSON.stringify(data), "local desk = require(\"infinitydesk\")"];
        for (const key of data.unbinds)
            lines.push(`desk.unbind(${JSON.stringify(key)})`);
        for (const bind of data.binds)
            lines.push(`desk.bind(${JSON.stringify(bind.key)}, ${luaAction(bind.action)})`);
        return lines.join("\n") + "\n";
    }

    // Calls back with the data of dms/binds.lua and whether init.lua loads it.
    function _readBinds(paths, callback) {
        const script = 'cat "$1" 2>/dev/null; printf "\\n--end--\\n"; grep -v "^[[:space:]]*--" "$2" 2>/dev/null | grep -q "dms[.]binds" && echo included';
        Proc.runCommand(null, ["sh", "-c", script, "sh", paths.fragmentFiles[0], paths.configFile], (output, exitCode) => {
            const [text, rest] = output.split("\n--end--\n");
            const line = text.split("\n").find(l => l.startsWith(_bindsMarker));
            let data = {
                "binds": [],
                "unbinds": []
            };
            try {
                if (line)
                    data = JSON.parse(line.slice(_bindsMarker.length));
            } catch (e) {
                log.warn("Unreadable", paths.fragmentFiles[0], e);
            }
            callback(data, text.trim() !== "", (rest ?? "").trim() === "included");
        }, 0);
    }

    // All shortcuts in effect, in the form `dms keybinds show` gives, those from DMS marked.
    function loadBinds(paths, callback) {
        _readBinds(paths, (data, exists, included) => {
            query("return desk.binds()", values => {
                const fromDms = new Set(data.binds.map(b => _normalKey(b.key)));
                const binds = {};
                for (const bind of values[0]) {
                    const [category, desc] = _describe(bind.action, bind.arg ?? "");
                    const dms = data.binds.find(b => _normalKey(b.key) === _normalKey(bind.keys));
                    if (!binds[category])
                        binds[category] = [];
                    binds[category].push({
                        "key": dms ? dms.key : bind.keys,
                        "desc": dms?.desc || (category === "Execute" ? "" : desc),
                        "action": bind.arg ? bind.action + " " + bind.arg : bind.action,
                        "source": fromDms.has(_normalKey(bind.keys)) ? "dms" : "config"
                    });
                }
                callback({
                    "provider": "infinitydesk",
                    "mod": {
                        "symbol": "",
                        "resolved": "Super"
                    },
                    "binds": binds,
                    "dmsBindsIncluded": included,
                    "dmsStatus": {
                        "exists": exists,
                        "included": included
                    },
                    "_dms": data
                });
            });
        });
    }

    // Applies `change` to the DMS shortcuts and writes dms/binds.lua. If InfinityDesk then finds
    // an error, the file goes back to what it was. Calls back with true when it is in effect.
    function changeBinds(paths, change, callback) {
        _readBinds(paths, (data, exists, included) => {
            const previous = exists ? _bindsText(data) : "";
            const error = change(data);
            if (error) {
                ToastService.showError(I18n.tr("Failed to save keybind"), error, "", "keybinds");
                callback(false);
                return;
            }
            _writeFile(paths.fragmentFiles[0], _bindsText(data), () => {
                if (!included) {
                    callback(true);
                    return;
                }
                _awaitReload(ok => {
                    if (ok) {
                        callback(true);
                        return;
                    }
                    _writeFile(paths.fragmentFiles[0], previous, () => callback(false));
                });
            });
        });
    }

    property var _reloadWaiter: null

    function _awaitReload(callback) {
        _reloadWaiter = callback;
        reloadTimeout.restart();
    }

    function _finishReload(ok) {
        const waiter = _reloadWaiter;
        _reloadWaiter = null;
        reloadTimeout.stop();
        if (waiter)
            waiter(ok);
    }

    onConfigReloaded: _finishReload(true)
    onConfigError: message => {
        if (!_reloadWaiter)
            return;
        ToastService.showError(I18n.tr("Failed to save keybind"), message, "", "keybinds");
        _finishReload(false);
    }

    // InfinityDesk looks for config changes once a second.
    Timer {
        id: reloadTimeout
        interval: 5000
        onTriggered: root._finishReload(true)
    }

    function _writeFile(path, text, callback) {
        Proc.runCommand(null, ["sh", "-c", 'mkdir -p "$(dirname "$1")" && printf "%s" "$2" > "$1"', "sh", path, text], (output, exitCode) => {
            if (exitCode !== 0)
                log.warn("Failed to write", path, output);
            callback();
        }, 0);
    }

    function action(lua) {
        query(lua, () => {});
    }
}
