pragma Singleton
pragma ComponentBehavior: Bound

import QtCore
import QtQuick
import Quickshell
import Quickshell.Io
import qs.Common
import qs.Services
import "../Common/ConfigIncludeResolve.js" as ConfigIncludeResolve
import "../Common/OutputModel.js" as OutputModel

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
            return ["Window", I18n.tr("Close Window")];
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

    // Settings made in DMS live in Lua files in dms/ next to init.lua (dms/binds.lua, ...). The
    // second line keeps them as JSON for DMS to read back, the rest is the Lua for them.
    readonly property string _dataMarker: "-- dms-data: "
    readonly property var _fragments: ({
            "binds": {
                "empty": () => ({
                        "binds": [],
                        "unbinds": []
                    }),
                "lua": data => _bindsLua(data),
                "failed": I18n.tr("Failed to save keybind")
            },
            "windowrules": {
                "empty": () => ({
                        "rules": []
                    }),
                "lua": data => _rulesLua(data),
                "failed": I18n.tr("Failed to save window rule")
            },
            "outputs": {
                "empty": () => ({
                        "outputs": {}
                    }),
                "lua": data => _outputsLua(data),
                "failed": I18n.tr("Failed to write outputs config.")
            },
            "input": {
                "empty": () => ({}),
                "lua": data => _inputLua(data),
                "failed": I18n.tr("Failed to write input config")
            },
            "layout": {
                "empty": () => ({}),
                "lua": data => _layoutLua(data),
                "failed": I18n.tr("Failed to write layout config")
            },
            "cursor": {
                "empty": () => ({}),
                "lua": data => [`desk.cursor { ${data.theme ? `theme = ${JSON.stringify(data.theme)}, ` : ""}size = ${data.size} }`],
                "failed": I18n.tr("Failed to write cursor config")
            }
        })

    // DMS's own shortcuts as `dms setup` writes them for niri (dms/binds.kdl), put into a new
    // dms/binds.lua by Setup. Mod+A stays InfinityDesk's "align", so the control center moves
    // to Mod+Shift+A; window screenshots, display profiles and workspace names are left out.
    readonly property var defaultBinds: [
        { "key": "Mod+Shift+Slash", "desc": "Keyboard Shortcuts", "action": "spawn dms ipc call keybinds toggle infinitydesk" },
        { "key": "Mod+Space", "desc": "Application Launcher", "action": "spawn dms ipc call spotlight toggle" },
        { "key": "Alt+Space", "desc": "Spotlight Bar", "action": "spawn dms ipc call spotlight-bar toggle" },
        { "key": "Mod+V", "desc": "Clipboard Manager", "action": "spawn dms ipc call clipboard toggle" },
        { "key": "Mod+M", "desc": "Media", "action": "spawn dms ipc call dash toggle media" },
        { "key": "Mod+X", "desc": "Power Menu: Toggle", "action": "spawn dms ipc call powermenu toggle" },
        { "key": "Mod+Shift+A", "desc": "Control Center", "action": "spawn dms ipc call control-center toggle" },
        { "key": "Mod+D", "desc": "Dash", "action": "spawn dms ipc call dash toggle ''" },
        { "key": "Mod+Shift+C", "desc": "Color Picker", "action": "spawn dms ipc call color-picker toggle" },
        { "key": "Mod+Alt+N", "desc": "Night Mode", "action": "spawn dms ipc call night toggle" },
        { "key": "Mod+Alt+I", "desc": "Idle Inhibit", "action": "spawn dms ipc call inhibit toggle" },
        { "key": "Mod+Comma", "desc": "Settings", "action": "spawn dms ipc call settings focusOrToggle" },
        { "key": "Mod+Y", "desc": "Browse Wallpapers", "action": "spawn dms ipc call dash toggle wallpaper" },
        { "key": "Mod+N", "desc": "Notepad", "action": "spawn dms ipc call notepad toggle" },
        { "key": "Mod+Shift+N", "desc": "Notepad: Expand", "action": "spawn dms ipc call notepad toggleExpand" },
        { "key": "Mod+Ctrl+N", "desc": "Notification Center", "action": "spawn dms ipc call notifications toggle" },
        { "key": "Mod+Alt+L", "desc": "Lock Screen", "action": "spawn dms ipc call lock lock" },
        { "key": "Ctrl+Alt+Delete", "desc": "Task Manager", "action": "spawn dms ipc call processlist focusOrToggle" },
        { "key": "Ctrl+Alt+M", "desc": "Task Manager", "action": "spawn dms ipc call processlist focusOrToggle" },
        { "key": "Mod+Shift+W", "desc": "Create window rule", "action": "spawn dms ipc call window-rules toggle" },
        { "key": "XF86AudioRaiseVolume", "desc": "", "action": "spawn dms ipc call audio increment 3" },
        { "key": "XF86AudioLowerVolume", "desc": "", "action": "spawn dms ipc call audio decrement 3" },
        { "key": "XF86AudioMute", "desc": "", "action": "spawn dms ipc call audio mute" },
        { "key": "XF86AudioMicMute", "desc": "", "action": "spawn dms ipc call audio micmute" },
        { "key": "XF86AudioPause", "desc": "", "action": "spawn dms ipc call mpris playPause" },
        { "key": "XF86AudioPlay", "desc": "", "action": "spawn dms ipc call mpris playPause" },
        { "key": "XF86AudioPrev", "desc": "", "action": "spawn dms ipc call mpris previous" },
        { "key": "XF86AudioNext", "desc": "", "action": "spawn dms ipc call mpris next" },
        { "key": "Ctrl+XF86AudioRaiseVolume", "desc": "", "action": "spawn dms ipc call mpris increment 3" },
        { "key": "Ctrl+XF86AudioLowerVolume", "desc": "", "action": "spawn dms ipc call mpris decrement 3" },
        { "key": "XF86MonBrightnessUp", "desc": "", "action": "spawn dms ipc call brightness increment 5 ''" },
        { "key": "XF86MonBrightnessDown", "desc": "", "action": "spawn dms ipc call brightness decrement 5 ''" },
        { "key": "XF86Launch1", "desc": "Screenshot: Region", "action": "spawn dms screenshot" },
        { "key": "Ctrl+XF86Launch1", "desc": "Screenshot: Full Screen", "action": "spawn dms screenshot full" },
        { "key": "Print", "desc": "Screenshot: Region", "action": "spawn dms screenshot" },
        { "key": "Ctrl+Print", "desc": "Screenshot: Full Screen", "action": "spawn dms screenshot full" }
    ]

    // Fills a dms/binds.lua that Setup has just created (still empty) with defaultBinds.
    function seedBinds(paths, callback) {
        readFragment("binds", paths, (_, exists) => {
            if (exists) {
                callback(true);
                return;
            }
            changeFragment("binds", paths, data => {
                data.binds = defaultBinds.map(b => Object.assign({}, b));
            }, callback);
        });
    }

    function _paths(kind) {
        const dir = Paths.strip(StandardPaths.writableLocation(StandardPaths.ConfigLocation));
        return ConfigIncludeResolve.includePaths(kind, "infinitydesk", dir);
    }

    function _normalKey(key) {
        const parts = key.split("+").map(p => p.toLowerCase().replace(/^mod$/, "super"));
        const last = parts.pop();
        return parts.sort().concat([last]).join("+");
    }

    // data: { binds: [{ key, action, desc }], unbinds: [key] }
    function _bindsLua(data) {
        const lines = [];
        for (const key of data.unbinds)
            lines.push(`desk.unbind(${JSON.stringify(key)})`);
        for (const bind of data.binds)
            lines.push(`desk.bind(${JSON.stringify(bind.key)}, ${luaAction(bind.action)})`);
        return lines;
    }

    // data: { rules: [rules as `dms config windowrules list` gives them] }
    function _rulesLua(data) {
        const lines = [];
        for (const rule of data.rules) {
            const match = rule.matchCriteria ?? {};
            const actions = rule.actions ?? {};
            const by = [];
            if (match.appId)
                by.push(`app_id = ${JSON.stringify(match.appId)}`);
            if (match.title)
                by.push(`title = ${JSON.stringify(match.title)}`);
            if (rule.enabled === false || by.length === 0)
                continue;
            const fields = [`match = { ${by.join(", ")} }`];
            if (actions.width)
                fields.push(`width = ${JSON.stringify(actions.width)}`);
            if (actions.height)
                fields.push(`height = ${JSON.stringify(actions.height)}`);
            if (actions.openFullscreen)
                fields.push("open_fullscreen = true");
            if (actions.openFloating)
                fields.push("dock = false");
            lines.push(`desk.window_rule { ${fields.join(", ")} }`);
        }
        return lines;
    }

    // data: { outputs: { name: { name, logical: { x, y, scale, transform }, modes: [mode] } } },
    // the form the display settings read saved monitors in.
    function _outputsLua(data) {
        return Object.values(data.outputs).map(output => {
            const mode = output.modes[0];
            const refresh = Number((mode.refresh_rate / 1000).toFixed(3));
            const logical = output.logical;
            const transform = OutputModel.niriTransform(logical.transform);
            return `desk.output { name = ${JSON.stringify(output.name)}, mode = "${mode.width}x${mode.height}@${refresh}", scale = ${logical.scale}, transform = "${transform}", position = { x = ${logical.x}, y = ${logical.y} } }`;
        });
    }

    // Monitors as the display settings give them, written to dms/outputs.lua.
    function writeOutputs(outputsData, callback) {
        const outputs = {};
        for (const name in outputsData) {
            const output = outputsData[name];
            const configured = (output?.configured_mode ?? "").match(/^(\d+)x(\d+)@([\d.]+)$/);
            const mode = configured ? {
                "width": parseInt(configured[1]),
                "height": parseInt(configured[2]),
                "refresh_rate": parseFloat(configured[3]) * 1000
            } : output?.modes?.[output.current_mode];
            if (!mode)
                continue;
            outputs[name] = {
                "name": name,
                "logical": {
                    "x": output.logical?.x ?? 0,
                    "y": output.logical?.y ?? 0,
                    "scale": output.logical?.scale ?? 1,
                    "transform": output.logical?.transform ?? "Normal"
                },
                "modes": [
                    {
                        "width": mode.width,
                        "height": mode.height,
                        "refresh_rate": mode.refresh_rate
                    }
                ],
                "current_mode": 0
            };
        }
        changeFragment("outputs", _paths("outputs"), data => {
            data.outputs = outputs;
            return "";
        }, callback);
    }

    // The mouse, touchpad and keyboard settings of DMS that InfinityDesk has, to dms/input.lua.
    readonly property var _inputKeys: ["mouseAccelSpeed", "mouseAccelProfile", "mouseNaturalScroll", "mouseLeftHanded", "touchpadTapToClick", "touchpadAccelSpeed", "touchpadAccelProfile", "touchpadNaturalScroll", "touchpadDisableWhileTyping", "keyboardLayouts", "keyboardVariants", "keyboardModel", "keyboardOptions", "keyboardRepeatDelay", "keyboardRepeatRate"]

    function writeInput() {
        _writeLatest("input", data => {
            for (const key of _inputKeys)
                data[key] = SettingsData[key];
        });
    }

    // For files DMS fills from its settings. A slider sends a change per step: only one write
    // per file waits at a time, and it takes the latest settings when it runs.
    property var _waiting: ({})

    function _writeLatest(kind, fill) {
        if (_waiting[kind])
            return;
        _waiting[kind] = true;
        changeFragment(kind, _paths(kind), data => {
            _waiting[kind] = false;
            fill(data);
            return "";
        }, () => {});
    }

    function _inputLua(s) {
        const speed = value => Number(Number(value).toFixed(2));
        const profile = name => ["flat", "adaptive"].includes(name) ? `, accel_profile = "${name}"` : "";
        const mouse = `mouse = { natural_scroll = ${!!s.mouseNaturalScroll}, left_handed = ${!!s.mouseLeftHanded}, accel_speed = ${speed(s.mouseAccelSpeed)}${profile(s.mouseAccelProfile)} }`;
        const touchpad = `touchpad = { tap = ${!!s.touchpadTapToClick}, natural_scroll = ${!!s.touchpadNaturalScroll}, dwt = ${!!s.touchpadDisableWhileTyping}, accel_speed = ${speed(s.touchpadAccelSpeed)}${profile(s.touchpadAccelProfile)} }`;
        // Without keyboard settings in DMS, those of init.lua (or the system) stay.
        const keyboard = [];
        const xkb = [["layout", s.keyboardLayouts], ["variant", s.keyboardVariants], ["model", s.keyboardModel], ["options", s.keyboardOptions]].filter(([, value]) => value).map(([key, value]) => `${key} = ${JSON.stringify(value)}`);
        if (xkb.length > 0)
            keyboard.push(`xkb = { ${xkb.join(", ")} }`);
        if (s.keyboardRepeatDelay > 0)
            keyboard.push(`repeat_delay = ${Math.round(s.keyboardRepeatDelay)}`);
        if (s.keyboardRepeatRate > 0)
            keyboard.push(`repeat_rate = ${Math.round(s.keyboardRepeatRate)}`);
        const parts = [mouse, touchpad];
        if (keyboard.length > 0)
            parts.push(`keyboard = { ${keyboard.join(", ")} }`);
        return [`desk.input { ${parts.join(", ")} }`];
    }

    // Gaps, window border and corner radius to dms/layout.lua. Gaps: -1 "Auto" follows the bar
    // spacing, -2 "Off" leaves them to init.lua; border -1 leaves it to init.lua. The corners
    // follow the DMS window radius, as on the other compositors (Theme rewrites on a change).
    function writeLayout() {
        _writeLatest("layout", data => {
            const gaps = SettingsData.infinitydeskLayoutGapsOverride;
            data.gaps = gaps === -2 ? -1 : gaps >= 0 ? gaps : Math.max(4, SettingsData.getPrimaryBarConfig()?.spacing ?? 4);
            data.border = SettingsData.infinitydeskLayoutBorderSize;
            data.corner_radius = Math.round(Theme.windowRadius);
        });
    }

    function _layoutLua(data) {
        const fields = [];
        if (data.gaps >= 0)
            fields.push(`gaps = ${data.gaps}`);
        if (data.border >= 0)
            fields.push(`border = ${data.border}`);
        fields.push(`corner_radius = ${data.corner_radius}`);
        return [`desk.layout { ${fields.join(", ")} }`];
    }

    // Pointer theme and size to dms/cursor.lua; "System Default" leaves the theme to InfinityDesk.
    function writeCursor() {
        _writeLatest("cursor", data => {
            const theme = SettingsData.cursorSettings.theme;
            data.theme = theme === "System Default" ? "" : theme;
            data.size = Math.round(SettingsData.cursorSettings.size || 24);
        });
    }

    function parseOutputs(content) {
        const line = content.split("\n").find(l => l.startsWith(_dataMarker));
        try {
            return line ? JSON.parse(line.slice(_dataMarker.length)).outputs ?? {} : {};
        } catch (e) {
            return {};
        }
    }

    function _fragmentText(kind, data) {
        const head = ["-- Written by DMS (InfinityDMS) on every change; make changes in its settings.", _dataMarker + JSON.stringify(data), "local desk = require(\"infinitydesk\")"];
        return head.concat(_fragments[kind].lua(data)).join("\n") + "\n";
    }

    // Calls back with the data of a dms/ file, whether it exists and whether init.lua loads it.
    function readFragment(kind, paths, callback) {
        const script = 'cat "$1" 2>/dev/null; printf "\\n--end--\\n"; grep -v "^[[:space:]]*--" "$2" 2>/dev/null | grep -q "$3" && echo included';
        Proc.runCommand(null, ["sh", "-c", script, "sh", paths.fragmentFiles[0], paths.configFile, paths.includes[0].grepPattern], (output, exitCode) => {
            const [text, rest] = output.split("\n--end--\n");
            const line = text.split("\n").find(l => l.startsWith(_dataMarker));
            let data = _fragments[kind]?.empty() ?? {};
            try {
                if (line)
                    data = JSON.parse(line.slice(_dataMarker.length));
            } catch (e) {
                log.warn("Unreadable", paths.fragmentFiles[0], e);
            }
            callback(data, text.trim() !== "", (rest ?? "").trim() === "included");
        }, 0);
    }

    // All shortcuts in effect, in the form `dms keybinds show` gives, those from DMS marked.
    function loadBinds(paths, callback) {
        readFragment("binds", paths, (data, exists, included) => {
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

    // `dms config windowrules <args>` for InfinityDesk: list, add, update, remove, reorder.
    function windowRules(args, callback) {
        const paths = _paths("windowrules");
        const [op, , first, second] = args;
        if (op === "list") {
            readFragment("windowrules", paths, (data, exists, included) => callback(JSON.stringify({
                    "rules": data.rules.map(rule => Object.assign({
                                "source": paths.fragmentFiles[0]
                            }, rule)),
                    "dmsStatus": {
                        "exists": exists,
                        "included": included
                    }
                }), 0));
            return;
        }
        changeFragment("windowrules", paths, data => {
            const at = id => data.rules.findIndex(rule => rule.id === id);
            if (op === "add" || op === "update") {
                const rule = JSON.parse(op === "add" ? first : second);
                rule.id = op === "add" ? (rule.id || "rule-" + Date.now()) : first;
                if (at(rule.id) >= 0)
                    data.rules[at(rule.id)] = rule;
                else
                    data.rules.push(rule);
            } else if (op === "remove") {
                data.rules = data.rules.filter(rule => rule.id !== first);
            } else if (op === "reorder") {
                const ids = JSON.parse(first);
                data.rules = data.rules.filter(rule => ids.includes(rule.id)).sort((a, b) => ids.indexOf(a.id) - ids.indexOf(b.id)).concat(data.rules.filter(rule => !ids.includes(rule.id)));
            }
            return "";
        }, ok => callback("", ok ? 0 : 1));
    }

    // Applies `change` to the data of a dms/ file and writes it. If InfinityDesk then finds an
    // error, the file goes back to what it was. Calls back with true when it is in effect.
    // Changes run one after the other, so none is lost and each error belongs to its change.
    property var _changes: []

    function changeFragment(kind, paths, change, callback) {
        _changes.push(() => _change(kind, paths, change, ok => {
            callback(ok);
            _changes.shift();
            if (_changes.length > 0)
                _changes[0]();
        }));
        if (_changes.length === 1)
            _changes[0]();
    }

    function _change(kind, paths, change, callback) {
        readFragment(kind, paths, (data, exists, included) => {
            const previous = exists ? _fragmentText(kind, data) : "";
            let error;
            try {
                error = change(data);
            } catch (e) {
                error = String(e);
            }
            if (error) {
                ToastService.showError(_fragments[kind].failed, error);
                callback(false);
                return;
            }
            const text = _fragmentText(kind, data);
            if (text === previous) {
                callback(true);
                return;
            }
            _writeFile(paths.fragmentFiles[0], text, () => {
                if (!included) {
                    callback(true);
                    return;
                }
                _awaitReload(message => {
                    if (!message) {
                        callback(true);
                        return;
                    }
                    ToastService.showError(_fragments[kind].failed, message);
                    _writeFile(paths.fragmentFiles[0], previous, () => callback(false));
                });
            });
        });
    }

    // Calls back with "" once InfinityDesk has loaded the config, or with its error.
    property var _reloadWaiter: null

    function _awaitReload(callback) {
        _reloadWaiter = callback;
        reloadTimeout.restart();
    }

    function _finishReload(message) {
        const waiter = _reloadWaiter;
        _reloadWaiter = null;
        reloadTimeout.stop();
        if (waiter)
            waiter(message);
    }

    onConfigReloaded: _finishReload("")
    onConfigError: message => _finishReload(message || I18n.tr("Error in the InfinityDesk config"))

    // InfinityDesk looks for config changes once a second.
    Timer {
        id: reloadTimeout
        interval: 5000
        onTriggered: root._finishReload("")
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
