-- The keys of the dashboard as actions of Rex: in the command palette, and in the menu of a right click on a row (Rex 1.1.0-preview.5 or
-- later). An action presses its key, so it does exactly what the key does, questions first included. The keys themselves still go
-- through key() in init.lua: rex.bind can give an action another key as well, but not take the one here away.
local M = {}
local NEW = rex.fs ~= nil                             -- an older Rex refuses a block with these; its keys and the menu drawn here still work

local function on_item(k, no)                          -- applies when that key works on the item the cursor is on
  return function(m, e) for _, x in ipairs(e.item_keys(m)) do if x[1] == k then return true end end return false, no end
end
local function kind(k, want, no)                       -- the same, for a key with two meanings
  local works = on_item(k, no)
  return function(m, e)
    local it = e.current(m)
    if not it or not want(it) then return false, no end
    return works(m, e)
  end
end
local function agent(it) return it.agent ~= nil end
local function pr(it) return it.pr ~= nil end

-- name, key, title, what it does, more: when (does it apply now), checked (is it on)
local LIST = {
  { "open_item", "enter", "Open Selected Item", "Goes to the agent, or asks how to open the job, session or pull request", when = function(m, e) return e.current(m) ~= nil, "nothing is selected" end },
  { "message_agent", "m", "Message or Answer Agent", "Writes to the selected agent, or hands a failed job or a pull request to one", when = on_item("m", "m is for an agent, a failed job, or a pull request with a problem") },
  { "agent_window", "o", "Show Agent's Window Here", "The selected agent's own window, floating over the dashboard", when = kind("o", agent, "o is for an agent or a pull request") },
  { "browser", "o", "Open Pull Request in Browser", "On your own computer", when = kind("o", pr, "o is for an agent or a pull request") },
  { "review", "t", "Review Changes in tuicr", "The pull request, or what changed in the folder of the selected item", when = on_item("t", "no folder is known for this") },
  { "gh_dash", "d", "Open gh dash Here", "On the pull request, or in the folder of the selected item", when = on_item("d", "no folder is known for this") },
  { "new_shell", "s", "New Shell in Corral Session", "In a floating pane", when = on_item("s", "s is for a running corral session") },
  { "run_again", "R", "Run Job or Session Again", "Shows the command of a finished job; enter submits it. Starts an ended corral session", when = on_item("R", "R is for a job or a corral session that has ended") },
  { "project_shell", "S", "Shell in Project Folder", "In a floating pane", when = on_item("S", "this belongs to no project") },
  { "clear_item", "c", "Clear or Bring Back", "A finished job or session, an agent's question, or the mark of a stalled job", when = on_item("c", "c is for what has ended, an agent's question, or a stalled job") },
  { "end_job", "x", "End Job or Corral Session...", "Asks first", when = on_item("x", "this cannot be ended from here") },
  { "needs_you", "n", "Go to What Needs You", "Again for the next one" },
  { "show_related", "0", "Show Related Items", "What belongs to the selected item, under its details", checked = function(m) return m.state.related == true end },
  { "group_by_project", "g", "Group by Project", "Instead of by kind", checked = function(m) return m.by_project == true end },
  { "hide_finished", "C", "Hide Finished Jobs", "Except the ones that failed", checked = function(m) return m.state.hide_done == true end },
  { "older", "a", "Show Jobs of the Last 7 Days", "Also cleared ones, and ended corral sessions", checked = function(m) return m.old == true end },
  { "fold_all", "Z", "Fold or Open All Groups", "" },
  { "next_project", "p", "Show Only One Project", "Again for the next one" },
  { "undo_clear", "u", "Undo Clear", "Brings the last cleared one back" },
  { "refresh", "r", "Refresh Dashboard", "Reads everything again now" },
  { "ask_login_node", "L", "Ask a Login Node for My Jobs", "Once, while Slurm does not answer on this node", when = function(m) return m.out ~= nil, "Slurm answers on this node" end },
}

local WORDS = { d = "Open gh dash", t = "Review changes in tuicr", x = "End...", S = "Project shell", ["hand over"] = "Hand to an agent", ["its window"] = "Its window, here" }      -- in the menu

-- e: functions and colors of init.lua; of: the list that a block belongs to
local function press(e, m, k) m.typing, m.help, m.choice, m.pop = nil, nil, nil, nil; e.press(m, k) end      -- or the key would go there

-- From the menu of a row. The list may have changed since the menu opened: it is done to that one, or not at all.
function M.on_row(e, m, args)
  m.msg, m.pop = nil, nil
  local it, fits = e.current(m), args.press == "enter"
  if not (it and it.key == args.on) and not e.select(m, args.on) then m.msg = "that is no longer in the list"; return m:redraw() end
  it = e.current(m)
  for _, x in ipairs(it and it.key == args.on and e.item_keys(m) or {}) do fits = fits or x[1] == args.press end
  if not fits or it.key ~= args.on then m.msg = "that no longer applies to it"; return m:redraw() end
  press(e, m, args.press)
end

function M.methods(e, of)
  if not NEW then return nil end
  local out = {}
  for _, a in ipairs(LIST) do
    local k, when, checked = a[2], a.when, a.checked
    out[a[1]] = {
      title = a[3], description = a[4], keys = k,
      when = function(self)
        local m = of(self)
        if not m then return false, "the list this belongs to is not there" end
        if when then return when(m, e) end
        return true
      end,
      checked = checked and function(self) local m = of(self); return m ~= nil and checked(m) end or nil,
      run = function(self) local m = of(self); if m then press(e, m, k) end end,
    }
  end
  out.on_row = {
    title = "Do This to a Row", description = "For the menu of a right click: presses a key on one item of the list", palette = false,
    args = { on = "string", press = "string" },
    run = function(self, args) local m = of(self); if m then M.on_row(e, m, args) end end,
  }
  return out
end

-- The menu of a right click: on a row what works on that one, elsewhere in the list what is for all of it. In the details, or
-- without a place: what works on the selected item. Rex only asks here; nothing may change before something is chosen.
local function items(e, m, self, at)
  if not m or m.typing or m.help then return {} end
  local it = e.current(m)
  local details = not at or self ~= m or m.total and at.x > e.list_width(m) or not m.total and m.single
  if not details then
    it = nil
    for _, s in ipairs(self.spots or {}) do
      if s[6] and at.x >= s[1] and at.x <= s[3] and at.y >= s[2] and at.y <= s[4] then it = m.by_key[s[6]]; break end
    end
  end
  if it then
    local out = { { "on_row", { on = it.key, press = "enter" }, title = it.agent and "Go to its pane" or "Open..." } }
    for _, x in ipairs(e.item_keys(m, it)) do
      local k, words = x[1], WORDS[x[1]] or WORDS[x[2]] or x[2]
      if k == "x" then out[#out + 1] = "-" end
      if k ~= "space" then out[#out + 1] = { "on_row", { on = it.key, press = k }, title = words:sub(1, 1):upper() .. words:sub(2), destructive = k == "x" or nil } end
    end
    return out
  end
  if details then return {} end
  local out = { "needs_you", "group_by_project", "hide_finished", "older", "fold_all", "-", "refresh" }
  if m.out then out[#out + 1] = "ask_login_node" end
  return out
end
function M.menu(e, of)
  return NEW and function(self, at) return items(e, of(self), self, at) end or nil
end

-- The same menu, drawn by the dashboard: the apps of Rex so far send it the right click and show no menu of their own.
-- m.pop: { view = the block it is in, x, y, on = the item or nil, cur, lines = { { key, words, what to do } or false for a line } }
function M.pop_open(e, m, view, x, y)
  local items = items(e, m, view, { x = x, y = y })
  if #items == 0 then m.pop = nil; return m:redraw() end
  local pop = { view = view, x = x, y = y, cur = 1, lines = {} }
  for _, o in ipairs(items) do
    if o == "-" then pop.lines[#pop.lines + 1] = false
    elseif type(o) == "table" then
      pop.on = o[2].on
      pop.lines[#pop.lines + 1] = { o[2].press, o.title, function() M.on_row(e, m, o[2]) end }
    else
      for _, a in ipairs(LIST) do if a[1] == o then pop.lines[#pop.lines + 1] = { a[2], (a.checked and a.checked(m) and "✓ " or "") .. a[3], function() press(e, m, a[2]) end } end end
    end
  end
  m.choice, m.msg = nil, nil
  if pop.on then e.select(m, pop.on) end
  m.pop = pop
  m:redraw()
end

function M.pop_draw(e, m, view, f)
  local pop = m.pop
  if not pop or pop.view ~= view then return end
  local name = pop.on and m.by_key[pop.on] and m.by_key[pop.on].name or "Whole list"      -- a folded line stands for several: say which
  local w, n = math.min(e.width(name), 40), #pop.lines
  for _, l in ipairs(pop.lines) do if l then w = math.max(w, e.width(l[2]) + e.width(l[1]) + 3) end end
  w = math.min(w + 4, f.width)
  local x, y = math.max(1, math.min(pop.x + 1, f.width - w + 1)), math.max(1, math.min(pop.y, f.height - n - 1))
  pop.x1, pop.y1, pop.x2 = x, y, x + w - 1          -- where it is, for a click
  local edge, bg = e.on(e.BAR, e.HEX.soft), e.BAR
  f:print(x, y, edge("╭" .. ("─"):rep(w - 2) .. "╮")); f:print(x + 2, y, e.on(bg, "#ffffff", true)(" " .. e.fit(name, w - 6) .. " "))
  for i, l in ipairs(pop.lines) do
    if not l then f:print(x, y + i, edge("├" .. ("─"):rep(w - 2) .. "┤"))
    else
      local b = i == pop.cur and e.SEL or bg
      f:print(x, y + i, edge("│")); f:print(x + 1, y + i, e.on(b)((" "):rep(w - 2))); f:print(x + w - 1, y + i, edge("│"))
      f:print(x + 2, y + i, e.on(b, l[1] == "x" and e.HEX.danger or "#ffffff", i == pop.cur)(e.fit(l[2], w - 5 - e.width(l[1]))))
      f:print(x + w - 2 - e.width(l[1]), y + i, e.on(b, e.HEX.key, true)(l[1]))
    end
  end
  f:print(x, y + n + 1, edge("╰" .. ("─"):rep(w - 2) .. "╯"))
end

-- j/k and enter, or the key of a line; any other key closes it and does nothing else.
function M.pop_key(m, k)
  local pop = m.pop
  local step = (k == "j" or k == "down") and 1 or (k == "k" or k == "up") and -1
  if step then
    repeat pop.cur = (pop.cur - 1 + step) % #pop.lines + 1 until pop.lines[pop.cur]
    return m:redraw()
  end
  m.pop = nil
  if k == "enter" then return pop.lines[pop.cur][3]() end
  for _, l in ipairs(pop.lines) do if l and l[1] == k then return l[3]() end end
  m:redraw()
end

-- True when the menu took this event of the mouse. A click beside it closes it, and is not a click on what is there.
function M.pop_mouse(e, m, view, ev)
  if ev.kind == "press" and ev.button == "right" then M.pop_open(e, m, view, ev.x, ev.y); return true end
  local pop = m.pop
  if not pop then return false end
  if ev.kind == "wheel" then m.pop = nil; m:redraw()
  elseif ev.kind == "press" and ev.button == "left" then
    local inside = view == pop.view and pop.x1 and ev.x >= pop.x1 and ev.x <= pop.x2 and ev.y > pop.y1 - 1 and ev.y <= pop.y1 + #pop.lines + 1
    local l = inside and pop.lines[ev.y - pop.y1]
    if l then m.pop = nil; l[3]() elseif not inside then m.pop = nil; m:redraw() end
  end
  return true
end

return M
