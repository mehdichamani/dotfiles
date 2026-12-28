import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Panel {
  id: root
  moduleName: "unreal.agentshelper"
  ipcTarget: "unreal.agentshelper"
  manageIpc: false

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  // Normalized quotas from fetch_usage.py: { ok, timestamp, updated, agents[] }
  property var usage: ({ ok: true, agents: [], timestamp: 0, updated: "" })
  property bool isRefreshing: false
  property bool isError: false
  property string errorMessage: ""
  property bool loadedOnce: false
  property real nowMs: Date.now()

  readonly property string scriptPath: decodeURIComponent(String(Qt.resolvedUrl("fetch_usage.py")).replace(/^file:\/\//, ""))
  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color background: (bar && bar.background) ? bar.background : Commons.Color.background
  readonly property color accent: (bar && bar.accent) ? bar.accent : Commons.Color.accent
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color warning: Commons.Color.warning
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property color faint: Qt.rgba(foreground.r, foreground.g, foreground.b, 0.1)
  readonly property color cardFill: Qt.rgba(foreground.r, foreground.g, foreground.b, 0.045)
  readonly property color cardBorder: Qt.rgba(foreground.r, foreground.g, foreground.b, 0.08)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  readonly property var labelLocale: Qt.locale(Commons.I18n.formatLocale)

  // ------------------------------------------------------------------ data

  function clamp(value, lo, hi) { return Math.max(lo, Math.min(hi, value)) }

  function plain(value) {
    return String(value === undefined || value === null ? "" : value).replace(/[<>]/g, "").trim()
  }

  function shellQuote(value) {
    return "'" + String(value).replace(/'/g, "'\\''") + "'"
  }

  function fmtPct(value) {
    var n = Number(value)
    if (!isFinite(n)) return "0"
    n = root.clamp(n, 0, 100)
    return Commons.I18n.formatNumber(n, n > 0 && n < 10 ? 1 : 0)
  }

  function fmtTokens(value) {
    var n = Number(value) || 0
    if (n >= 1000000) return Commons.I18n.formatNumber(n / 1000000, n < 10000000 ? 1 : 0) + "M"
    if (n >= 1000) return Commons.I18n.formatNumber(n / 1000, n < 10000 ? 1 : 0) + "k"
    return Commons.I18n.formatNumber(n, 0)
  }

  function fmtAmount(value) {
    var n = Number(value)
    if (!isFinite(n)) return ""
    var rounded = Math.round(n)
    if (Math.abs(n - rounded) < 0.05) return Commons.I18n.formatNumber(rounded, 0)
    return Commons.I18n.formatNumber(n, 1)
  }

  function amountText(w) {
    if (!w || w.usedAmount === null || w.limitAmount === null) return ""
    var limit = Number(w.limitAmount)
    if (!(limit > 0) || !isFinite(limit)) return ""
    var unit = w.unit ? " " + w.unit : ""
    return root.fmtAmount(w.usedAmount) + " / " + root.fmtAmount(limit) + unit
  }

  function fmtDuration(ms) {
    if (!(ms > 0)) return strings.t("now")
    var mins = Math.floor(ms / 60000)
    var hours = Math.floor(mins / 60)
    var days = Math.floor(hours / 24)
    if (days > 0) return Commons.I18n.formatNumber(days, 0) + "d " + Commons.I18n.formatNumber(hours % 24, 0) + "h"
    if (hours > 0) return Commons.I18n.formatNumber(hours, 0) + "h " + Commons.I18n.formatNumber(mins % 60, 0) + "m"
    return Commons.I18n.formatNumber(Math.max(1, mins), 0) + "m"
  }

  function titleText(title) {
    var value = String(title || "")
    if (value === "Weekly") return strings.t("window.weekly")
    if (value === "Session") return strings.t("window.session")
    if (value === "Monthly" || value === "30-day") return strings.t("window.monthly")
    if (value === "Daily") return strings.t("window.daily")
    if (value === "Limit") return strings.t("window.limit")
    return value
  }

  function computeWindow(raw) {
    if (!raw) return null
    var remaining = root.clamp(Number(raw.remainingPercent), 0, 100)
    if (!isFinite(remaining)) return null
    var resetAt = String(raw.resetAt || "")
    var resetAtMs = resetAt !== "" ? new Date(resetAt).getTime() : NaN
    var resetMs = isFinite(resetAtMs) ? resetAtMs - root.nowMs : -1
    if (resetMs < 0) resetMs = -1
    var spanMs = Math.max(0, Number(raw.spanMs) || 0)
    var timeLeftPct = (spanMs > 0 && resetMs >= 0) ? root.clamp(resetMs / spanMs * 100, 0, 100) : -1
    var surplus = timeLeftPct >= 0 ? remaining - timeLeftPct : 0
    var daysLeft = resetMs > 0 ? resetMs / 86400000 : 0
    var pace = "unknown"
    if (timeLeftPct >= 0) {
      if (remaining <= 12 || surplus <= -15) pace = "low"
      else if (surplus >= 12) pace = "use"
      else pace = "on"
    } else {
      pace = remaining <= 15 ? "low" : "ok"
    }
    // Higher risk = more worth acting on: quotas that expire unused first,
    // then nearly-empty quotas, then balanced ones.
    var risk = 0
    if (pace === "use") risk = 1000 + surplus / Math.max(daysLeft, 0.25)
    else if (pace === "low") risk = 500 + (100 - remaining)
    else if (pace === "on") risk = 100 + Math.abs(surplus)
    else risk = 100 + (100 - remaining) / 10
    return {
      title: String(raw.title || ""),
      label: String(raw.label || ""),
      remaining: remaining,
      used: Number(raw.usedPercent) || 0,
      resetAt: resetAt,
      resetMs: resetMs,
      spanMs: spanMs,
      timeLeftPct: timeLeftPct,
      surplus: surplus,
      daysLeft: daysLeft,
      pace: pace,
      risk: risk,
      usedAmount: (raw.usedAmount === undefined || raw.usedAmount === null) ? null : Number(raw.usedAmount),
      limitAmount: (raw.limitAmount === undefined || raw.limitAmount === null) ? null : Number(raw.limitAmount),
      unit: String(raw.unit || "")
    }
  }

  function computeRows() {
    var source = root.usage && Array.isArray(root.usage.agents) ? root.usage.agents : []
    var rows = []
    for (var i = 0; i < source.length && i < 40; i++) {
      var agent = source[i] || {}
      var wins = []
      var rawWindows = Array.isArray(agent.windows) ? agent.windows : []
      for (var j = 0; j < rawWindows.length && j < 12; j++) {
        var parsed = root.computeWindow(rawWindows[j])
        if (parsed) wins.push(parsed)
      }
      var rowId = root.plain(agent.id)
      var agentId = root.plain(agent.agentId) || rowId.split(":")[0]
      var accountId = root.plain(agent.accountId).replace(/[^A-Za-z0-9_-]/g, "")
      var todayTokens = Number(agent.todayTokens) || 0
      var todayPrompts = Number(agent.todayPrompts) || 0
      wins.sort(function(a, b) {
        if (b.risk !== a.risk) return b.risk - a.risk
        return (b.spanMs || 0) - (a.spanMs || 0)
      })
      rows.push({
        id: rowId || agentId,
        agentId: agentId,
        accountId: accountId,
        accountLabel: root.plain(agent.accountLabel),
        active: agent.active === true,
        primary: agent.primary === true,
        order: i,
        name: root.plain(agent.name) || agentId,
        tier: root.plain(agent.tier),
        account: root.plain(agent.account),
        note: root.plain(agent.note),
        stale: agent.stale === true,
        todayTokens: todayTokens,
        todayPrompts: todayPrompts,
        windows: wins,
        top: wins.length ? wins[0] : null,
        pace: wins.length ? wins[0].pace : "none",
        risk: wins.length ? wins[0].risk : -1
      })
    }
    rows.sort(function(a, b) {
      var ai = root.agentOrder.indexOf(a.agentId)
      var bi = root.agentOrder.indexOf(b.agentId)
      if (ai !== -1 || bi !== -1) {
        if (ai === -1) return 1
        if (bi === -1) return -1
        if (ai !== bi) return ai - bi
        return a.order - b.order
      }
      if (b.risk !== a.risk) return b.risk - a.risk
      return a.order - b.order
    })
    return rows
  }

  readonly property var agentOrder: ["opencode", "agy", "copilot", "codex", "devin", "grok"]
  readonly property var rows: computeRows()

  function displayName(row) {
    var name = row ? String(row.name || "") : ""
    var label = row ? String(row.accountLabel || "") : ""
    return label !== "" ? name + " · " + label : name
  }

  function paceColor(pace) {
    if (pace === "low") return root.urgent
    if (pace === "use") return root.warning
    if (pace === "on") return root.accent
    return root.foreground
  }

  function guidanceText(w) {
    if (!w) return ""
    if (w.pace === "use") return ""
    if (w.pace === "low") return strings.t("guidance.low")
    if (w.pace === "on") return strings.t("guidance.on")
    if (w.resetMs > 0) return strings.t("guidance.resetIn").arg(root.fmtDuration(w.resetMs))
    return strings.t("guidance.quotaOnly")
  }

  readonly property string tooltipText: {
    if (root.isError && !root.rows.length) return strings.t("error.read") + ": " + root.errorMessage
    if (!root.rows.length) return root.loadedOnce ? strings.t("empty") : strings.t("tooltip.loading")
    var lines = [strings.t("title")]
    for (var i = 0; i < root.rows.length && i < 8; i++) {
      var row = root.rows[i]
      var w = row.top
      if (!w) {
        var line = root.displayName(row) + " · " + (row.todayTokens > 0
          ? strings.t("today").arg(root.fmtTokens(row.todayTokens))
          : (row.note !== "" ? row.note : strings.t("noQuota")))
        lines.push(line)
        continue
      }
      var line = root.displayName(row) + " · " + root.titleText(w.title) + ": " + strings.t("remaining").arg(root.fmtPct(w.remaining))
      if (w.resetMs > 0) line += " · " + strings.t("resetsIn").arg(root.fmtDuration(w.resetMs))
      lines.push(line)
    }
    return lines.join("\n").replace(/[<>]/g, "")
  }

  function windowTooltip(row, w) {
    var lines = [root.displayName(row) + " · " + root.titleText(w.title)]
    if (root.amountText(w) !== "") lines.push(strings.t("window.usageLine").arg(root.amountText(w)))
    lines.push(strings.t("window.remainingLine").arg(root.fmtPct(w.remaining)))
    lines.push(strings.t("window.usedLine").arg(root.fmtPct(w.used)))
    if (w.timeLeftPct >= 0) lines.push(strings.t("window.timeLeftLine").arg(root.fmtPct(w.timeLeftPct)))
    if (w.resetMs > 0) {
      var date = new Date(w.resetAt)
      if (isFinite(date.getTime()))
        lines.push(strings.t("window.resetLine").arg(root.labelLocale.toString(date, "ddd HH:mm")))
    }
    if (row.stale) lines.push(strings.t("stale"))
    return lines.join("\n")
  }

  // ---------------------------------------------------------------- actions

  readonly property var harnesses: ({
    agy: "agy",
    claude: "claude",
    codex: "codex",
    copilot: "copilot",
    cursor: "cursor-agent",
    deepseek: "dsh",
    devin: "devin",
    grok: "grok",
    hermes: "hermes",
    kimi: "kimi",
    muse: "muse",
    opencode: "opencode",
    qwen: "qwen"
  })

  readonly property string scriptsDir: (Quickshell.env("HOME") || "") + "/.config/scripts/"
  readonly property var browserScripts: ({
    agy: "omarchy-agy-web.sh",
    opencode: "omarchy-opencode-web.sh"
  })

  function commandFor(row) {
    var id = row && row.agentId ? String(row.agentId) : ""
    return root.harnesses[id] || ""
  }

  function browserScriptFor(row) {
    var id = row && row.agentId ? String(row.agentId) : ""
    return root.browserScripts[id] || ""
  }

  function commandLineFor(row) {
    var command = root.commandFor(row)
    if (command === "") return ""
    var accountId = row && row.accountId ? String(row.accountId) : ""
    if (row && row.agentId === "agy" && accountId !== "") {
      return root.shellQuote("env") + " AGY_ACCOUNT=" + accountId + " "
        + root.shellQuote(root.scriptsDir + "agy-account") + " run"
    }
    return root.shellQuote(command)
  }

  function proxiedCommand(inner) {
    // Use withproxy only when ~/.config/proxy_state actually has a proxy.
    // Otherwise run directly (still clearing inherited proxy variables so a
    // stale Quickshell environment cannot leak in either way).
    var home = Quickshell.env("HOME") || ""
    var state = root.shellQuote(home + "/.config/proxy_state")
    var clean = root.shellQuote("env")
      + " -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY"
    var withProxy = root.shellQuote(root.scriptsDir + "withproxy")
    return "if [ -s " + state + " ] && [ -n \"$(tr -d '[:space:]' < " + state + ")\" ]; then "
      + clean + " " + withProxy + " " + inner + "; else "
      + clean + " " + inner + "; fi"
  }

  function openAgent(row) {
    var inner = root.commandLineFor(row)
    if (inner === "") return
    Quickshell.execDetached([
      "omarchy-launch-floating-terminal-with-presentation",
      root.proxiedCommand(inner)
    ])
    root.close()
  }

  function openAgentBrowser(row, restart) {
    var script = root.browserScriptFor(row)
    if (script === "") return
    var accountId = row && row.accountId ? String(row.accountId) : ""
    var args = [root.scriptsDir + script]
    if (restart) args.push("restart")
    if (accountId !== "") {
      if (!restart) args.push("open")
      args.push(accountId)
    }
    Quickshell.execDetached(args)
    root.close()
  }

  function addAccount() {
    var inner = root.shellQuote(root.scriptsDir + "agy-account") + " add"
    Quickshell.execDetached([
      "omarchy-launch-floating-terminal-with-presentation",
      root.proxiedCommand(inner)
    ])
    root.close()
  }

  function refresh(force) {
    if (fetchProc.running) return
    root.isRefreshing = true
    fetchProc.command = force ? [root.scriptPath, "--force"] : [root.scriptPath]
    fetchProc.running = true
  }

  Process {
    id: fetchProc
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var out = String(text || "").trim()
        if (out.length === 0) {
          root.isError = true
          root.errorMessage = strings.t("error.empty")
          return
        }
        try {
          var parsed = JSON.parse(out)
          if (parsed && parsed.ok !== false) {
            root.usage = parsed
            root.isError = false
            root.errorMessage = ""
            root.loadedOnce = true
          } else {
            root.isError = true
            root.errorMessage = parsed && parsed.error ? root.plain(parsed.error) : strings.t("error.read")
          }
        } catch (e) {
          root.isError = true
          root.errorMessage = strings.t("error.parse")
        }
      }
    }
    stderr: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      root.isRefreshing = false
    }
  }

  Timer {
    interval: 30000
    running: true
    repeat: true
    onTriggered: root.nowMs = Date.now()
  }

  Timer {
    id: pollTimer
    interval: root.opened ? 15000 : 60000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh(false)
  }

  ShellIpc {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): string { root.refresh(true); return "ok" }
  }

  // -------------------------------------------------------------------- bar

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "\uEE9C"
    useActiveColor: false
    tooltipText: root.tooltipText
    onPressed: function(buttonCode) {
      if (buttonCode === Qt.RightButton) root.refresh(true)
      else if (buttonCode === Qt.MiddleButton) root.refresh(true)
      else root.toggle()
    }
  }

  // ------------------------------------------------------------------ panel

  component QuotaWindow: ColumnLayout {
    id: winBlock
    property var win: null
    property var row: null
    readonly property var wdata: win ? win : ({})
    readonly property color tint: root.paceColor(wdata.pace)
    readonly property string guidance: root.guidanceText(winBlock.wdata)
    readonly property string amount: root.amountText(winBlock.wdata)
    readonly property bool showGuidance: (winBlock.guidance !== ""
      && (winBlock.wdata.pace !== "ok" || winBlock.wdata.resetMs > 0))
      || winBlock.wdata.resetMs > 0
    Layout.fillWidth: true
    spacing: 0

    HoverHandler { id: winHover }

    PanelToolTip {
      visible: winHover.hovered && !!winBlock.win
      fontFamily: root.fontFamily
      text: (winBlock.win && winBlock.row) ? root.windowTooltip(winBlock.row, winBlock.wdata) : ""
    }

    RowLayout {
      Layout.fillWidth: true
      spacing: Style.space(6)

      Text {
        textFormat: Text.PlainText
        text: root.titleText(winBlock.wdata.title || winBlock.wdata.label || "")
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        font.bold: true
      }
      Item { Layout.fillWidth: true }
      Text {
        textFormat: Text.PlainText
        text: (winBlock.amount !== "" ? winBlock.amount + " · " : "") + strings.t("remaining").arg(root.fmtPct(winBlock.wdata.remaining))
        color: winBlock.tint
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        font.bold: true
      }
    }

    Item {
      Layout.fillWidth: true
      implicitHeight: Style.space(10)

      Rectangle {
        id: track
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        height: Style.space(4)
        radius: height / 2
        color: root.faint

        Rectangle {
          anchors.left: parent.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: parent.width * root.clamp(winBlock.wdata.remaining / 100, 0, 1)
          radius: parent.radius
          color: winBlock.tint
          Behavior on color { ColorAnimation { duration: Style.duration(160) } }
        }

        // Marker for time left: fill beyond the tick is surplus quota that
        // would expire unused if nothing burns it.
        Rectangle {
          visible: Number(winBlock.wdata.timeLeftPct) >= 0
          z: 2
          width: Math.max(4, Style.space(4))
          height: track.height + Style.space(6)
          radius: width / 2
          anchors.verticalCenter: parent.verticalCenter
          readonly property real timeFrac: root.clamp((Number(winBlock.wdata.timeLeftPct) || 0) / 100, 0, 1)
          x: {
            var usable = Math.max(0, track.width - width)
            return LayoutMirroring.enabled ? usable * (1 - timeFrac) : usable * timeFrac
          }
          color: root.foreground
          border.width: 1
          border.color: root.background
        }
      }
    }

    RowLayout {
      Layout.fillWidth: true
      visible: winBlock.showGuidance
      spacing: Style.space(4)

      Text {
        Layout.fillWidth: true
        visible: winBlock.guidance !== ""
        textFormat: Text.PlainText
        text: winBlock.guidance
        color: winBlock.tint
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        elide: Text.ElideRight
      }
      Text {
        textFormat: Text.PlainText
        visible: !!winBlock.win && winBlock.wdata.resetMs > 0
        text: strings.t("resetsIn").arg(root.fmtDuration(winBlock.wdata.resetMs))
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
      }
    }
  }

  component BrowserActionButton: Item {
    id: browserAction
    property string tooltipText: ""
    property color foreground: root.foreground
    property string fontFamily: root.fontFamily
    signal openRequested()
    signal restartRequested()

    implicitWidth: actionButton.implicitWidth
    implicitHeight: actionButton.implicitHeight

    PanelActionButton {
      id: actionButton
      anchors.fill: parent
      iconText: "󰖟"
      tooltipText: browserAction.tooltipText
      foreground: browserAction.foreground
      fontFamily: browserAction.fontFamily
      size: Style.space(20)
      onClicked: browserAction.openRequested()
    }

    TapHandler {
      acceptedButtons: Qt.RightButton
      onTapped: browserAction.restartRequested()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(360))
    contentHeight: panel.fittedContentHeight(panelColumn.implicitHeight + Style.space(10), Style.space(640))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onMoveRequested: function(dx, dy) {
        var maxY = Math.max(0, panelFlick.contentHeight - panelFlick.height)
        panelFlick.contentY = root.clamp(panelFlick.contentY + dy * Style.space(64), 0, maxY)
      }
      onTextKey: function(text, modifiers) {
        if (text === "r" || text === "R") {
          root.refresh(true)
        } else if (text >= "1" && text <= "9") {
          var index = parseInt(text, 10) - 1
          if (index >= 0 && index < root.rows.length) root.openAgent(root.rows[index])
        }
      }
      onReturnRequested: root.refresh(true)

      Flickable {
        id: panelFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: panelColumn.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds

        ColumnLayout {
          id: panelColumn
          width: panelFlick.width
          spacing: Style.space(4)

          // Header
          RowLayout {
            Layout.fillWidth: true
            spacing: Style.space(2)

            Text {
              text: "\uEE9C"
              textFormat: Text.PlainText
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.heading
              Layout.alignment: Qt.AlignVCenter
            }

            Text {
              textFormat: Text.PlainText
              text: strings.t("title")
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              font.bold: true
              Layout.alignment: Qt.AlignVCenter
            }

            Text {
              Layout.fillWidth: true
              textFormat: Text.PlainText
              text: (root.isRefreshing ? strings.t("refreshing")
                : (root.usage && root.usage.updated ? strings.t("updated").arg(String(root.usage.updated)) : strings.t("subtitle")))
                + " · " + strings.t("legend")
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideRight
              Layout.alignment: Qt.AlignVCenter
            }

            PanelActionButton {
              iconText: "󰐕"
              tooltipText: strings.t("addAccount")
              foreground: root.foreground
              fontFamily: root.fontFamily
              onClicked: root.addAccount()
            }

            PanelActionButton {
              iconText: "󰑐"
              tooltipText: strings.t("refresh")
              foreground: root.foreground
              fontFamily: root.fontFamily
              onClicked: root.refresh(true)
            }
          }

          // Error banner
          Rectangle {
            Layout.fillWidth: true
            visible: root.isError
            implicitHeight: errText.implicitHeight + Style.space(10)
            color: Qt.rgba(root.urgent.r, root.urgent.g, root.urgent.b, 0.14)
            radius: Style.cornerRadius
            border.width: 1
            border.color: Qt.rgba(root.urgent.r, root.urgent.g, root.urgent.b, 0.5)

            Text {
              id: errText
              anchors.fill: parent
              anchors.margins: Style.space(5)
              textFormat: Text.PlainText
              text: root.errorMessage
              color: root.urgent
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.Wrap
              horizontalAlignment: Text.AlignHCenter
            }
          }

          // Empty state
          ColumnLayout {
            Layout.fillWidth: true
            visible: !root.isError && root.loadedOnce && root.rows.length === 0
            spacing: Style.space(2)

            Text {
              Layout.fillWidth: true
              horizontalAlignment: Text.AlignHCenter
              textFormat: Text.PlainText
              text: strings.t("empty")
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              font.bold: true
              wrapMode: Text.WordWrap
            }
            Text {
              Layout.fillWidth: true
              horizontalAlignment: Text.AlignHCenter
              textFormat: Text.PlainText
              text: strings.t("emptyHint")
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
            }
          }

          // One card per agent, most urgent to burn at the top.
          Repeater {
            model: root.rows

            delegate: Rectangle {
              id: card
              required property var modelData
              readonly property var row: modelData
              Layout.fillWidth: true
              implicitHeight: cardColumn.implicitHeight + Style.space(8)
              color: root.cardFill
              radius: Style.cornerRadius
              border.width: 1
              border.color: root.cardBorder

              ColumnLayout {
                id: cardColumn
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.margins: Style.space(4)
                spacing: Style.space(2)

                RowLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(4)

                  Rectangle {
                    Layout.alignment: Qt.AlignVCenter
                    width: Style.space(7)
                    height: width
                    radius: width / 2
                    color: root.paceColor(card.row.pace)
                  }
                  Text {
                    Layout.fillWidth: true
                    textFormat: Text.PlainText
                    text: card.row.name
                    color: root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    font.bold: true
                    elide: Text.ElideRight
                  }
                  Rectangle {
                    visible: card.row.accountLabel !== ""
                    Layout.alignment: Qt.AlignVCenter
                    implicitWidth: accountLabelText.implicitWidth + Style.space(6)
                    implicitHeight: accountLabelText.implicitHeight + Style.space(2)
                    radius: Style.cornerRadius
                    color: card.row.active
                      ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.16)
                      : root.faint

                    Text {
                      id: accountLabelText
                      anchors.centerIn: parent
                      textFormat: Text.PlainText
                      text: card.row.accountLabel
                      color: card.row.active ? root.accent : root.dim
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                    }
                  }
                  Rectangle {
                    visible: card.row.tier !== ""
                    Layout.alignment: Qt.AlignVCenter
                    implicitWidth: tierText.implicitWidth + Style.space(6)
                    implicitHeight: tierText.implicitHeight + Style.space(2)
                    radius: Style.cornerRadius
                    color: card.row.tier.toLowerCase() === "free"
                      ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.16)
                      : root.faint

                    Text {
                      id: tierText
                      anchors.centerIn: parent
                      textFormat: Text.PlainText
                      text: card.row.tier
                      color: card.row.tier.toLowerCase() === "free" ? root.accent : root.dim
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                    }
                  }
                  Text {
                    visible: card.row.todayTokens > 0
                    Layout.alignment: Qt.AlignVCenter
                    textFormat: Text.PlainText
                    text: strings.t("today").arg(root.fmtTokens(card.row.todayTokens))
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                  }
                  BrowserActionButton {
                    visible: root.browserScriptFor(card.row) !== ""
                    Layout.alignment: Qt.AlignVCenter
                    tooltipText: strings.t("browserAction").arg(root.displayName(card.row))
                    foreground: root.foreground
                    fontFamily: root.fontFamily
                    onOpenRequested: root.openAgentBrowser(card.row, false)
                    onRestartRequested: root.openAgentBrowser(card.row, true)
                  }
                  PanelActionButton {
                    visible: root.commandFor(card.row) !== ""
                    Layout.alignment: Qt.AlignVCenter
                    iconText: "󰞷"
                    tooltipText: strings.t("openAgent").arg(root.displayName(card.row))
                    foreground: root.foreground
                    fontFamily: root.fontFamily
                    size: Style.space(20)
                    onClicked: root.openAgent(card.row)
                  }
                }

                Text {
                  Layout.fillWidth: true
                  visible: card.row.account !== ""
                  textFormat: Text.PlainText
                  text: card.row.account
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                }

                Repeater {
                  model: card.row.windows
                  delegate: QuotaWindow {
                    required property var modelData
                    win: modelData
                    row: card.row
                  }
                }

                Text {
                  Layout.fillWidth: true
                  visible: card.row.stale || card.row.note !== "" || card.row.windows.length === 0
                  textFormat: Text.PlainText
                  text: card.row.stale
                    ? (card.row.note !== "" ? strings.t("stale") + " · " + card.row.note : strings.t("stale"))
                    : (card.row.note !== ""
                      ? card.row.note
                      : (card.row.windows.length === 0 ? strings.t("noQuota") : ""))
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  wrapMode: Text.Wrap
                }
              }
            }
          }
        }
      }
    }
  }
}
