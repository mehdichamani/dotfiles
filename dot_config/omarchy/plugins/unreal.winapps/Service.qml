import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import "WinAppsHelper.js" as Helper

// Data + actions layer for the WinApps bar widget.
//
// There is deliberately no daemon/collector process of our own: the existing
// winapps-idle daemon (projects/winapps) already maintains state.json and
// accepts commands on ~/.config/winapps/daemon.sock, and the winapps backend
// probe (winapps_backend.py status --json) is the ground truth for both VMs
// (local Docker containers or Proxmox VMs). This service only spawns
// short-lived reader processes on a timer (15s closed, 5s while the panel is
// open) plus one refresh shortly after every action.
Item {
  id: root

  property var settings: ({})
  property bool opened: false

  // Last parsed ${XDG_RUNTIME_DIR}/winapps/state.json ({} when unavailable).
  property var winappsState: ({})
  property bool daemonOnline: false

  // VM states: "running" | "paused" | "exited" | "none" (backend-normalized).
  property string mainContainer: "none"
  property string tempContainer: "none"
  property bool dockerAvailable: true
  property string backend: "local"
  property bool isRefreshing: false
  property string actionStatus: ""
  property string lastError: ""

  readonly property bool mainPresent: Helper.isPresent(mainContainer)
  readonly property bool tempPresent: Helper.isPresent(tempContainer)

  // Bar mode: the two VMs are exclusive, so at most one is ever present.
  readonly property string mode: mainPresent ? "main" : (tempPresent ? "temp" : "off")

  readonly property string daemonState: String((winappsState || {}).state || "stopped")
  readonly property int stateRemaining: parseInt((winappsState || {}).remaining, 10) || 0
  readonly property int stateTimestamp: parseInt((winappsState || {}).timestamp, 10) || 0
  readonly property int baseTimeout: parseInt((winappsState || {}).base_timeout, 10) || 1800
  readonly property int activeWindows: parseInt((winappsState || {}).active_windows, 10) || 0
  readonly property int sessions: parseInt((winappsState || {}).sessions, 10) || 0

  // Golden image of the disposable VM (written by `setup.fish
  // temp-snapshot`); meta.json sits next to the machine-local storage.
  property bool goldenPresent: false
  property int goldenCapturedAt: 0
  property string goldenIso: ""
  property string goldenCopyMode: ""

  readonly property string home: Quickshell.env("HOME") || ""
  readonly property string setupFish: home + "/projects/winapps/setup.fish"
  readonly property string daemonSock: home + "/.config/winapps/daemon.sock"

  function refresh() {
    if (!stateProc.running) stateProc.running = true;
    if (!inspectProc.running) inspectProc.running = true;
  }

  function runCmd(cmd, statusText) {
    if (actionProc.running) return;
    actionStatus = statusText || "";
    lastError = "";
    actionProc.command = ["bash", "-c", cmd];
    actionProc.running = true;
    actionRefreshTimer.restart();
  }

  // --- idle-daemon socket commands (fixed whitelist; minutes are validated
  // integers before they ever reach the string) ---
  function daemonCmdString(cmd) {
    var py = "import socket; s=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM); s.settimeout(2); s.connect('"
      + daemonSock + "'); s.sendall(b'" + cmd + "\\n'); s.close()";
    return "python3 -c \"" + py + "\" >/dev/null 2>&1";
  }

  function sendDaemonCmd(cmd) {
    if (["reset", "cancel", "pause", "resume", "stop"].indexOf(cmd) === -1) return;
    runCmd(daemonCmdString(cmd), "Sent '" + cmd + "' to the WinApps daemon…");
  }

  function applyTimeout(minutes, alsoCurrent) {
    var m = Math.round(Number(minutes));
    if (!isFinite(m) || m < 1 || m > 1440) return;
    var cmd = daemonCmdString("set_timeout " + m);
    if (alsoCurrent) cmd += " && " + daemonCmdString("set_current " + m);
    runCmd(cmd, "Idle timeout set to " + m + " min…");
  }

  // --- main VM (WinApps, guarded by the idle daemon) ---
  function startMain() {
    if (mainContainer === "paused") { sendDaemonCmd("resume"); return; }
    if (tempPresent) return; // exclusive mode; also enforced by setup.fish
    runCmd(Util.shellQuote(setupFish) + " up", "Starting Windows VM…");
  }

  function stopMain() {
    runCmd(Util.shellQuote(setupFish) + " down", "Stopping Windows VM…");
  }

  function pauseMain() { sendDaemonCmd("pause"); }
  function resumeMain() { sendDaemonCmd("resume"); }
  function resetTimer() { sendDaemonCmd("reset"); }

  function toggleKeepAwake() {
    sendDaemonCmd(daemonState === "disabled" ? "reset" : "cancel");
  }

  function rdpMain() { runCmd(Util.shellQuote(setupFish) + " rdp", "Connecting RDP…"); }
  function webMain() { runCmd(Util.shellQuote(setupFish) + " web", "Opening console…"); }
  function logsMain() {
    runCmd("omarchy-launch-floating-terminal-with-presentation \"" + setupFish + " logs\"");
  }

  // --- disposable VM (WinAppsTemp; golden restore by default) ---
  function tempStartGolden() {
    if (mainPresent) return; // exclusive mode; also enforced by setup.fish
    var msg = backend === "proxmox"
      ? "Creating disposable linked clone…"
      : (goldenPresent ? "Restoring disposable VM from golden image…" : "No golden image yet — installing Windows from ISO (a few minutes)…");
    runCmd(Util.shellQuote(setupFish) + " temp-up", msg);
  }

  function tempReinstall() {
    if (mainPresent) return;
    runCmd(Util.shellQuote(setupFish) + " temp-up --from-iso",
      backend === "proxmox" ? "Recreating disposable linked clone…" : "Reinstalling disposable VM from ISO (a few minutes)…");
  }

  function tempSnapshot() {
    runCmd(Util.shellQuote(setupFish) + " temp-snapshot --force",
      backend === "proxmox" ? "Promoting disposable VM to golden template…" : "Saving golden image (stops the disposable VM first)…");
  }

  function tempDown() { runCmd(Util.shellQuote(setupFish) + " temp-down", "Stopping disposable VM and wiping its disk…"); }
  function tempRdp() { runCmd(Util.shellQuote(setupFish) + " temp-rdp", "Connecting RDP…"); }
  function tempWeb() { runCmd(Util.shellQuote(setupFish) + " temp-web", "Opening console…"); }
  function tempLogs() {
    runCmd("omarchy-launch-floating-terminal-with-presentation \"" + setupFish + " temp-logs\"");
  }

  Timer {
    interval: root.opened ? 5000 : 15000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  Timer {
    id: actionRefreshTimer
    interval: 1000
    repeat: false
    onTriggered: root.refresh()
  }

  // Idle-daemon state file (written by winapps-idle on changes + heartbeat).
  Process {
    id: stateProc
    command: ["bash", "-c", "cat \"${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/winapps/state.json\" 2>/dev/null || true"]
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var parsed = Helper.parseStateOutput(String(text || ""), Math.floor(Date.now() / 1000));
        root.winappsState = parsed.state;
        root.daemonOnline = parsed.online;
      }
    }
    onExited: function(code) { root.isRefreshing = false; }
  }

  // Ground truth for both VMs (Docker containers or Proxmox VMs) and the
  // golden image/template metadata, all in one backend probe.
  Process {
    id: inspectProc
    command: ["bash", "-c", "python3 \"$HOME/projects/winapps/winapps_backend.py\" status --json 2>/dev/null || echo BACKEND_DOWN"]
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var parsed = Helper.parseBackendStatus(String(text || ""));
        root.backend = parsed.backend;
        root.mainContainer = parsed.main;
        root.tempContainer = parsed.temp;
        root.dockerAvailable = parsed.available;
        root.goldenPresent = parsed.goldenPresent;
        root.goldenCapturedAt = parsed.goldenCapturedAt;
        root.goldenIso = parsed.goldenIso;
        root.goldenCopyMode = parsed.goldenCopyMode;
      }
    }
  }

  Process {
    id: actionProc
    onExited: function(code) {
      if (code !== 0 && root.actionStatus !== "") {
        root.lastError = "Last action failed (exit " + code + ")";
      }
      root.actionStatus = "";
      root.refresh();
    }
  }

  Component.onCompleted: refresh()
}
