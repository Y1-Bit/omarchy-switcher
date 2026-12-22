import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import Quickshell.Wayland
import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Alt+Tab switcher. Hyprland binds drive it over IPC (next/prev on each Tab,
// commit when Alt is released), because a bind fires even when the overlay
// has not mapped yet; a quick tap would otherwise lose its key release.
Item {
  id: root

  property var shell: null
  property var manifest: null

  property bool opened: false
  property bool loaded: false
  property bool commitPending: false
  property int pendingSteps: 0
  property int selectedIndex: 0
  // [{ address, title, appId, width, height, minimized, toplevel }] most recent first.
  property var windows: []

  // Previews are window contents, so they exist only on a short lease that the
  // lock service renews by answering "false". Any other answer closes at once,
  // and a missing or late one lets the lease run out. The shell's own
  // sessionLocked is not used: third-party overlays always read false.
  property bool unlocked: false
  readonly property string shellCommand: Quickshell.env("OMARCHY_PATH") + "/bin/omarchy-shell"

  // Tiles shrink from the first height to the second before they wrap into rows.
  readonly property int maxPreviewHeight: Style.space(220)
  readonly property int minPreviewHeight: Style.space(120)
  readonly property int maxRows: 2
  // Bounds GPU memory: windows past this many (in recency order) show their icon, not a live capture.
  readonly property int maxPreviews: 12
  // Where omarchy-hyprland-window-minimize puts windows.
  readonly property string minimizedWorkspace: "special:minimized"
  readonly property int cellPadding: Style.space(8)
  readonly property var borderSpec: Border.surfaceSpec("menu", "border", Commons.Color.menu.border, Math.max(1, Style.space(2)))

  // The card stays within 80% of the screen's width and 60% of its height.
  readonly property var layout: layoutFor(windows,
    panel.width * 0.8 - card.contentLeftInset - card.contentRightInset,
    panel.height * 0.6 - card.contentTopInset - card.contentBottomInset)
  // The first row in view: the rows scroll once the selection is past the last one that shows.
  readonly property int topRow: Math.max(0, (layout.rowOf[selectedIndex] || 0) - layout.shownRows + 1)

  // Pure: order clients by focus history, skipping unmapped ones and special workspaces other than the minimized one.
  function ordered(clients) {
    return clients.filter(function(c) {
      var workspace = String(c.workspace ? c.workspace.name : "")
      return c.mapped !== false && (workspace.indexOf("special") !== 0 || workspace === root.minimizedWorkspace)
    }).sort(function(a, b) { return a.focusHistoryID - b.focusHistoryID })
  }

  // Tile measures at a preview height. The header and title shrink less than the preview, to stay readable.
  function tileScale(height) { return (height - root.minPreviewHeight) / (root.maxPreviewHeight - root.minPreviewHeight) }
  function headerHeightFor(height) { return Style.space(20 + 4 * root.tileScale(height)) }
  function cellHeightFor(height) { return root.headerHeightFor(height) + height + root.cellPadding * 3 }
  function previewWidthFor(w, height) {
    var widest = Style.space(470) * height / root.maxPreviewHeight
    return Math.round(Math.max(Style.space(120), Math.min(widest, height * w.width / w.height)))
  }

  // Pure: the largest preview height that keeps all tiles in one row of the
  // given size; at the smallest height they wrap, breaking where the Flow does.
  function layoutFor(list, maxWidth, maxHeight) {
    var gap = Style.spacing.md, height = root.maxPreviewHeight + 1, total
    do {
      height--
      total = -gap
      for (var i = 0; i < list.length; i++) total += root.previewWidthFor(list[i], height) + root.cellPadding * 2 + gap
    } while (height > root.minPreviewHeight && (total > maxWidth || root.cellHeightFor(height) > maxHeight))

    var rowOf = [], row = 0, x = 0, width = 0
    for (var j = 0; j < list.length; j++) {
      var cell = root.previewWidthFor(list[j], height) + root.cellPadding * 2
      if (x > 0 && x + gap + cell > maxWidth) { row++; x = 0 }
      x += (x > 0 ? gap : 0) + cell
      width = Math.max(width, x)
      rowOf.push(row)
    }
    var fitting = Math.floor((maxHeight + gap) / (root.cellHeightFor(height) + gap))
    return { previewHeight: height, width: width, rowOf: rowOf, rows: row + 1,
      shownRows: Math.max(1, Math.min(row + 1, root.maxRows, fitting)) }
  }

  function wrap(index, count) {
    return count > 0 ? ((index % count) + count) % count : 0
  }

  // Pure: where the steps taken so far land. The first window is the focused one
  // and is stepped over, unless nothing has focus, as on an empty workspace.
  function startIndex(steps, count, focused) {
    return root.wrap(steps > 0 && !focused ? steps - 1 : steps, count)
  }

  function toplevelFor(address) {
    var bare = String(address).replace(/^0x/, "")
    var values = Hyprland.toplevels.values
    for (var i = 0; i < values.length; i++) {
      if (String(values[i].address).replace(/^0x/, "") === bare) return values[i]
    }
    return null
  }

  function iconFor(appId) {
    var entry = DesktopEntries.heuristicLookup(appId)
    var themed = entry && entry.icon ? Quickshell.iconPath(entry.icon, true) : ""
    return themed.length > 0 ? themed : Quickshell.iconPath("application-x-executable", true)
  }

  function step(delta) {
    if (!root.opened) {
      root.opened = true
      root.loaded = false
      root.commitPending = false
      root.pendingSteps = delta
      root.windows = []
      clients.running = true
    } else if (root.loaded) {
      root.selectedIndex = root.wrap(root.selectedIndex + delta, root.windows.length)
    } else {
      root.pendingSteps += delta
    }
  }

  function load(text) {
    // A reply that arrives after closing belongs to a finished session.
    if (!root.opened) return
    // First line is the lock service's answer, then the focused window ("{}" for
    // none) and the window list, which hyprctl --batch parts with blank lines.
    var split = String(text).indexOf("\n")
    if (split < 0 || text.slice(0, split).trim() !== "false") { root.close(); return }
    var replies = text.slice(split + 1).split("\n\n\n")
    var list = []
    try {
      list = root.ordered(JSON.parse(replies[1])).map(function(c) {
        return {
          address: String(c.address),
          title: String(c.title || c.class || ""),
          appId: String(c.class || ""),
          width: Math.max(1, c.size[0]),
          height: Math.max(1, c.size[1]),
          minimized: !!c.workspace && c.workspace.name === root.minimizedWorkspace,
          toplevel: root.toplevelFor(c.address)
        }
      })
    } catch (e) { console.warn("switcher: bad hyprctl output", e) }
    // Nothing to show: close rather than wait behind an empty overlay.
    if (list.length === 0) { root.close(); return }
    root.windows = list
    root.selectedIndex = root.startIndex(root.pendingSteps, list.length, replies[0].trim() !== "{}")
    root.loaded = true
    // The answer above predates the list. Ask again before anything is shown,
    // and give that question the same deadline as every later one.
    lease.restart()
    lockCheck.running = true
  }

  // Every answer from the lock service while open: anything but "false" closes,
  // "false" renews the lease, and only then may a pending pick switch windows.
  function lockChecked(text) {
    if (!root.opened || !root.loaded) return
    if (String(text).trim() !== "false") { root.close(); return }
    root.unlocked = true
    lease.restart()
    if (root.commitPending) root.activate()
  }

  function commit() {
    if (!root.opened) return
    root.commitPending = true
    if (root.loaded) lockCheck.running = true
  }

  function activate() {
    var picked = root.windows[root.selectedIndex]
    root.close()
    if (!picked) return
    if (picked.minimized) root.restore(picked.address)
    else if (picked.toplevel && picked.toplevel.wayland) picked.toplevel.wayland.activate()
    // The address goes into a Lua expression, so only a plain hex one may pass.
    else if (/^0x[0-9a-f]+$/.test(picked.address)) Quickshell.execDetached(["hyprctl", "dispatch", "hl.dsp.focus({ window = \"address:" + picked.address + "\" })"])
  }

  // Pure: the dock's steps for a minimized window: back to the given workspace
  // without animating in, focused, on top; then animations on again. Both
  // values go into Lua expressions, so anything but a plain address and a
  // regular workspace id gives null.
  function restoreCommands(address, workspace) {
    if (!/^0x[0-9a-f]+$/.test(address) || !Number.isInteger(workspace) || workspace < 1) return null
    var target = "window = \"address:" + address + "\""
    return {
      restore: [
        "hl.dsp.window.set_prop({ prop = \"no_anim\", value = \"1\", " + target + " })",
        "hl.dsp.window.move({ workspace = \"" + workspace + "\", " + target + " })",
        "hl.dsp.focus({ " + target + " })",
        "hl.dsp.window.alter_zorder({ mode = \"top\", " + target + " })"
      ].map(function(d) { return "dispatch " + d }).join(" ; "),
      settle: "hl.dsp.window.set_prop({ prop = \"no_anim\", value = \"unset\", " + target + " })"
    }
  }

  // A process of its own rather than Hyprland.dispatch: it reaches Hyprland after
  // the closing overlay has let go of the keyboard, and outlives a shell restart.
  function restore(address) {
    var monitor = Hyprland.focusedMonitor
    var commands = root.restoreCommands(address, monitor && monitor.activeWorkspace ? monitor.activeWorkspace.id : -1)
    if (commands) Quickshell.execDetached(["sh", "-c", "hyprctl --batch \"$1\"; sleep 0.4; hyprctl dispatch \"$2\"", "sh", commands.restore, commands.settle])
  }

  function open(payloadJson) { root.step(1) }
  // Closing drops the window list too, so no capture outlives the overlay.
  function close() {
    root.opened = false
    root.unlocked = false
    root.loaded = false
    root.commitPending = false
    root.pendingSteps = 0
    root.windows = []
    lease.stop()
    clients.running = false
    lockCheck.running = false
  }

  Process {
    id: clients
    command: ["sh", "-c", "\"$1\" lock isLocked && hyprctl --batch \"j/activewindow ; j/clients\"", "sh", root.shellCommand]
    stdout: StdioCollector { onStreamFinished: root.load(text) }
  }

  Process {
    id: lockCheck
    command: [root.shellCommand, "lock", "isLocked"]
    stdout: StdioCollector { onStreamFinished: root.lockChecked(text) }
  }

  // The lock service has no change signal a plugin can subscribe to, so ask while open.
  Timer {
    interval: 250
    repeat: true
    running: root.opened && root.loaded
    onTriggered: lockCheck.running = true
  }

  // How long one "unlocked" answer is good for. A stalled or failed question
  // never renews it, so the switcher closes instead of trusting an old answer.
  Timer {
    id: lease
    interval: 750
    onTriggered: root.close()
  }

  // If the window list never arrives, give the keyboard back instead of waiting forever.
  Timer {
    interval: 2000
    running: root.opened && !root.loaded
    onTriggered: root.close()
  }

  ShellIpc {
    target: "io.github.y1-bit.window-switcher"
    function next(): void { root.step(1) }
    function prev(): void { root.step(-1) }
    function commit(): void { root.commit() }
    function cancel(): void { root.close() }
  }

  Component.onCompleted: {
    // Self-check of the ordering, wrap, layout and restore logic.
    var o = root.ordered([
      { address: "b", focusHistoryID: 1, workspace: { name: "1" } },
      { address: "m", focusHistoryID: 3, workspace: { name: "special:minimized" } },
      { address: "s", focusHistoryID: 0, workspace: { name: "special:scratchpad" } },
      { address: "a", focusHistoryID: 0, workspace: { name: "2" } },
      { address: "u", focusHistoryID: 2, mapped: false, workspace: { name: "1" } }
    ])
    console.assert(o.map(function(c) { return c.address }).join() === "a,b,m", "switcher: ordering")
    console.assert(root.wrap(-1, 3) === 2 && root.wrap(3, 3) === 0 && root.wrap(1, 0) === 0, "switcher: wrap")
    console.assert(root.startIndex(1, 3, true) === 1 && root.startIndex(-1, 3, true) === 2 && root.startIndex(1, 1, true) === 0
      && root.startIndex(1, 3, false) === 0 && root.startIndex(2, 3, false) === 1 && root.startIndex(-1, 3, false) === 2, "switcher: start index")

    var many = [], low = root.minPreviewHeight, cell = root.cellHeightFor(low)
    for (var i = 0; i < 40; i++) many.push({ width: 1600, height: 900 })
    var tenWide = root.layoutFor(many.slice(0, 10), 1e6, 1e6).width / 2
    var one = root.layoutFor(many.slice(0, 1), 1e6, 1e6)
    console.assert(one.previewHeight === root.maxPreviewHeight && one.rows === 1 && one.shownRows === 1, "switcher: full-size row")
    var shrunk = root.layoutFor(many.slice(0, 10), tenWide * 1.5, 1e6)
    console.assert(shrunk.rows === 1 && shrunk.previewHeight > low && shrunk.previewHeight < root.maxPreviewHeight
      && shrunk.width <= tenWide * 1.5, "switcher: shrink before wrapping")
    var wrapped = root.layoutFor(many, tenWide, 1e6)
    console.assert(wrapped.previewHeight === low && wrapped.rows > 2 && wrapped.shownRows === 2 && wrapped.rowOf[0] === 0
      && wrapped.rowOf[39] === wrapped.rows - 1 && wrapped.width <= tenWide, "switcher: wrap at the smallest size")
    console.assert(root.layoutFor(many, tenWide, cell).shownRows === 1, "switcher: height limit")
    console.assert(root.layoutFor([], 100, 100).rows === 1, "switcher: empty layout")

    var commands = root.restoreCommands("0x5f", 3)
    console.assert(commands.restore.split(" ; ").length === 4 && commands.restore.indexOf("workspace = \"3\"") > 0, "switcher: restore")
    console.assert(!root.restoreCommands("0x5f\"", 3) && !root.restoreCommands("0x5f", -98)
      && !root.restoreCommands("0x5f", "3"), "switcher: restore validation")
  }

  OverlayWindow {
    id: panel
    shown: root.opened && root.unlocked
    WlrLayershell.namespace: "omarchy-switcher"

    MouseArea { anchors.fill: parent; onClicked: root.close() }

    Item {
      anchors.fill: parent
      focus: true
      Keys.onPressed: function(event) {
        if (event.key === Qt.Key_Escape) root.close()
        else if (Util.readingKey(event) === Qt.Key_Left) root.step(-1)
        else if (Util.readingKey(event) === Qt.Key_Right) root.step(1)
        else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) root.commit()
        else return
        event.accepted = true
      }
    }

    BorderSurface {
      id: card
      visible: root.loaded && root.windows.length > 0
      anchors.centerIn: parent
      width: rows.width + contentLeftInset + contentRightInset
      height: rows.height + contentTopInset + contentBottomInset
      radius: Style.cornerRadius
      color: Commons.Color.menu.background
      borderSpec: root.borderSpec
      padding: Style.spacing.panelPadding

      MouseArea { anchors.fill: parent; onClicked: {} }

      // The rows in view; any others wait above and below, scrolled to by the selection.
      Item {
        id: rows
        readonly property real rowStep: root.cellHeightFor(root.layout.previewHeight) + flow.spacing
        x: card.contentLeftInset
        y: card.contentTopInset
        width: root.layout.width
        height: rowStep * root.layout.shownRows - flow.spacing
        clip: true

        Flow {
          id: flow
          y: -root.topRow * rows.rowStep
          width: parent.width
          spacing: Style.spacing.md

          Repeater {
            model: root.windows

            delegate: Rectangle {
              id: cell
              required property int index
              required property var modelData

              readonly property bool selected: index === root.selectedIndex
              readonly property bool live: index < root.maxPreviews
              // A minimized window whose capture gives nothing shows its icon too.
              readonly property bool showIcon: !live || (modelData.minimized && !view.hasContent)
              readonly property int previewHeight: root.layout.previewHeight
              readonly property int previewWidth: root.previewWidthFor(modelData, previewHeight)
              readonly property int headerHeight: root.headerHeightFor(previewHeight)

              width: previewWidth + root.cellPadding * 2
              height: root.cellHeightFor(previewHeight)
              radius: Style.cornerRadius
              color: selected ? Commons.Color.menu.selectedBackground : "transparent"
              border.width: Math.max(1, Style.space(2))
              border.color: selected ? Commons.Color.menu.selectedText : "transparent"

              Image {
                id: icon
                x: root.cellPadding
                y: root.cellPadding
                width: cell.headerHeight
                height: cell.headerHeight
                sourceSize.width: width
                sourceSize.height: height
                source: root.iconFor(cell.modelData.appId)
                asynchronous: true
              }

              Text {
                textFormat: Text.PlainText
                anchors.left: icon.right
                anchors.leftMargin: Style.space(6)
                anchors.right: parent.right
                anchors.rightMargin: root.cellPadding
                anchors.verticalCenter: icon.verticalCenter
                text: cell.modelData.title
                color: cell.selected ? Commons.Color.menu.selectedText : Commons.Color.menu.text
                font.family: Style.font.menuFamily
                font.pixelSize: Style.font.body + Math.round(2 * root.tileScale(cell.previewHeight))
                elide: Text.ElideRight
              }

              // Letterbox box: the live capture keeps the window's own aspect.
              Item {
                x: root.cellPadding
                y: cell.headerHeight + root.cellPadding * 2
                width: cell.previewWidth
                height: cell.previewHeight
                opacity: cell.modelData.minimized ? 0.65 : 1
                // The capture writes its own alpha; a layer keeps it from punching through the card.
                layer.enabled: true

                // Opaque backing, so a translucent window does not show the desktop through.
                Rectangle { anchors.fill: view; color: Commons.Color.background }

                ScreencopyView {
                  id: view
                  anchors.centerIn: parent
                  readonly property real fit: Math.min(parent.width / cell.modelData.width, parent.height / cell.modelData.height)
                  width: Math.round(cell.modelData.width * fit)
                  height: Math.round(cell.modelData.height * fit)
                  captureSource: root.opened && root.unlocked && cell.live && !retrying && cell.modelData.toplevel ? cell.modelData.toplevel.wayland : null
                  // Hyprland fails a frame whose window changed size since it was announced, as in any
                  // open or tiling animation, and the view then stays empty. Setting the source again restarts it.
                  property bool retrying: false
                  Timer {
                    interval: 250
                    repeat: true
                    running: view.captureSource !== null && !view.hasContent
                    onTriggered: { view.retrying = true; view.retrying = false }
                  }
                  live: true
                  paintCursor: false
                  visible: cell.live
                  // Downscaling a full-size window in one bilinear step drops pixels; mipmaps keep small text legible.
                  // The texture is capped at three times the tile, never the full window.
                  layer.enabled: cell.live
                  layer.mipmap: true
                  layer.smooth: true
                  layer.textureSize: Qt.size(Math.min(cell.modelData.width, width * 3), Math.min(cell.modelData.height, height * 3))
                }
              }

              Image {
                visible: cell.showIcon
                opacity: view.parent.opacity
                anchors.centerIn: view.parent
                width: Style.space(64)
                height: width
                sourceSize.width: width
                sourceSize.height: height
                source: !cell.showIcon ? "" : root.iconFor(cell.modelData.appId)
                asynchronous: true
              }

              // Marks a minimized window: the title bar's minimize sign, at full strength over the dimmed
              // preview, or on the corner of the icon where there is no preview.
              Rectangle {
                visible: cell.modelData.minimized
                anchors.centerIn: view.parent
                anchors.horizontalCenterOffset: cell.showIcon ? Style.space(28) : 0
                anchors.verticalCenterOffset: anchors.horizontalCenterOffset
                width: cell.showIcon ? Style.space(40) : Math.round(cell.previewHeight * 0.4)
                height: width
                radius: width / 2
                color: Commons.Color.menu.text
                border.width: Math.max(1, Style.space(2))
                border.color: Commons.Color.menu.background

                Rectangle {
                  anchors.centerIn: parent
                  width: Math.round(parent.width * 0.5)
                  height: Math.round(parent.width * 0.12)
                  color: Commons.Color.menu.background
                }
              }

              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: { root.selectedIndex = cell.index; root.commit() }
              }
            }
          }
        }
      }

      // Shows that there are more rows, and which ones are in view.
      Rectangle {
        visible: root.layout.rows > root.layout.shownRows
        anchors.right: parent.right
        anchors.rightMargin: Math.round((card.contentRightInset - width) / 2)
        y: rows.y + rows.height * root.topRow / root.layout.rows
        width: Style.space(4)
        height: rows.height * root.layout.shownRows / root.layout.rows
        radius: width / 2
        color: Commons.Color.menu.selectedText
      }
    }
  }
}
