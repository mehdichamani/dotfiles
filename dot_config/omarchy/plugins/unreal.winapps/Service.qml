import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import "WinAppsHelper.js" as Helper

// Data + actions layer for the WinApps bar widget.
//
// There is deliberately no daemon/collector process of our own: the existing
// winapps-idle daemon (projects/winapps) already maintains state.json and
// accepts commands on ~/.config/winapps/daemon.sock, and docker inspect is
// the ground truth for both VM containers (the disposable WinAppsTemp has
// no idle daemon). This service only spawns short-lived reader processes on
// a timer (10s closed, 3s while the panel is open) plus one refresh shortly
// after every action.
Item {
  id: root

  property var settings: ({})
  property bool opened: false

  // Last parsed ${XDG_RUNTIME_DIR}/winapps/state.json ({} when unavailable).
  property var winappsState: ({})
  property bool daemonOnline: false

  // Docker container states: "running" | "paused" | "restarting" | "exited" | "none".
  property string mainContainer: "none"
  property string tempContainer: "none"
  property bool dockerAvailable: true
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
    if (!goldenProc.running) goldenProc.running = true;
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
    runCmd("docker unpause WinApps >/dev/null 2>&1; docker stop -t 120 WinApps >/dev/null 2>&1", "Stopping Windows VM…");
  }

  function pauseMain() { sendDaemonCmd("pause"); }
  function resumeMain() { sendDaemonCmd("resume"); }
  function resetTimer() { sendDaemonCmd("reset"); }

  function toggleKeepAwake() {
    sendDaemonCmd(daemonState === "disabled" ? "reset" : "cancel");
  }

  function rdpMain() { runCmd(Util.shellQuote(setupFish) + " rdp", "Connecting RDP…"); }
  function webMain() { runCmd("xdg-open http://127.0.0.1:8006 >/dev/null 2>&1"); }
  function logsMain() {
    runCmd("omarchy-launch-floating-terminal-with-presentation \"docker logs -f --tail 100 WinApps\"");
  }

  // --- disposable VM (WinAppsTemp; golden restore by default) ---
  function tempStartGolden() {
    if (mainPresent) return; // exclusive mode; also enforced by setup.fish
    runCmd(Util.shellQuote(setupFish) + " temp-up", goldenPresent ? "Restoring disposable VM from golden image…" : "No golden image yet — installing Windows from ISO (a few minutes)…");
  }

  function tempReinstall() {
    if (mainPresent) return;
    runCmd(Util.shellQuote(setupFish) + " temp-up --from-iso", "Reinstalling disposable VM from ISO (a few minutes)…");
  }

  function tempSnapshot() {
    runCmd(Util.shellQuote(setupFish) + " temp-snapshot --force", "Saving golden image (stops the disposable VM first)…");
  }

  function tempDown() { runCmd(Util.shellQuote(setupFish) + " temp-down", "Stopping disposable VM and wiping its disk…"); }
  function tempRdp() { runCmd(Util.shellQuote(setupFish) + " temp-rdp", "Connecting RDP…"); }
  function tempWeb() { runCmd("xdg-open http://127.0.0.1:8007 >/dev/null 2>&1"); }
  function tempLogs() {
    runCmd("omarchy-launch-floating-terminal-with-presentation \"docker logs -f --tail 100 WinAppsTemp\"");
  }

  Timer {
    interval: root.opened ? 3000 : 10000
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

  // Ground truth for both containers. If inspect fails entirely, a
  // `docker version` probe distinguishes "daemon down" from "no containers".
  Process {
    id: inspectProc
    command: ["bash", "-c", "docker inspect -f '{{.Name}} {{.State.Status}}' WinApps WinAppsTemp 2>/dev/null || { docker version >/dev/null 2>&1 || echo DOCKER_DOWN; }"]
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var parsed = Helper.parseInspectOutput(String(text || ""));
        root.mainContainer = parsed.main;
        root.tempContainer = parsed.temp;
        root.dockerAvailable = !parsed.dockerDown;
      }
    }
  }

  // Golden-image metadata written by `setup.fish temp-snapshot`
  // (machine-local; absent until the first snapshot).
  Process {
    id: goldenProc
    command: ["bash", "-c", "cat \"$HOME/.local/state/winapps/temp-golden/meta.json\" 2>/dev/null || true"]
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var t = String(text || "").trim();
        var ok = false;
        if (t) {
          try {
            var m = JSON.parse(t);
            root.goldenCapturedAt = parseInt(m.captured_at, 10) || 0;
            root.goldenIso = String(m.iso || "");
            root.goldenCopyMode = String(m.copy_mode || "");
            ok = root.goldenCapturedAt > 0;
          } catch (e) { ok = false; }
        }
        root.goldenPresent = ok;
        if (!ok) {
          root.goldenCapturedAt = 0;
          root.goldenIso = "";
          root.goldenCopyMode = "";
        }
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
