import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui
import "WinAppsHelper.js" as Helper

Panel {
  id: root
  moduleName: "unreal.winapps"
  ipcTarget: "unreal.winapps"
  manageIpc: true

  property int stepMinutes: 30
  property bool stepInitialized: false
  property bool tempReinstallArmed: false
  property bool tempSnapshotArmed: false
  property bool tempDownArmed: false
  property int tick: 0

  readonly property color foreground: bar ? bar.foreground : Color.foreground
  readonly property color accent: Color.accent
  readonly property color urgent: bar ? bar.urgent : Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  // The daemon only rewrites state.json on changes plus a 60s heartbeat;
  // extrapolate the countdown from its timestamp so the panel can tick
  // every second without spawning processes.
  readonly property int remainingNow: {
    var t = root.tick;
    if (svc.daemonState !== "idle") return svc.stateRemaining;
    var age = svc.stateTimestamp > 0 ? Math.max(0, Math.floor(Date.now() / 1000) - svc.stateTimestamp) : 0;
    return Math.max(0, svc.stateRemaining - age);
  }

  readonly property string backendLabel: svc.backend === "proxmox" ? "Proxmox" : "Docker"

  readonly property string mainSubtitle: {
    if (!svc.dockerAvailable) return svc.backend === "proxmox" ? "Proxmox host unreachable" : "Docker daemon unreachable";
    if (svc.mode === "temp") return "Disposable VM · " + svc.tempContainer;
    if (svc.mode === "off") return "Both VMs off";
    switch (svc.daemonState) {
      case "idle": return "Idle · " + Helper.formatRemaining(remainingNow) + " left";
      case "disabled": return "Auto-pause off (∞)";
      case "paused": return "Paused";
      case "active": return "Active · session open";
      default: return "Main VM · " + svc.mainContainer;
    }
  }

  function armTempReinstall() {
    if (!root.tempReinstallArmed) {
      root.tempReinstallArmed = true;
      tempArmTimer.restart();
    } else {
      root.tempReinstallArmed = false;
      tempArmTimer.stop();
      svc.tempReinstall();
    }
  }

  function armTempSnapshot() {
    if (!root.tempSnapshotArmed) {
      root.tempSnapshotArmed = true;
      tempArmTimer.restart();
    } else {
      root.tempSnapshotArmed = false;
      tempArmTimer.stop();
      svc.tempSnapshot();
    }
  }

  function armTempDown() {
    if (!root.tempDownArmed) {
      root.tempDownArmed = true;
      tempArmTimer.restart();
    } else {
      root.tempDownArmed = false;
      tempArmTimer.stop();
      svc.tempDown();
    }
  }

  Timer {
    id: tempArmTimer
    interval: 3000
    repeat: false
    onTriggered: {
      root.tempReinstallArmed = false;
      root.tempSnapshotArmed = false;
      root.tempDownArmed = false;
    }
  }

  Timer {
    interval: 1000
    running: root.opened
    repeat: true
    onTriggered: root.tick++
  }

  Connections {
    target: svc
    function onWinappsStateChanged() {
      if (!root.stepInitialized && svc.baseTimeout > 0) {
        root.stepMinutes = Math.max(5, Math.round(svc.baseTimeout / 60));
        root.stepInitialized = true;
      }
    }
  }

  Service {
    id: svc
    settings: root.settings
    opened: root.opened
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    useActiveColor: false
    tooltipText: "WinApps (" + root.backendLabel + "): " + (svc.mode === "off" ? "off" : (svc.mode === "temp" ? "disposable VM " + svc.tempContainer : Helper.stateLabel(svc.daemonState).toLowerCase()))

    iconComponent: Component {
      WinAppsIcon {
        anchors.centerIn: parent
        iconSize: Style.bar.iconFont
        color: svc.mode === "off" ? root.dim : root.foreground
        tempBadge: svc.mode === "temp"
      }
    }

    onPressed: function(b) {
      if (b === Qt.RightButton) svc.refresh();
      else if (b === Qt.MiddleButton) {
        if (svc.mode === "temp") svc.tempRdp();
        else if (svc.mode === "main") svc.rdpMain();
      }
      else root.toggle();
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(420))
    contentHeight: panel.fittedContentHeight(panelColumn.implicitHeight, Style.space(560))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Flickable {
        id: panelFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: panelColumn.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: panelColumn
          width: panelFlick.width
          spacing: Style.space(8)

          // Header
          RowLayout {
            width: parent.width
            spacing: Style.space(8)

            WinAppsIcon {
              iconSize: Style.font.display
              color: root.foreground
              tempBadge: svc.tempPresent
              Layout.alignment: Qt.AlignVCenter
            }

            ColumnLayout {
              Layout.fillWidth: true
              spacing: 2

              RowLayout {
                spacing: Style.space(6)

                Text {
                  text: "WinApps"
                  textFormat: Text.PlainText
                  color: root.foreground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.title
                  font.bold: true
                }

                Rectangle {
                  Layout.alignment: Qt.AlignVCenter
                  implicitWidth: backendRow.implicitWidth + Style.space(10)
                  implicitHeight: Style.space(18)
                  radius: height / 2
                  color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.12)
                  border.color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.35)
                  border.width: 1

                  RowLayout {
                    id: backendRow
                    anchors.centerIn: parent
                    spacing: Style.space(4)

                    Rectangle {
                      width: Style.space(5)
                      height: width
                      radius: width / 2
                      color: svc.dockerAvailable ? root.accent : root.urgent
                    }

                    Text {
                      text: "Backend: " + root.backendLabel
                      textFormat: Text.PlainText
                      color: root.dim
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                    }
                  }
                }
              }

              Text {
                text: root.mainSubtitle
                textFormat: Text.PlainText
                color: svc.mode === "off" ? root.dim : root.accent
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }
            }

            PanelActionButton {
              iconText: "󰑐"
              tooltipText: "Refresh"
              foreground: root.foreground
              fontFamily: root.fontFamily
              onClicked: svc.refresh()
            }
          }

          Text {
            textFormat: Text.PlainText
            visible: svc.actionStatus !== "" || svc.lastError !== ""
            width: parent.width
            text: svc.actionStatus !== "" ? svc.actionStatus : svc.lastError
            color: svc.lastError !== "" && svc.actionStatus === "" ? root.urgent : root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          // Backend unreachable
          Rectangle {
            width: parent.width
            implicitHeight: errText.implicitHeight + Style.space(12)
            visible: !svc.dockerAvailable
            color: Qt.rgba(root.urgent.r, root.urgent.g, root.urgent.b, 0.15)
            radius: Style.cornerRadius
            border.color: root.urgent
            border.width: 1

            Text {
              id: errText
              anchors.centerIn: parent
              text: svc.backend === "proxmox" ? "Proxmox host unreachable" : "Docker daemon unreachable"
              textFormat: Text.PlainText
              color: root.urgent
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              font.bold: true
            }
          }

          // Idle daemon offline (state.json stale)
          Rectangle {
            width: parent.width
            implicitHeight: daemonErrText.implicitHeight + Style.space(12)
            visible: svc.mainPresent && !svc.daemonOnline
            color: Qt.rgba(root.urgent.r, root.urgent.g, root.urgent.b, 0.15)
            radius: Style.cornerRadius
            border.color: root.urgent
            border.width: 1

            Text {
              id: daemonErrText
              anchors.centerIn: parent
              width: parent.width - Style.space(16)
              horizontalAlignment: Text.AlignHCenter
              text: "Idle daemon offline — timer may be stale."
              textFormat: Text.PlainText
              color: root.urgent
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              wrapMode: Text.WordWrap
            }
          }

          // Main VM section
          Column {
            width: parent.width
            spacing: Style.space(4)

            PanelSeparator { foreground: root.foreground }

            PanelSectionHeader {
              text: "MAIN VM"
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            GridLayout {
              width: parent.width
              columns: 2
              columnSpacing: Style.space(14)
              rowSpacing: Style.space(2)

              StatCell { label: "Container"; value: svc.mainContainer }
              StatCell {
                label: "Daemon"
                value: Helper.stateLabel(svc.daemonState) + (svc.daemonOnline ? "" : " (offline)")
              }
              StatCell { label: "Windows"; value: String(svc.activeWindows) }
              StatCell { label: "Sessions"; value: String(svc.sessions) }
              StatCell {
                label: "Countdown"
                value: svc.daemonState === "idle" ? Helper.formatRemaining(root.remainingNow)
                  : (svc.daemonState === "disabled" ? "∞ (disabled)" : "—")
              }
              StatCell { label: "Timeout"; value: Math.round(svc.baseTimeout / 60) + "m" }
            }

            Text {
              textFormat: Text.PlainText
              visible: svc.tempPresent
              width: parent.width
              text: "Disposable VM is running (exclusive)."
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
            }

            Flow {
              width: parent.width
              spacing: Style.space(6)

              LabeledButton {
                label: svc.mainContainer === "paused" ? "Resume" : "Start"
                enabled: svc.dockerAvailable && (svc.mainContainer === "paused" || (!svc.mainPresent && !svc.tempPresent))
                onClicked: svc.startMain()
              }

              LabeledButton {
                label: "Pause now"
                enabled: svc.mainContainer === "running" && svc.daemonOnline
                onClicked: svc.pauseMain()
              }

              LabeledButton {
                label: "Stop"
                enabled: svc.mainPresent
                onClicked: svc.stopMain()
              }

              LabeledButton {
                label: "Reset timer"
                enabled: svc.daemonOnline && svc.mainPresent
                onClicked: svc.resetTimer()
              }

              LabeledButton {
                label: svc.daemonState === "disabled" ? "Auto-pause on" : "Keep awake (∞)"
                emphasized: svc.daemonState === "disabled"
                enabled: svc.daemonOnline && svc.mainContainer === "running"
                onClicked: svc.toggleKeepAwake()
              }

              // Idle timeout stepper (±5m, Apply) — same controls the Docker
              // widget used to carry for the winapps project.
              Row {
                spacing: Style.space(2)
                visible: svc.daemonOnline

                PanelActionButton {
                  iconText: "󰍴"
                  tooltipText: "Decrease 5 min"
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  onClicked: root.stepMinutes = Math.max(5, root.stepMinutes - 5)
                }

                Rectangle {
                  implicitWidth: stepValText.implicitWidth + Style.space(10)
                  implicitHeight: Style.space(22)
                  radius: Style.cornerRadius
                  anchors.verticalCenter: parent.verticalCenter
                  color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.1)

                  Text {
                    id: stepValText
                    anchors.centerIn: parent
                    text: root.stepMinutes + "m"
                    textFormat: Text.PlainText
                    color: root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    font.bold: true
                  }
                }

                PanelActionButton {
                  iconText: "󰐕"
                  tooltipText: "Increase 5 min"
                  foreground: root.foreground
                  fontFamily: root.fontFamily
                  onClicked: root.stepMinutes = root.stepMinutes + 5
                }

                PanelActionButton {
                  iconText: "󰄬"
                  tooltipText: "Apply " + root.stepMinutes + "m timeout"
                  foreground: root.accent
                  fontFamily: root.fontFamily
                  onClicked: svc.applyTimeout(root.stepMinutes, svc.mainContainer === "running")
                }

                Text {
                  text: "idle timeout"
                  textFormat: Text.PlainText
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  anchors.verticalCenter: parent.verticalCenter
                }
              }

              LabeledButton {
                label: "RDP"
                enabled: svc.dockerAvailable && !svc.tempPresent
                onClicked: svc.rdpMain()
              }

              LabeledButton {
                label: "Web console"
                enabled: svc.mainPresent
                onClicked: svc.webMain()
              }

              LabeledButton {
                label: "Logs"
                enabled: svc.mainPresent
                onClicked: svc.logsMain()
              }
            }
          }

          // Disposable VM section
          Column {
            width: parent.width
            spacing: Style.space(4)

            PanelSeparator { foreground: root.foreground }

            PanelSectionHeader {
              text: "TEMP VM"
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Column {
              width: parent.width
              spacing: Style.space(2)

              StatCell { width: parent.width; label: "Container"; value: svc.tempContainer }
              StatCell {
                width: parent.width
                label: "Golden"
                value: svc.goldenPresent
                  ? Qt.formatDateTime(new Date(svc.goldenCapturedAt * 1000), "yyyy-MM-dd HH:mm") + (svc.goldenIso !== "" ? " · " + svc.goldenIso : "")
                  : "not captured"
              }
            }

            Text {
              textFormat: Text.PlainText
              width: parent.width
              text: svc.backend === "proxmox"
                ? "Linked clone · destroyed on stop · no auto-pause."
                : "Golden: seconds · ISO: ~6 min · wiped on stop · no auto-pause."
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
            }

            Text {
              textFormat: Text.PlainText
              visible: svc.mainPresent
              width: parent.width
              text: "Main VM is running (exclusive)."
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
            }

            Flow {
              width: parent.width
              spacing: Style.space(6)

              LabeledButton {
                label: svc.goldenPresent ? "Start from golden" : "Start from ISO"
                enabled: svc.dockerAvailable && !svc.mainPresent && !svc.tempPresent
                onClicked: svc.tempStartGolden()
              }

              LabeledButton {
                label: svc.backend === "proxmox"
                  ? (root.tempReinstallArmed ? "Confirm recreate" : "Recreate clone")
                  : (root.tempReinstallArmed ? "Confirm reinstall (~6 min)" : "Reinstall OS")
                armed: root.tempReinstallArmed
                enabled: svc.dockerAvailable && !svc.mainPresent && !svc.tempPresent
                onClicked: root.armTempReinstall()
              }

              LabeledButton {
                label: svc.backend === "proxmox"
                  ? (root.tempSnapshotArmed ? "Confirm promotion" : "Promote to golden")
                  : (root.tempSnapshotArmed ? "Confirm snapshot" : "Snapshot golden")
                armed: root.tempSnapshotArmed
                enabled: svc.dockerAvailable && svc.tempPresent
                onClicked: root.armTempSnapshot()
              }

              LabeledButton {
                label: root.tempDownArmed ? "Confirm wipe" : "Stop & wipe"
                armed: root.tempDownArmed
                enabled: svc.tempPresent
                onClicked: root.armTempDown()
              }

              LabeledButton {
                label: "RDP"
                enabled: svc.tempContainer === "running"
                onClicked: svc.tempRdp()
              }

              LabeledButton {
                label: "Web console"
                enabled: svc.tempPresent
                onClicked: svc.tempWeb()
              }

              LabeledButton {
                label: "Logs"
                enabled: svc.tempPresent
                onClicked: svc.tempLogs()
              }
            }
          }
        }
      }
    }
  }

  component StatCell: RowLayout {
    id: cell
    required property string label
    required property string value
    Layout.fillWidth: true
    spacing: Style.space(6)

    Text {
      text: cell.label
      textFormat: Text.PlainText
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      Layout.preferredWidth: Style.space(62)
    }

    Text {
      text: cell.value
      textFormat: Text.PlainText
      color: root.foreground
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      elide: Text.ElideRight
      Layout.fillWidth: true
    }
  }

  component LabeledButton: Rectangle {
    id: btn
    property string label: ""
    property bool armed: false
    property bool emphasized: false
    signal clicked()

    readonly property color btnFg: !btn.enabled ? root.dim
      : (btn.armed ? root.urgent : (btn.emphasized ? root.accent : root.foreground))

    implicitWidth: btnText.implicitWidth + Style.space(10)
    implicitHeight: Style.space(26)
    radius: Style.cornerRadius
    color: btn.armed
      ? Qt.rgba(root.urgent.r, root.urgent.g, root.urgent.b, 0.18)
      : (mouseArea.containsMouse && btn.enabled
         ? Style.hoverFillFor(root.foreground, root.accent)
         : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.06))
    border.color: btn.armed ? root.urgent : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.12)
    border.width: 1
    opacity: btn.enabled ? 1 : 0.55

    Text {
      id: btnText
      anchors.centerIn: parent
      text: btn.label
      textFormat: Text.PlainText
      color: btn.btnFg
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      font.bold: btn.armed
    }

    MouseArea {
      id: mouseArea
      anchors.fill: parent
      hoverEnabled: true
      enabled: btn.enabled
      cursorShape: Qt.PointingHandCursor
      onClicked: btn.clicked()
    }
  }
}
