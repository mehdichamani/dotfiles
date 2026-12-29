.pragma library

// How old state.json may be before the idle daemon counts as offline.
// The daemon writes on every state change plus a heartbeat every 60s,
// so 120s tolerates two missed heartbeats (e.g. right after suspend).
var DAEMON_STALE_SEC = 120;

// Parse the text of ${XDG_RUNTIME_DIR}/winapps/state.json.
// Returns { online: bool, state: object } — state is {} when missing/empty.
function parseStateOutput(text, nowSec) {
    var empty = { online: false, state: {} };
    var t = String(text || "").trim();
    if (!t || t === "{}") return empty;
    try {
        var obj = JSON.parse(t);
        if (!obj || typeof obj !== "object") return empty;
        var ts = parseInt(obj.timestamp, 10) || 0;
        var online = ts > 0 && (nowSec - ts) <= DAEMON_STALE_SEC;
        return { online: online, state: obj };
    } catch (e) {
        return empty;
    }
}

// Parse `winapps_backend.py status --json` output (local Docker or Proxmox
// backend). Returns the same fields the widget already used plus backend
// metadata and golden-image info (Proxmox template or local meta.json).
function parseBackendStatus(text) {
    var res = {
        backend: "local", available: false, main: "none", temp: "none",
        goldenPresent: false, goldenCapturedAt: 0, goldenIso: "", goldenCopyMode: ""
    };
    var t = String(text || "").trim();
    if (!t || t === "BACKEND_DOWN") return res;
    try {
        var obj = JSON.parse(t);
        if (!obj || typeof obj !== "object") return res;
        res.backend = String(obj.backend || "local");
        res.available = obj.available === true;
        res.main = String(obj.main || "none").toLowerCase();
        res.temp = String(obj.temp || "none").toLowerCase();
        var g = obj.golden || {};
        res.goldenPresent = g.present === true;
        res.goldenCapturedAt = parseInt(g.captured_at, 10) || 0;
        res.goldenIso = String(g.iso || "");
        res.goldenCopyMode = String(g.copy_mode || "");
        if (res.goldenCapturedAt <= 0) res.goldenPresent = false;
    } catch (e) {
        res.available = false;
    }
    return res;
}

// Parse legacy `docker inspect` output (kept for compatibility).
// Lines look like "/WinApps running"; a literal DOCKER_DOWN line means the
// docker daemon itself did not answer.
function parseInspectOutput(text) {
    var res = { main: "none", temp: "none", dockerDown: false };
    var lines = String(text || "").split("\n");
    for (var i = 0; i < lines.length; i++) {
        var line = lines[i].trim();
        if (!line) continue;
        if (line === "DOCKER_DOWN") { res.dockerDown = true; continue; }
        var parts = line.split(/\s+/);
        if (parts.length < 2) continue;
        var name = parts[0].replace(/^\//, "");
        var status = String(parts[1] || "none").toLowerCase();
        if (name === "WinApps") res.main = status;
        else if (name === "WinAppsTemp") res.temp = status;
    }
    return res;
}

// A container counts as "on" for the bar icon while it exists in a live
// or frozen state (paused still means the VM is there, just frozen).
function isPresent(status) {
    return status === "running" || status === "paused" || status === "restarting";
}

// "idle" -> "Idle", "paused" -> "Paused", anything else -> "Stopped"-ish raw label.
function stateLabel(state) {
    switch (String(state || "")) {
        case "active": return "Active";
        case "idle": return "Idle";
        case "disabled": return "Auto-pause off";
        case "paused": return "Paused";
        case "stopped": return "Stopped";
        default: return String(state || "Unknown");
    }
}

// Seconds -> "M:SS" (e.g. 25:00, 4:07).
function formatRemaining(sec) {
    var s = Math.max(0, Math.floor(sec || 0));
    var m = Math.floor(s / 60);
    var r = s % 60;
    return m + ":" + (r < 10 ? "0" : "") + r;
}
