import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "logic.js" as Logic

Item {
    id: root

    readonly property string shortAppId: "ewweberlin.quickswitch"

    property bool open: false
    property var windows: []
    property var groups: []
    property int selected: 0
    property bool sawKeyEvent: false
    property bool modsHeld: false
    property string pendingAddr: ""
    property real lastRefreshTime: 0

    // Hyprland bridge. The bindings in ~/.config/hypr/bindings.lua only route
    // SUPER+TAB here while quickswitch_loaded is set (otherwise the Omarchy
    // default "Next workspace" applies), and all in-switcher keys live in the
    // "quickswitch" submap, which is only active while the strip is open. That
    // keeps SUPER+Q/arrows untouched outside the switcher.
    readonly property string leaveSubmap:
        'if hl.get_current_submap() == "quickswitch" then hl.dispatch(hl.dsp.submap("reset")) end'

    function hlEval(code) { Quickshell.execDetached(["hyprctl", "eval", code]) }
    function announce() { hlEval('quickswitch_loaded = true; ' + leaveSubmap) }

    Component.onCompleted: announce()
    Component.onDestruction: hlEval('quickswitch_loaded = false; ' + leaveSubmap)

    onOpenChanged: {
        if (open) Hyprland.dispatch('hl.dsp.submap("quickswitch")')
        else hlEval(leaveSubmap)
    }

    function next() { if (windows.length) selected = (selected + 1) % windows.length }
    function prev() { if (windows.length) selected = (selected + windows.length - 1) % windows.length }

    function openSwitcher() {
        console.log("[task-switch] openSwitcher called")
        clientsProc.running = true
    }

    function close(doFocus) {
        if (!open) return
        const entry = (doFocus && windows.length) ? windows[selected] : null
        console.log("[task-switch] close focus=", doFocus, "sel=", selected, entry ? entry.cls : "-")
        open = false
        if (!entry) return
        pendingAddr = entry.address
        focusTimer.start()
    }

    Timer {
        id: focusTimer
        interval: 110
        onTriggered: {
            if (root.pendingAddr) {
                // Floating windows stay under their siblings on focus alone; raise the target too.
                Hyprland.dispatch('hl.dsp.focus({ window = "address:' + root.pendingAddr + '" })')
                Hyprland.dispatch('hl.dsp.window.bring_to_top({ window = "address:' + root.pendingAddr + '" })')
            }
            root.pendingAddr = ""
        }
    }

    // SUPER+Q quits the highlighted app but keeps the switcher open (SUPER is
    // still held). We close via the Lua dispatcher (matches Omarchy's own
    // close-all helper) and then re-fetch the window list so the closed window
    // disappears; focus is only switched on SUPER release.
    function quitSelected() {
        const entry = windows.length ? windows[selected] : null
        if (!entry || !entry.address) return
        const addr = entry.address
        console.log("[task-switch] quitSelected addr=", addr, "cls=", entry.cls)
        root.lastRefreshTime = Date.now()
        quitProc.command = ["hyprctl", "dispatch",
            'hl.dsp.window.close({ window = "address:' + addr + '" })']
        quitProc.running = true
    }

    Process {
        id: quitProc
        stdout: StdioCollector { onStreamFinished: console.log("[task-switch] quit stdout:", text.trim()) }
        stderr: StdioCollector { onStreamFinished: console.log("[task-switch] quit stderr:", text.trim()) }
        onExited: {
            console.log("[task-switch] quitProc exited code=", exitCode)
            refreshAfterQuit.running = true
        }
    }

    // Keep the overlay mounted (open stays true) and refresh the list.
    Timer {
        id: refreshAfterQuit
        interval: 220
        onTriggered: {
            if (root.open) root.openSwitcher()
        }
    }

    // Keep the Qt-side toplevel model in sync with the compositor so that
    // reloaded/reopened windows map to a current (fresh) wayland handle. Without
    // a refresh, Hyprland.toplevels still holds the sealed toplevel of the
    // pre-reload window, so its new address isn't found and the preview reuses
    // a stale (dead) handle.
    Connections {
        target: Hyprland
        function onRawEvent(event) {
            switch (event.name) {
            case "configreloaded":
                // A config reload recreates the Lua state; re-announce.
                root.announce()
                break
            case "openwindow":
            case "closewindow":
            case "changefloatingmode":
            case "movewindow":
                Hyprland.refreshToplevels()
                break
            }
        }
    }

    GlobalShortcut {
        appid: root.shortAppId
        name: "next"
        onPressed: {
            if (root.open) {
                root.sawKeyEvent = true
                root.modsHeld = true
                root.next()
            } else {
                root.openSwitcher()
            }
        }
    }

    // In-switcher keys. These are bound only inside the "quickswitch" submap
    // (see bindings.lua), so they never shadow the normal SUPER bindings.
    function stepFromKey(forward) {
        if (!root.open) return
        root.sawKeyEvent = true
        root.modsHeld = true
        if (forward) root.next(); else root.prev()
    }

    GlobalShortcut { appid: root.shortAppId; name: "prev"; onPressed: root.stepFromKey(false) }
    GlobalShortcut { appid: root.shortAppId; name: "focus-left"; onPressed: root.stepFromKey(false) }
    GlobalShortcut { appid: root.shortAppId; name: "focus-up"; onPressed: root.stepFromKey(false) }
    GlobalShortcut { appid: root.shortAppId; name: "focus-right"; onPressed: root.stepFromKey(true) }
    GlobalShortcut { appid: root.shortAppId; name: "focus-down"; onPressed: root.stepFromKey(true) }

    // SUPER+Q inside the switcher. As a SUPER-bound shortcut it cannot fire
    // from a plain Q press, and the user's global SUPER+Q (close focused
    // window) is inactive while the submap is on.
    GlobalShortcut {
        appid: root.shortAppId
        name: "quit"
        onPressed: if (root.open) root.quitSelected()
    }

    GlobalShortcut {
        appid: root.shortAppId
        name: "cancel"
        onPressed: root.close(false)
    }

    Process {
        id: clientsProc
        command: ["hyprctl", "-j", "clients"]
        stdout: StdioCollector {
            onStreamFinished: {
                let clients = []
                try { clients = JSON.parse(text) } catch (e) { return }
                fillWindows(clients)
            }
        }
    }

    function fillWindows(clients) {
        console.log("[task-switch] fillWindows called, n=", Array.isArray(clients) ? clients.length : "not-array")
        if (!Array.isArray(clients)) return
        const ordered = Logic.orderClients(clients)
        if (!ordered.length) return

        const byAddr = {}
        for (const tl of (Hyprland.toplevels.values || [])) {
            const ipc = tl.lastIpcObject
            if (ipc && ipc.address) byAddr[ipc.address] = tl
        }

        const cache = {}
        for (const w of root.windows) cache[w.address] = w

        const records = []
        for (const c of ordered) {
            const addr = c.address
            const tl = byAddr[addr]
            const prev = cache[addr]
            const rec = prev && !prev.dead ? prev : {
                address: addr,
                cls: c.class || c.initialClass || "",
                title: c.title || "-",
                workspaceId: c.workspace ? c.workspace.id : -1,
                workspaceName: c.workspace ? c.workspace.name : "-",
                fhid: c.focusHistoryID === undefined ? 0 : c.focusHistoryID,
                dead: false,
                handle: null
            }
            rec.title = c.title || "-"
            rec.cls = c.class || c.initialClass || ""
            // Never screencopy password managers, auth prompts or private
            // browsing windows; they fall back to the app icon.
            rec.sensitive = Logic.isSensitive(rec.cls, rec.title)
                || Logic.isSensitive(c.initialClass, c.initialTitle)
            rec.handle = (tl && !rec.sensitive) ? tl.wayland : null
            rec.workspaceId = c.workspace ? c.workspace.id : rec.workspaceId
            rec.workspaceName = c.workspace ? c.workspace.name : rec.workspaceName
            records.push(rec)
        }

        root.windows = records
        root.groups = Logic.groupByWorkspace(ordered)
        root.selected = 0
        root.sawKeyEvent = false
        root.modsHeld = false
        root.open = true
    }

    function iconPathFor(cls, title) {
        return Logic.iconPathFor(DesktopEntries, Quickshell, cls, title)
    }

    LazyLoader {
        id: loader
        active: root.open
        PanelWindow {
            id: panel

                property bool mouseInside: true
                property bool hoverArmed: false
                property point initialPos: Qt.point(-1, -1)

                WlrLayershell.layer: WlrLayer.Overlay
                WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive
                WlrLayershell.namespace: root.shortAppId
                exclusionMode: ExclusionMode.Ignore
                color: "transparent"
                anchors { top: true; bottom: true; left: true; right: true }

                // Show the overlay only once SUPER is held for a moment, so a
                // quick SUPER+TAB tap switches straight to the previous app
                // without a flash (macOS Cmd+Tab behavior). The surface is
                // mapped right away, so the keyboard grab is active anyway.
                property bool shown: false
                Timer {
                    interval: 150
                    running: true
                    onTriggered: panel.shown = true
                }

                // A strip appearing under a resting pointer gets a synthetic
                // hover enter; that must not override the MRU selection. Hover
                // only counts after the pointer has actually moved.
                onHoverArmedChanged: if (hoverArmed) mouseInside = stripHover.hovered

                function trackPointer(p) {
                    if (hoverArmed) return
                    if (initialPos.x < 0) initialPos = Qt.point(p.x, p.y)
                    else if (Math.abs(p.x - initialPos.x) + Math.abs(p.y - initialPos.y) > 4) hoverArmed = true
                }

                function activate() { root.close(panel.mouseInside) }

                Timer {
                    id: noKeyTimer
                    interval: 150
                    repeat: true
                    running: true
                    // Poll SUPER for as long as the strip is open (not just
                    // until the first key event), so a missed release event
                    // can never leave the exclusive keyboard grab stuck. A
                    // failing hyprctl also closes the strip.
                    onTriggered: {
                        if (root.sawKeyEvent && !root.modsHeld) panel.activate()
                        else modCheck.running = true
                    }
                }

                Process {
                    id: modCheck
                    command: ["hyprctl", "eval",
                        'error(tostring(hl.is_key_down("Super_L") or hl.is_key_down("Super_R")))']
                    stdout: StdioCollector {
                        onStreamFinished: {
                            if (!root.open) return
                            if (Date.now() - root.lastRefreshTime < 300) return
                            if (!text.trim().endsWith("true"))
                                panel.activate()
                        }
                    }
                }

                Rectangle {
                    anchors.fill: parent
                    color: Commons.Color.menu.scrim
                    opacity: panel.shown ? 1 : 0

                    HoverHandler {
                        onPointChanged: panel.trackPointer(point.scenePosition)
                    }
                }

                // Clicking empty space dismisses without switching focus.
                MouseArea {
                    anchors.fill: parent
                    enabled: panel.shown
                    onClicked: root.close(false)
                }

                // Centered horizontal strip (macOS app-switcher style).
                Item {
                    id: stripWrap
                    anchors.centerIn: parent
                    width: strip.width
                    height: strip.height
                    focus: true
                    opacity: panel.shown ? 1 : 0
                    Keys.priority: Keys.BeforeItem

                    BorderSurface {
                        id: stripBg
                        anchors.fill: strip
                        radius: Style.cornerRadius
                        color: Commons.Color.popups.background
                        borderSpec: Border.surfaceSpec("popups", "border", Commons.Color.popups.border, 2)
                    }

                    Flow {
                        id: strip
                        anchors.centerIn: parent
                        padding: Style.spacing.panelPadding
                        spacing: Style.spacing.panelPadding
                        z: 2

                        readonly property real contentWidth: {
                            const n = root.windows.length
                            if (!n) return 0
                            const spacing = Style.spacing.panelPadding
                            const cardW = 180
                            const maxCards = Math.floor((panel.width * 0.85 - 2 * padding + spacing) / (cardW + spacing))
                            return 2 * padding + Math.min(n, maxCards) * cardW + Math.max(0, Math.min(n, maxCards) - 1) * spacing
                        }
                        width: contentWidth

                        Repeater {
                            model: root.windows

                            delegate: Item {
                                required property int index
                                readonly property var win: root.windows[index]
                                readonly property bool isSelected: root.selected === index
                                readonly property bool hovered: hover.hovered && panel.hoverArmed
                                // Also fires when hover gets armed while the
                                // pointer already rests on this card.
                                onHoveredChanged: if (hovered) root.selected = index

                                width: 180
                                height: 130

                                scale: (isSelected || hovered) ? 1.05 : 1.0
                                opacity: isSelected ? 1.0 : 0.85
                                transformOrigin: Item.Center

                                Behavior on scale {
                                    NumberAnimation { duration: 90; easing.type: Easing.OutQuad }
                                }
                                Behavior on opacity {
                                    NumberAnimation { duration: 90; easing.type: Easing.OutQuad }
                                }

                                BorderSurface {
                                    id: frame
                                    anchors.fill: parent
                                    radius: Style.cornerRadius
                                    color: Commons.Color.popups.background
                                    clip: true
                                    borderSpec: Border.surfaceSpec(
                                        "popups", "border",
                                        isSelected || hovered ? Commons.Color.menu.selectedBorder : Commons.Color.popups.border,
                                        2)

                                    // Omarchy selection/hover affordance: a subtle
                                    // fill highlight instead of a hard-coded border.
                                    Rectangle {
                                        anchors.fill: parent
                                        visible: isSelected || hovered
                                        color: Commons.Color.menu.selectedBackground
                                    }

                                    // Snapshot taken while the switcher opens. The
                                    // screencopy recording context takes a moment to
                                    // establish, and its first delivered buffer is
                                    // often empty/uninitialized. So: keep requesting
                                    // frames while open, and once the first content
                                    // frame arrives keep grabbing a short "settle"
                                    // burst so a real (populated) frame replaces the
                                    // blank one, then freeze. Cards are recreated
                                    // fresh on every open (the panel is torn down when
                                    // closed), so there is no cache across opens.
                                    ScreencopyView {
                                        id: thumb
                                        anchors.fill: parent
                                        anchors.margins: 2
                                        z: 3
                                        captureSource: win ? win.handle : null
                                        live: false
                                        paintCursor: false
                                        visible: win && win.handle && hasContent

                                        // Whether a real snapshot has been frozen for
                                        // this open. Reset automatically because the
                                        // card is recreated fresh on each open.
                                        property bool frozen: false
                                        property int settleTicks: 0

                                        // Grab a frame as soon as a source is set
                                        // (kicks off context setup immediately).
                                        onCaptureSourceChanged: {
                                            if (thumb.captureSource) {
                                                thumb.captureFrame()
                                                thumb.settleTicks = 0
                                                thumb.frozen = false
                                            }
                                        }

                                        // Runs whenever the switcher is open and a
                                        // source exists — driver via a bound
                                        // `running`, so a freshly-added window whose
                                        // onCaptureSourceChanged may not fire still
                                        // gets captured. Stops after a settle burst
                                        // once real content is present.
                                        Timer {
                                            id: grabber
                                            interval: 90
                                            repeat: true
                                            running: root.open && !!thumb.captureSource && !thumb.frozen
                                            onTriggered: {
                                                thumb.captureFrame()
                                                if (thumb.hasContent) {
                                                    thumb.settleTicks += 1
                                                    if (thumb.settleTicks >= 4) {
                                                        thumb.frozen = true
                                                        thumb.settleTicks = 0
                                                    }
                                                }
                                            }
                                        }
                                    }

                                    // Fallback while content loads / when a window
                                    // can't be captured: dim area + centered icon.
                                    Rectangle {
                                        anchors.fill: parent
                                        color: Qt.alpha(Commons.Color.foreground, 0.05)
                                    }

                                    Rectangle {
                                        id: captureFallback
                                        anchors.fill: parent
                                        visible: !thumb.visible
                                        color: Commons.Color.popups.background

                                        Image {
                                            anchors.centerIn: parent
                                            width: 64
                                            height: 64
                                            sourceSize.width: 64
                                            sourceSize.height: 64
                                            fillMode: Image.PreserveAspectFit
                                            source: win ? root.iconPathFor(win.cls, win.title) : ""
                                        }
                                    }

                                    Rectangle {
                                        id: iconBadge
                                        anchors.left: parent.left
                                        anchors.top: parent.top
                                        anchors.margins: Style.spacing.md
                                        width: 56
                                        height: 56
                                        radius: Style.cornerRadius
                                        color: "transparent"
                                        z: 4

                                        Image {
                                            anchors.fill: parent
                                            anchors.margins: 4
                                            sourceSize.width: 48
                                            sourceSize.height: 48
                                            fillMode: Image.PreserveAspectFit
                                            source: win ? root.iconPathFor(win.cls, win.title) : ""
                                        }
                                    }
                                }

                                HoverHandler {
                                    id: hover
                                    onPointChanged: panel.trackPointer(point.scenePosition)
                                }

                                TapHandler {
                                    enabled: panel.shown
                                    onTapped: {
                                        root.selected = index
                                        root.close(true)
                                    }
                                }
                            }
                        }
                    }

                    Text {
                        id: titleLabel
                        anchors.horizontalCenter: strip.horizontalCenter
                        anchors.top: strip.bottom
                        anchors.topMargin: Style.spacing.xl
                        width: Math.min(strip.width, 640)
                        maximumLineCount: 1
                        elide: Text.ElideRight
                        horizontalAlignment: Text.AlignHCenter
                        textFormat: Text.PlainText
                        text: root.windows.length ? root.windows[root.selected].title : ""
                        color: Commons.Color.popups.text
                        font.family: Style.font.family
                        font.pixelSize: Style.font.body
                        font.weight: Font.DemiBold
                    }

                    // Keyboard navigation. The exclusive keyboard grab keeps
                    // keyboard events flowing here while SUPER is held. Any key
                    // reaching here means SUPER is still held (otherwise the
                    // release/noKeyTimer path would have already closed it), so
                    // mark the modifier as held for every key press.
                    Keys.onPressed: (event) => {
                        root.sawKeyEvent = true
                        root.modsHeld = true
                        if (event.key === Qt.Key_Escape) {
                            root.close(false)
                            event.accepted = true
                            return
                        }
                        if (event.key === Qt.Key_Tab || event.key === Qt.Key_Right || event.key === Qt.Key_Down) {
                            root.next()
                            event.accepted = true
                        } else if (event.key === Qt.Key_Backtab || event.key === Qt.Key_Left || event.key === Qt.Key_Up) {
                            root.prev()
                            event.accepted = true
                        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                            panel.activate()
                            event.accepted = true
                        }
                    }

                    Keys.onReleased: (event) => {
                        root.sawKeyEvent = true
                        const superReleasing = event.key === Qt.Key_Meta
                            || event.key === Qt.Key_Super_L || event.key === Qt.Key_Super_R
                        // event.modifiers is NOT reliably set through the
                        // exclusive grab (see the onPressed handler), so it
                        // must not gate closing. Releasing a non-SUPER key
                        // (Q, TAB, arrows) while the grab is active means
                        // SUPER is still held — keep the switcher open. Only
                        // an actual SUPER key release closes it.
                        if (superReleasing) {
                            // Closing a window can briefly disrupt the keyboard
                            // grab and deliver a synthetic SUPER release; ignore
                            // it right after a quit so the strip survives.
                            if (Date.now() - root.lastRefreshTime < 200) return
                            root.modsHeld = false
                            panel.activate()
                        } else {
                            root.modsHeld = true
                        }
                    }

                    HoverHandler {
                        id: stripHover
                        onPointChanged: panel.trackPointer(point.scenePosition)
                        onHoveredChanged: if (panel.hoverArmed) panel.mouseInside = hovered
                    }

                    Component.onCompleted: forceActiveFocus()
                }
            }
    }
}
