-- Keep only your personal keybinding overrides here. Add new bindings or
-- unbind defaults before replacing them.

-- See current bindings and descriptions:
--   omarchy menu keybindings --print

-- To disable every Omarchy default binding, set this in
-- ~/.config/hypr/hyprland.lua before require("default.hypr.omarchy"), then add
-- only the bindings you want below:
--   omarchy_default_bindings = false

-- To disable all preinstalled app/webapp bindings, set:
--   omarchy_preinstalled_bindings = false

-- Add a new binding.
-- o.bind("SUPER + SHIFT + R", "SSH", "alacritty -e ssh your-server")

-- Change an existing binding by unbinding it first, then binding the key again.
-- This example changes SUPER+SPACE from the launcher to the Omarchy root menu.
-- hl.unbind("SUPER + SPACE")
-- o.bind("SUPER + SPACE", "Omarchy menu", "omarchy-menu toggle root")

-- Disable a default binding without replacing it.
-- hl.unbind("SUPER + SHIFT + B")

-- Logitech MX Keys examples:
-- o.bind("SUPER + SHIFT + S", nil, "omarchy-capture-screenshot")
-- o.bind("SUPER + H", nil, "voxtype record toggle")
hl.unbind("SUPER + CTRL + E")
o.bind("SUPER + PERIOD", "Emojis", "omarchy-shell shell toggle omarchy.emojis")

-- File manager (Folio) on SUPER + E (same as SUPER + SHIFT + F, floats via windows.lua)
-- (commented to use SUPER + E for Obsidra; uncomment to bring Folio back)
-- hl.unbind("SUPER + E")
-- o.bind("SUPER + E", "File Manager", { omarchy = "files" })

-- Obsidra (file manager) on SUPER + E (floats via windows.lua)
hl.unbind("SUPER + E")
o.bind("SUPER + E", "Obsidra", { launch = "obsidra" })


-- Open Omarchy menu by pressing Super alone
o.bind("SUPER + SUPER_L", "Omarchy menu", "omarchy-menu toggle", { release = true })

-- Unbind default SUPER + SPACE from Omarchy menu so Super+Space toggles keyboard layout directly via xkb
hl.unbind("SUPER + SPACE")

-- OpenCode web (start server + open browser)
hl.unbind("SUPER + A")
o.bind("SUPER + A", "OpenCode Web", os.getenv("HOME") .. "/.config/scripts/omarchy-opencode-web.sh")

-- Zuno (with proxy)
hl.unbind("SUPER + M")
o.bind("SUPER + M", "Zuno", { launch = "withproxy /usr/bin/zuno" })

-- VS Code (replaces default ChatGPT webapp)
hl.unbind("SUPER + SHIFT + A")
o.bind("SUPER + SHIFT + A", "VS Code", { launch = "code" })

-- Remmina
o.bind("SUPER + R", "Remmina", { launch = "remmina" })

-- Calculator (CTRL + numpad minus)
o.bind("CTRL + KP_Subtract", "Calculator", "omacalc")

-- Montop system monitor (CTRL + SHIFT + Escape)
o.bind("CTRL + SHIFT + ESCAPE", "Montop", { launch = "montop open" })

-- Todoist New Task Popup (SUPER + SHIFT + R)
hl.unbind("SUPER + SHIFT + R")
o.bind("SUPER + SHIFT + R", "New Task", os.getenv("HOME") .. "/.config/omarchy/plugins/mehdichamani.tasks/tasks_backend.py prompt")

-- Obsidian (SUPER + N)
hl.unbind("SUPER + N")
o.bind("SUPER + N", "Obsidian", "obsidian")

-- Telegram (SUPER + SHIFT + T)
hl.unbind("SUPER + SHIFT + T")
o.bind("SUPER + SHIFT + T", "Telegram", { launch = "Telegram" })

-- LocalSend (SUPER + SHIFT + S)
hl.unbind("SUPER + SHIFT + S")
o.bind("SUPER + SHIFT + S", "LocalSend", { launch = "localsend" })

-- WinApps Windows RDP (SUPER + SHIFT + W, replaces default Omawrite binding)
hl.unbind("SUPER + SHIFT + W")
o.bind("SUPER + SHIFT + W", "Windows RDP", "fish -c \"$HOME/projects/winapps/setup.fish rdp\"")


-- Clipboard manager (replace default Universal paste with Clipboard manager history)
hl.unbind("SUPER + V")
o.bind("SUPER + V", "Clipboard manager", "omarchy-shell shell toggle omarchy.clipboard")

-- Lock system (SUPER + L), Toggle workspace layout (SUPER + H), Show screensaver (SUPER + CTRL + L), Toggle screensaver on/off (SUPER + SHIFT + L)
hl.unbind("SUPER + L")
hl.unbind("SUPER + CTRL + L")
o.bind("SUPER + L", "Lock system", "omarchy-system-lock")
o.bind("SUPER + H", "Toggle workspace layout", "omarchy-hyprland-workspace-layout-toggle")
o.bind("SUPER + CTRL + L", "Show screensaver", "omarchy launch screensaver")
o.bind("SUPER + SHIFT + L", "Toggle screensaver", "omarchy-toggle-screensaver")

-- WezTerm (override default Tmux binding)
hl.unbind("SUPER + ALT + RETURN")
o.bind("SUPER + ALT + RETURN", "WezTerm", "setsid uwsm-app -- wezterm start --cwd \"$(omarchy-cmd-terminal-cwd)\"")

-- Theme switcher menu (SUPER + ALT + T)
o.bind("SUPER + ALT + T", "Theme menu", { menu = "theme" })

-- Theme background switcher (SUPER + ALT + B)
o.bind("SUPER + ALT + B", "Background switcher", { menu = "background" })

-- Auto-load keybindings from installed Omarchy plugins (including omalt-tab: io.github.codesmith28.omalt-tab)
local plugins_dir = os.getenv("HOME") .. "/.config/omarchy/plugins"
local p = io.popen("find " .. plugins_dir .. " -maxdepth 3 -name 'bindings.lua' 2>/dev/null")
if p then
  for file in p:lines() do
    dofile(file)
  end
  p:close()
end

