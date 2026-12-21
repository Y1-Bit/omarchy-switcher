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
  // [{ address, title, appId, width, height, toplevel }] most recent first.
  property var windows: []

  // Previews are window contents, so they exist only on a short lease that the
  // lock service renews by answering "false". Any other answer closes at once,
  // and a missing or late one lets the lease run out. The shell's own
  // sessionLocked is not used: third-party overlays always read false.
  property bool unlocked: false
  readonly property string shellCommand: Quickshell.env("OMARCHY_PATH") + "/bin/omarchy-shell"

  readonly property int previewHeight: Style.space(220)
  // Bounds GPU memory: windows past this many (in recency order) show their icon, not a live capture.
  readonly property int maxPreviews: 12
  readonly property int headerHeight: Style.space(24)
  readonly property int cellPadding: Style.space(8)
  readonly property var borderSpec: Border.surfaceSpec("menu", "border", Commons.Color.menu.border, Math.max(1, Style.space(2)))

  // Pure: order clients by focus history, skipping unmapped and special-workspace ones.
  function ordered(clients) {
    return clients.filter(function(c) {
      return c.mapped !== false && !(c.workspace && String(c.workspace.name).indexOf("special") === 0)
    }).sort(function(a, b) { return a.focusHistoryID - b.focusHistoryID })
  }

  function previewWidthFor(w) {
    return Math.max(Style.space(120), Math.min(Style.space(470), Math.round(root.previewHeight * w.width / w.height)))
  }

  // A Flow cannot size itself to its content and wrap at once, so the row width is summed here.
  readonly property real rowWidth: {
    var gap = Style.spacing.md, total = 0
    for (var i = 0; i < windows.length; i++) total += previewWidthFor(windows[i]) + cellPadding * 2 + (i ? gap : 0)
    return total
  }

  function wrap(index, count) {
    return count > 0 ? ((index % count) + count) % count : 0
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
    // First line is the lock service's answer, the rest is the window list.
    var split = String(text).indexOf("\n")
    if (split < 0 || text.slice(0, split).trim() !== "false") { root.close(); return }
    var list = []
    try {
      list = root.ordered(JSON.parse(text.slice(split + 1))).map(function(c) {
        return {
          address: String(c.address),
          title: String(c.title || c.class || ""),
          appId: String(c.class || ""),
          width: Math.max(1, c.size[0]),
          height: Math.max(1, c.size[1]),
          toplevel: root.toplevelFor(c.address)
        }
      })
    } catch (e) { console.warn("switcher: bad hyprctl output", e) }
    // Nothing to show: close rather than wait behind an empty overlay.
    if (list.length === 0) { root.close(); return }
    root.windows = list
    root.selectedIndex = root.wrap(root.pendingSteps, list.length)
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
    if (picked.toplevel && picked.toplevel.wayland) picked.toplevel.wayland.activate()
    // The address goes into a Lua expression, so only a plain hex one may pass.
    else if (/^0x[0-9a-f]+$/.test(picked.address)) Quickshell.execDetached(["hyprctl", "dispatch", "hl.dsp.focus({ window = \"address:" + picked.address + "\" })"])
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
    command: ["sh", "-c", "\"$1\" lock isLocked && hyprctl clients -j", "sh", root.shellCommand]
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
    // Self-check of the ordering and wrap logic.
    var o = root.ordered([
      { address: "b", focusHistoryID: 1, workspace: { name: "1" } },
      { address: "s", focusHistoryID: 0, workspace: { name: "special:minimized" } },
      { address: "a", focusHistoryID: 0, workspace: { name: "2" } },
      { address: "u", focusHistoryID: 2, mapped: false, workspace: { name: "1" } }
    ])
    console.assert(o.length === 2 && o[0].address === "a" && o[1].address === "b", "switcher: ordering")
    console.assert(root.wrap(-1, 3) === 2 && root.wrap(3, 3) === 0 && root.wrap(1, 0) === 0, "switcher: wrap")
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
      width: flow.width + contentLeftInset + contentRightInset
      height: flow.height + contentTopInset + contentBottomInset
      radius: Style.cornerRadius
      color: Commons.Color.menu.background
      borderSpec: root.borderSpec
      padding: Style.spacing.panelPadding

      MouseArea { anchors.fill: parent; onClicked: {} }

      Flow {
        id: flow
        x: card.contentLeftInset
        y: card.contentTopInset
        // Wrap into rows once the row would not fit the screen.
        width: Math.min(root.rowWidth, panel.width - Style.gapsOut * 4 - card.contentLeftInset - card.contentRightInset)
        spacing: Style.spacing.md

        Repeater {
          model: root.windows

          delegate: Rectangle {
            id: cell
            required property int index
            required property var modelData

            readonly property bool selected: index === root.selectedIndex
            readonly property bool live: index < root.maxPreviews
            readonly property int previewWidth: root.previewWidthFor(modelData)

            width: previewWidth + root.cellPadding * 2
            height: root.headerHeight + root.previewHeight + root.cellPadding * 3
            radius: Style.cornerRadius
            color: selected ? Commons.Color.menu.selectedBackground : "transparent"
            border.width: Math.max(1, Style.space(2))
            border.color: selected ? Commons.Color.menu.selectedText : "transparent"

            Image {
              id: icon
              x: root.cellPadding
              y: root.cellPadding
              width: root.headerHeight
              height: root.headerHeight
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
              font.pixelSize: Style.font.body + 2
              elide: Text.ElideRight
            }

            // Letterbox box: the live capture keeps the window's own aspect.
            Item {
              x: root.cellPadding
              y: root.headerHeight + root.cellPadding * 2
              width: cell.previewWidth
              height: root.previewHeight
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
                captureSource: root.opened && root.unlocked && cell.live && cell.modelData.toplevel ? cell.modelData.toplevel.wayland : null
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
              visible: !cell.live
              anchors.centerIn: view.parent
              width: Style.space(64)
              height: width
              sourceSize.width: width
              sourceSize.height: height
              source: cell.live ? "" : root.iconFor(cell.modelData.appId)
              asynchronous: true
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
  }
}
