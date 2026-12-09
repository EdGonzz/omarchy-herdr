import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Panel {
  id: root

  moduleName: "io.github.fabean.herdr"
  ipcTarget: "io.github.fabean.herdr"

  readonly property color foreground: bar ? bar.barForeground : Commons.Color.foreground
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.4)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  readonly property string pluginDir: (Quickshell.env("HOME") || "") + "/.config/omarchy/plugins/io.github.fabean.herdr"
  readonly property string stateCommand: pluginDir + "/state.sh"
  readonly property string focusCommand: pluginDir + "/focus-agent.sh"
  readonly property string blockedSoundPath: pluginDir + "/assets/herdr-blocked.mp3"
  readonly property string doneSoundPath: pluginDir + "/assets/herdr-done.mp3"
  readonly property int reminderIntervalMs: 5 * 60 * 1000
  readonly property int startupGraceMs: 15 * 1000
  readonly property string themeColorsPath: (Quickshell.env("HOME") || "") + "/.local/state/omarchy/current/theme/colors.toml"
  property color runningColor: Commons.Color.accent

  property var state: ({
    online: false,
    total: 0,
    working: 0,
    blocked: 0,
    errors: 0,
    done: 0,
    idle: 0,
    unknown: 0,
    remoteEnabled: false,
    reminder: {
      sound: null,
      attention: {},
      acknowledged: {}
    },
    agents: []
  })
  property bool refreshing: false
  property int selectedIndex: -1
  // Kept current by the poll so elapsed labels re-evaluate even when the state is unchanged.
  property double nowMs: Date.now()
  property bool reminderReady: false
  property var acknowledgedAttention: ({})
  property string pendingReminderSound: ""
  property int ackGeneration: 0
  property int pollAckGeneration: 0
  property bool repollNeeded: false

  readonly property bool online: state && state.online === true
  readonly property int total: Number(state.total || 0)
  readonly property int working: Number(state.working || 0)
  readonly property int blocked: Number(state.blocked || 0)
  readonly property int errors: Number(state.errors || 0)
  readonly property int attentionCount: blocked + errors
  readonly property int activeCount: working + attentionCount
  readonly property var agents: state && Array.isArray(state.agents) ? state.agents : []
  readonly property bool remoteEnabled: state && state.remoteEnabled === true
  readonly property color statusColor: attentionCount > 0 ? urgent : (working > 0 ? runningColor : foreground)
  readonly property string barText: {
    if (!online) return "󰔫 ×"
    if (attentionCount > 0) return "󰔫 " + attentionCount
    if (working > 0) return "󰔫 " + working
    return "󰔫 " + total
  }

  visible: true
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  function cloneAttentionMap(source) {
    var copy = ({})
    if (!source || typeof source !== "object") return copy
    for (var key in source) {
      var entry = source[key]
      if (!entry || typeof entry !== "object") continue
      copy[key] = {
        status: String(entry.status || ""),
        statusMs: typeof entry.statusMs === "number" ? entry.statusMs : null
      }
    }
    return copy
  }

  function currentAttention() {
    return state && state.reminder && state.reminder.attention
      ? cloneAttentionMap(state.reminder.attention)
      : ({})
  }

  function isPrimaryReminderInstance() {
    if (!bar || typeof bar.moduleWidgets !== "function") return true
    var items = bar.moduleWidgets(moduleName)
    return !items || items.length === 0 || items[0] === root
  }

  function anyPanelOpened() {
    if (opened) return true
    if (!bar || typeof bar.moduleWidgets !== "function") return false
    var items = bar.moduleWidgets(moduleName)
    if (!items) return false
    for (var i = 0; i < items.length; i++) {
      if (items[i] && items[i].opened) return true
    }
    return false
  }

  function syncReminderTimer() {
    var shouldRun = reminderReady && !opened && pendingReminderSound !== ""
    if (shouldRun) {
      if (!reminderTimer.running) reminderTimer.start()
    } else if (reminderTimer.running) {
      reminderTimer.stop()
    }
  }

  function acknowledgeReminder(snapshot) {
    acknowledgedAttention = cloneAttentionMap(snapshot !== undefined ? snapshot : currentAttention())
    pendingReminderSound = ""
    ackGeneration += 1
    reminderTimer.stop()
  }

  function broadcastAcknowledge(snapshot) {
    var items = bar && typeof bar.moduleWidgets === "function"
      ? bar.moduleWidgets(moduleName) : [root]
    if (!items || items.length === 0) items = [root]
    for (var i = 0; i < items.length; i++) {
      if (items[i] && typeof items[i].acknowledgeReminder === "function") {
        items[i].acknowledgeReminder(snapshot)
      }
    }
  }

  function playReminderSound() {
    if (!reminderReady || anyPanelOpened() || !isPrimaryReminderInstance()) return
    var sound = pendingReminderSound
    if (sound !== "blocked" && sound !== "done") return
    if (soundProcess.running) return
    var soundFile = sound === "blocked" ? blockedSoundPath : doneSoundPath
    soundProcess.command = ["pw-play", "--media-role", "Notification", soundFile]
    soundProcess.running = true
  }

  function parseState(raw) {
    try {
      var parsed = JSON.parse(String(raw || ""))
      if (parsed && typeof parsed === "object") {
        nowMs = Date.now()
        var reminder = parsed.reminder && typeof parsed.reminder === "object" ? parsed.reminder : null
        state = parsed
        if (selectedIndex >= agents.length) selectedIndex = agents.length - 1
        if (opened) {
          broadcastAcknowledge(reminder && reminder.attention ? reminder.attention : ({}))
        } else if (pollAckGeneration === ackGeneration) {
          acknowledgedAttention = cloneAttentionMap(reminder && reminder.acknowledged ? reminder.acknowledged : ({}))
          pendingReminderSound = reminder && reminder.sound ? String(reminder.sound) : ""
          syncReminderTimer()
        } else {
          // An acknowledgement arrived while this poll was in flight; re-evaluate once it exits.
          repollNeeded = true
        }
      }
    } catch (e) {
      console.warn("io.github.fabean.herdr: invalid state output", e)
    }
  }

  function refresh() {
    if (stateProcess.running) return
    refreshing = true
    repollNeeded = false
    nowMs = Date.now()
    pollAckGeneration = ackGeneration
    stateProcess.command = [root.stateCommand, "--acknowledged", JSON.stringify(acknowledgedAttention || ({}))]
    stateProcess.running = true
  }

  function focusAgent(agent) {
    if (!agent || focusProcess.running) return
    focusProcess.command = [root.focusCommand, String(agent.host || ""),
      String(agent.session || "default"), String(agent.terminalId || agent.paneId || ""),
      String(agent.backend || "herdr")]
    focusProcess.running = true
    close()
  }

  function moveSelection(dy) {
    if (agents.length === 0) return
    selectedIndex = Math.max(0, Math.min(selectedIndex + dy, agents.length - 1))
    revealAgent(selectedIndex)
  }

  function revealAgent(index) {
    if (!agentFlick || !agentFlick.interactive || !agentRepeater || index < 0) return
    var item = agentRepeater.itemAt(index)
    if (!item) return
    var y = item.mapToItem(agentFlick.contentItem, 0, 0).y
    var maxY = Math.max(0, agentFlick.contentHeight - agentFlick.height)
    if (y < agentFlick.contentY) {
      agentFlick.contentY = Math.max(0, y)
    } else if (y + item.height > agentFlick.contentY + agentFlick.height) {
      agentFlick.contentY = Math.min(maxY, y + item.height - agentFlick.height)
    }
  }

  function loadRunningColor(raw) {
    var lines = String(raw || "").split("\n")
    for (var i = 0; i < lines.length; i++) {
      var match = lines[i].match(/^\s*green\s*=\s*["']?(#[0-9A-Fa-f]{6})/)
      if (match) {
        runningColor = match[1]
        return
      }
    }
    runningColor = Commons.Color.accent
  }

  function agentColor(status, fallback) {
    if (status === "blocked" || status === "error") return urgent
    if (status === "working") return runningColor
    return fallback
  }

  function statusGlyph(status) {
    if (status === "working") return "󰐊"
    if (status === "blocked") return ""
    if (status === "error") return ""
    if (status === "done") return ""
    if (status === "idle") return "󰒲"
    return "?"
  }

  function statusLabel(status) {
    var text = String(status || "unknown")
    return text.charAt(0).toUpperCase() + text.slice(1)
  }

  // Elapsed time in the agent's current state, or "" when no trustworthy timestamp
  // exists: a missing statusMs, or one in the future from clock skew, shows nothing.
  function elapsedLabel(agent) {
    if (!agent || typeof agent.statusMs !== "number") return ""
    var since = agent.statusMs
    if (!isFinite(since) || since <= 0) return ""
    var elapsed = nowMs - since
    if (!isFinite(elapsed) || elapsed < 0) return ""
    var seconds = Math.floor(elapsed / 1000)
    if (seconds < 60) return "· now"
    var minutes = Math.floor(seconds / 60)
    if (minutes < 60) return "· " + minutes + "m"
    var hours = Math.floor(minutes / 60)
    if (hours < 24) return "· " + hours + "h"
    return "· " + Math.floor(hours / 24) + "d"
  }

  function heroDetail() {
    if (!online) return "Offline"
    if (activeCount > 0) return activeCount + " active"
    return total + " agents"
  }

  onOpenedChanged: {
    if (opened) {
      broadcastAcknowledge(currentAttention())
      refresh()
      selectedIndex = -1
      if (agentFlick) agentFlick.contentY = 0
      Qt.callLater(function() { keyCatcher.forceActiveFocus() })
    } else {
      syncReminderTimer()
    }
  }

  Process {
    id: stateProcess
    command: [root.stateCommand]
    running: false

    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.parseState(text)
    }

    onExited: function(exitCode) {
      root.refreshing = false
      if (exitCode !== 0) console.warn("io.github.fabean.herdr: state command exited", exitCode)
      if (root.repollNeeded) {
        root.repollNeeded = false
        Qt.callLater(root.refresh)
      }
    }
  }

  Process { id: focusProcess }

  Process {
    id: soundProcess
    running: false

    onExited: function(exitCode) {
      if (exitCode !== 0) console.warn("io.github.fabean.herdr: reminder sound exited", exitCode)
    }
  }

  FileView {
    path: root.themeColorsPath
    watchChanges: true
    printErrors: false
    onLoaded: root.loadRunningColor(text())
    onFileChanged: reload()
    onLoadFailed: root.runningColor = Commons.Color.accent
  }

  Timer {
    id: startupTimer
    interval: root.startupGraceMs
    running: true
    repeat: false
    onTriggered: {
      root.reminderReady = true
      root.syncReminderTimer()
    }
  }

  Timer {
    id: reminderTimer
    interval: root.reminderIntervalMs
    running: false
    repeat: true
    triggeredOnStart: false
    onTriggered: root.playReminderSound()
  }

  Timer {
    interval: 3000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.barText
    active: root.activeCount > 0
    activeColor: root.statusColor
    fontSize: Style.font.bodySmall
    horizontalMargin: 3.5
    tooltipText: ""

    onPressed: function(buttonCode) {
      if (buttonCode === Qt.RightButton) root.refresh()
      else root.toggle()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(390))
    contentHeight: panel.fittedContentHeight(contentColumn.implicitHeight, Style.space(620))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onMoveRequested: function(dx, dy) {
        if (dy !== 0) root.moveSelection(dy)
      }
      onActivateRequested: function() {
        if (root.selectedIndex >= 0 && root.selectedIndex < root.agents.length) {
          root.focusAgent(root.agents[root.selectedIndex])
        } else {
          root.refresh()
        }
      }
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(text) { if (text === "r" || text === "R") root.refresh() }

      Flickable {
        id: agentFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: contentColumn.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: contentColumn
          width: agentFlick.width
          spacing: Style.space(12)

          PanelHero {
            width: parent.width
            title: "Herdr"
            meta: root.online ? (root.activeCount > 0 ? "AGENTS IN MOTION" : "HERD AT REST") : "NOT RUNNING"
            detail: root.heroDetail()
            foreground: root.foreground
            fontFamily: root.fontFamily

            iconComponent: Component {
              Text {
                text: "󰔫"
                textFormat: Text.PlainText
                color: root.statusColor
                font.family: root.fontFamily
                font.pixelSize: Style.font.display
              }
            }
          }

          Text {
            visible: !root.online
            width: parent.width
            text: "Herdr is not running"
            textFormat: Text.PlainText
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
            horizontalAlignment: Text.AlignHCenter
            topPadding: Style.space(24)
            bottomPadding: Style.space(24)
          }

          PanelSeparator {
            visible: root.online
            foreground: root.foreground
          }

          Column {
            visible: root.online
            width: parent.width
            spacing: Style.space(8)

            PanelSectionHeader {
              text: "OVERVIEW"
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Row {
              width: parent.width
              spacing: Style.space(8)

              SummaryCell { label: "Working"; value: root.working; active: root.working > 0; runningCell: true }
              SummaryCell { label: "Attention"; value: root.attentionCount; active: root.attentionCount > 0; urgentCell: true }
              SummaryCell { label: "Done"; value: Number(root.state.done || 0) }
              SummaryCell { label: "Idle"; value: Number(root.state.idle || 0) }
            }
          }

          PanelSeparator {
            visible: root.online && root.agents.length > 0
            foreground: root.foreground
          }

          Column {
            visible: root.online && root.agents.length > 0
            width: parent.width
            spacing: Style.space(8)

            PanelSectionHeader {
              width: parent.width
              text: "AGENTS  ·  " + root.total
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Repeater {
              id: agentRepeater
              model: root.agents

              AgentRow {
                width: parent ? parent.width : 0
                agent: modelData
                rowIndex: index
              }
            }
          }
        }
      }
    }
  }

  component SummaryCell: Rectangle {
    id: summaryCell
    property string label: ""
    property int value: 0
    property bool active: false
    property bool urgentCell: false
    property bool runningCell: false

    width: (parent.width - parent.spacing * 3) / 4
    implicitHeight: summaryLabels.implicitHeight + Style.space(12)
    radius: Style.cornerRadius
    color: summaryCell.active
      ? Style.selectedFillFor(summaryCell.urgentCell ? root.urgent : root.foreground, Commons.Color.accent)
      : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.035)

    Column {
      id: summaryLabels
      anchors.centerIn: parent
      spacing: Style.space(2)

      Text {
        anchors.horizontalCenter: parent.horizontalCenter
        text: summaryCell.value
        textFormat: Text.PlainText
        color: summaryCell.active
          ? (summaryCell.urgentCell ? root.urgent : (summaryCell.runningCell ? root.runningColor : root.foreground))
          : root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.subtitle
        font.bold: true
      }

      Text {
        anchors.horizontalCenter: parent.horizontalCenter
        text: summaryCell.label.toUpperCase()
        textFormat: Text.PlainText
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
      }
    }
  }

  component AgentRow: Column {
    id: agentRow
    property var agent: ({})
    property int rowIndex: 0

    spacing: Style.space(8)

    PanelSeparator {
      visible: agentRow.rowIndex > 0
      foreground: root.foreground
      strength: 0.07
    }

    Item {
      width: agentRow.width
      implicitHeight: Math.max(agentGlyph.implicitHeight, agentLabels.implicitHeight, agentStatusRow.implicitHeight)
      height: implicitHeight

      Rectangle {
        anchors.fill: parent
        radius: Style.cornerRadius
        color: agentRow.rowIndex === root.selectedIndex
          ? Style.selectedFillFor(root.foreground, Commons.Color.accent)
          : "transparent"
      }

      MouseArea {
        anchors.fill: parent
        z: 1
        hoverEnabled: true
        cursorShape: Qt.PointingHandCursor
        onClicked: root.focusAgent(agentRow.agent)
      }

      Text {
        id: agentGlyph
        anchors.left: parent.left
        anchors.leftMargin: Style.space(6)
        anchors.verticalCenter: parent.verticalCenter
        text: root.statusGlyph(String(agentRow.agent.status || "unknown"))
        textFormat: Text.PlainText
        color: root.agentColor(String(agentRow.agent.status || "unknown"), root.foreground)
        font.family: root.fontFamily
        font.pixelSize: Style.font.subtitle
      }

      Column {
        id: agentLabels
        anchors.left: agentGlyph.right
        anchors.leftMargin: Style.space(10)
        anchors.right: agentStatusRow.left
        anchors.rightMargin: Style.space(12)
        spacing: Style.space(2)

        Text {
          width: parent.width
          text: {
            var name = String(agentRow.agent.name || "Agent")
            if (!root.remoteEnabled) return name
            var host = String(agentRow.agent.host || "")
            return (host || "local") + ": " + name
          }
          textFormat: Text.PlainText
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          font.bold: agentRow.agent.status === "working" || agentRow.agent.status === "blocked" || agentRow.agent.status === "error"
          elide: Text.ElideRight
        }

        Text {
          width: parent.width
          text: agentRow.agent.terminalId
            ? String(agentRow.agent.terminalId) + (agentRow.agent.cwd ? " · " + String(agentRow.agent.cwd) : "")
            : String(agentRow.agent.paneId || agentRow.agent.cwd || "")
          textFormat: Text.PlainText
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideMiddle
        }
      }

      Row {
        id: agentStatusRow
        anchors.right: parent.right
        anchors.rightMargin: Style.space(6)
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(4)

        Text {
          id: agentStatus
          anchors.verticalCenter: parent.verticalCenter
          text: root.statusLabel(String(agentRow.agent.status || "unknown"))
          textFormat: Text.PlainText
          color: root.agentColor(String(agentRow.agent.status || "unknown"), root.dim)
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          font.bold: agentRow.agent.status === "blocked" || agentRow.agent.status === "error"
        }

        Text {
          id: agentElapsed
          anchors.verticalCenter: parent.verticalCenter
          visible: text !== ""
          text: root.elapsedLabel(agentRow.agent)
          textFormat: Text.PlainText
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }
    }
  }
}
