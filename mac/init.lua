local home = os.getenv("HOME")
local function exists(path)
  local f = io.open(path, "r")
  if f then f:close() end
  return f ~= nil
end

-- Plugins below are git clones, not tracked here; skip any that are missing.
-- (A plain existence check, not pcall, so errors inside a plugin still surface.)

-- git clone https://github.com/pablasso/rex-image-paste ~/.config/rex/rex-image-paste
if exists(home .. "/.config/rex/rex-image-paste/init.lua") then
  require("rex-image-paste").setup()
  rex.bind("shift+cmd+x", "image_paste")
end

require("mac.rexdiff")
require("mac.rex_find")

-- git clone https://github.com/jspiro/rex-plugins ~/.config/rex/rex-plugins
-- (`git -C ~/.config/rex/rex-plugins pull` to update)
local tab_alt = home .. "/.config/rex/rex-plugins/plugins/tab_alternate/lua/"
if exists(tab_alt .. "tab_alternate/init.lua") then
  package.path = tab_alt .. "?/init.lua;" .. package.path
  require("tab_alternate").setup({ cross_session = true })
end
