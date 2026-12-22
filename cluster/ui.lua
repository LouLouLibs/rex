-- Shared by the three blocks, so that keys and help work the same everywhere.
--   j/k, arrows, page up/down, home/end, G   move
--   r refresh   ? all keys   Esc back   q back, or close the block   ctrl+c close the block

local M = {}
local style = rex.tui.style
local KEY, DIM, LABEL = style{ bold = true, fg = "#ffaf5f" }, style{ fg = "#767676" }, style{ bold = true, fg = "#87d7ff" }

-- How far a key moves; the caller keeps the result within its list. home and end are larger than any list.
M.MOVE = { j = 1, down = 1, k = -1, up = -1, pagedown = 10, pageup = -10, home = -1e6, ["end"] = 1e6, G = 1e6 }

-- Print keys on one line, leaving out those that do not fit, but never the last two.
function M.keys(f, y, prefix, ...)
  local all = { ... }
  local function width(k) return rex.text.width(k[1] .. " " .. k[2]) + 2 end
  local x = f:print(2, y, DIM(prefix))
  local tail = 0
  for i = math.max(1, #all - 1), #all do tail = tail + width(all[i]) end
  for i, k in ipairs(all) do
    if i > #all - 2 or x + width(k) + tail <= f.width + 2 then
      x = f:print(x, y, KEY(k[1]))
      x = f:print(x, y, DIM(" " .. k[2] .. "  "))
    end
  end
end

function M.wrap(text, width)
  local w = rex.text.wrap(text, math.max(width, 10))
  if type(w) == "string" then
    local t = {}
    for l in (w .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end
    w = t
  end
  return w
end

-- Help fills the block while self.help is set (its value is the scroll position).
-- list holds { key, what it does } and plain strings as headings; it flows into as many columns as fit.
function M.draw_help(self, f, title, list)
  f:print(2, 1, KEY("◆ " .. title .. " keys"))
  local _, rest = f:cut_top(2)
  local body, foot = rest:cut_bottom(1)
  local cols = math.max(1, math.floor(f.width / 42))
  local w = math.floor(f.width / cols)
  local all = {}
  for _, e in ipairs(list) do
    if type(e) == "string" then all[#all + 1] = e
    else for i, l in ipairs(M.wrap(e[2], w - 13)) do all[#all + 1] = { i == 1 and e[1] or "", l } end end
  end
  list = all
  local rows = math.max(math.ceil(#list / cols), math.min(body.height, #list))
  self.help = math.max(0, math.min(self.help, rows - body.height))
  for i, e in ipairs(list) do
    local x, y = math.floor((i - 1) / rows) * w + 2, (i - 1) % rows + 1 - self.help
    if y >= 1 and y <= body.height then
      if type(e) == "string" then body:print(x, y, LABEL(e))
      else body:print(x, y, KEY(e[1])); body:print(x + 10, y, e[2]) end
    end
  end
  foot:print(2, 1, DIM(rows > body.height and "j/k for more, any other key closes this" or "any key closes this"))
end

-- True when the key was for the help screen.
function M.help_key(self, k)
  if self.help then
    if M.MOVE[k] then self.help = self.help + M.MOVE[k] else self.help = nil end
    return true
  elseif k == "?" then self.help = 0; return true end
end

return M
