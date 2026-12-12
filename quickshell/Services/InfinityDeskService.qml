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

    function action(lua) {
        query(lua, () => {});
    }
}
