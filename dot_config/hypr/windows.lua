-- Window rules: floating, scratchpad, and workspace assignments.

-- =============================================================================
-- Scratchpad (Super+S)
-- =============================================================================
o.window("PattN", { float = true, size = { 1047, 688 }, workspace = "special:scratchpad" })
o.window("com.arman.firefoxvpn", { float = true, size = { 400, 521 }, workspace = "special:scratchpad" })
o.window("Windscribe", { float = true, center = true, size = { 1048, 734 }, workspace = "special:scratchpad" })

-- =============================================================================
-- Floating Windows
-- =============================================================================
-- o.window("org.gnome.Nautilus", { float = true })
o.window({ class = "^folio$" }, { float = true })
o.window("io.github.maremon7415.Obsidra", { float = true })
o.window("org.gnome.Loupe", { tag = "+floating-window" })
o.window("org.localsend.localsend_app", { float = true, size = { 418, 648 }, move = { 20, 51 } })
o.window({ class = "^org\\.remmina\\.Remmina$", title = "^Remmina Remote Desktop Client$" }, { float = true, size = { 683, 396 }, move = { 27, 525 } })

-- =============================================================================
-- Workspace Assignments
-- =============================================================================
-- o.window("antigravity", { workspace = "1" })
o.window("com.microsoft.VSCode", { workspace = "2" })
o.window("md.obsidian.Obsidian", { workspace = "5" })
o.window("firefox", { workspace = "1" })
o.window("org.remmina.Remmina", { workspace = "7" })
o.window("(xfreerdp|xfreerdp3|wlfreerdp|FreeRDP)", { workspace = "7" })
o.window("gliff", { workspace = "7" })
o.window("zuno", { workspace = "8" })
o.window("montop", { workspace = "8" })
