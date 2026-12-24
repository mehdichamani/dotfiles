-- Learn how to configure Hyprland: https://wiki.hypr.land/Configuring/Start/

-- Omarchy's bootstrap keeps path setup out of this user config.
dofile((os.getenv("OMARCHY_PATH") or "/usr/share/omarchy") .. "/default/hypr/bootstrap.lua")

-- Disable all Omarchy default bindings. Add your own in hypr/bindings.lua.
-- omarchy_default_bindings = false
--
-- Or disable only bindings for Omarchy's preinstalled apps/web apps while
-- keeping core window-manager bindings:
-- omarchy_preinstalled_bindings = false

-- Load Omarchy defaults.
require("default.hypr.omarchy")

-- Put your personal overrides in these files. They're loaded after Omarchy's
-- defaults so package updates can improve the defaults without rewriting your
-- ~/.config/hypr files.
require("hypr.input")
require("hypr.bindings")
require("hypr.looknfeel")
require("hypr.windows")

-- Toggle config flags dynamically.
require("default.hypr.toggles")

-- Add any other personal Hyprland configuration below.
-- o.window("qemu", { workspace = "5" })

-- Added by hyprmoncfg: its generated monitor rules load last, so nothing before this can override the applied layout.
do local path = os.getenv("HOME") .. "/.config/hypr/hyprmoncfg-monitors.lua"; local file = io.open(path, "r"); if file then file:close(); dofile(path) end end

-- Sharkoon SGK3 RGB follows the active keyboard layout (Persian orange, English cyan).
-- Only start the watcher on the `home` machine, where the keyboard is attached.
do
  local f = io.open(os.getenv("HOME") .. "/.config/name", "r")
  if f then
    local device = f:read("*a"):gsub("%s+", "")
    f:close()
    if device == "home" then
      o.exec_on_start(os.getenv("HOME") .. "/.local/bin/sgk3-rgb -q watch-layout")
    end
  end
end
