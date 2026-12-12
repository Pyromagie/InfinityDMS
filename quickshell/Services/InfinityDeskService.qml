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
        case "config.error":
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

    function action(lua) {
        query(lua, () => {});
    }
}
