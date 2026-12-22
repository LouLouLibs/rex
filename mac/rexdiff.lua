-- "rexdiff install" wrote this file. To remove it, run "rexdiff uninstall".
--
-- These are your settings of rexdiff. For help, see the user guide:
-- https://github.com/rednafi/rexdiff/blob/master/.doc/user.md#12-change-the-settings
-- To change a setting, edit it, then run "rex config reload".
-- rexdiff does not change this file. The action is in rexdiff_toggle.lua.
local settings = {
  -- key = "shift+cmd+r", -- the key of the toggle, or false for none
  placement = "overlay", -- split, zoomed, tab, or overlay
  -- direction = "right", -- of the split: right or down
  -- layout = "unified", -- or split
  editor = "/opt/homebrew/bin/hx {file}:{line}", -- e opens the file at the cursor line
}

-- The size of the overlay, as { x, y, width, height } fractions of the
-- window. rexdiff_toggle.lua uses { 0.04, 0.04, 0.92, 0.92 }; this swaps
-- its bounds only while the rexdiff action runs.
local overlay_bounds = { 0.125, 0.125, 0.75, 0.75 }

local register = rex.action
local function action_with_bounds(spec)
  if spec.name == "rexdiff_toggle" and spec.run then
    local run = spec.run
    spec.run = function(...)
      local new_layer = rex.session.new_layer
      rex.session.new_layer = function(opts)
        opts.bounds = overlay_bounds
        return new_layer(opts)
      end
      local ok, res = pcall(run, ...)
      rex.session.new_layer = new_layer
      if not ok then error(res, 0) end
      return res
    end
  end
  return register(spec)
end

-- rexdiff_toggle.lua has the toggle action, and rexdiff writes it. If it
-- fails, the rest of Rex's config still loads, and the key shows why.
local ok, err = pcall(function()
  rex.action = action_with_bounds
  local done, e = pcall(function() require("rexdiff_toggle")(settings) end)
  rex.action = register
  if not done then error(e, 0) end
end)
if not ok then
  rex.action{ name = "rexdiff_toggle", title = "Toggle rexdiff",
    run = function() error("rexdiff: " .. tostring(err), 0) end }
  local key = type(settings) == "table" and settings.key
  if key == nil then key = "shift+cmd+r" end
  if key then rex.bind(key, "rexdiff_toggle") end
end
