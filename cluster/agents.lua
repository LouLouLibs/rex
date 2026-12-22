-- Coding agents in every Rex session, and Slurm jobs that a corral session wants approved. What waits for you
-- comes first, and notifies once. Also warns when two agents edit the same git checkout at the same time.
--
--   rex block new com.loulou.cluster.agents
--
-- Agent states are the ones the programs report themselves (Rex's Program Status Protocol); nothing is guessed
-- from the screen. Held jobs come from corral's own records; approve.lua shows and decides them.

local C = require("cluster.common")
local U = require("cluster.ui")
local approve = require("cluster.approve")     -- held jobs, and the floating pane that decides about them
local MOVE = U.MOVE
local EVERY = 5            -- seconds between looks
local PATIENCE = 20        -- an agent must wait this long before it notifies, so prompts you answer at once stay quiet
local SHARED_EVERY, SHARED_WINDOW = 60, 3600   -- how often to look for shared checkouts, and how far back
local STATUS = C.HOME .. "/.config/rex/cluster/agents-status.lua"
local SHARED = C.HOME .. "/.config/rex/cluster/shared-folders.py"

local style = rex.tui.style
local S = {
  title = style{ bold = true, fg = "#ffaf5f" }, key = style{ bold = true, fg = "#ffaf5f" }, dim = style{ fg = "#767676" },
  label = style{ bold = true, fg = "#87d7ff" }, warn = style{ fg = "#ffaf00" }, danger = style{ bold = true, fg = "#ff5f5f" },
  good = style{ fg = "#87d787" }, busy = style{ fg = "#5fafff" }, plain = style{}, bold = style{ bold = true },
  sel = style{ bg = "#444444" },
}
-- order in the list, text, style
local LOOK = {
  held = { 1, "JOB HELD", S.danger }, permission = { 1, "APPROVE", S.danger }, question = { 1, "QUESTION", S.danger },
  auth = { 1, "LOG IN", S.danger }, blocked = { 1, "WAITING", S.danger }, error = { 2, "error", S.warn }, shared = { 2, "SHARED", S.warn },
  done = { 3, "done", S.good }, idle = { 4, "idle", S.dim }, working = { 5, "working", S.busy },
}
local function look(r) return LOOK[r.what] or { 6, r.what, S.dim } end
local function waiting(r) return look(r)[1] == 1 end

local function epoch(iso)
  local y, mo, d, h, mi, s = (iso or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
  if not y then return os.time() end
  return os.time{ year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(h), min = tonumber(mi), sec = tonumber(s) }
end
local function ago(t)
  local s = math.max(0, os.time() - t)
  return s < 60 and s .. "s" or s < 3600 and math.floor(s / 60) .. "m" or s < 86400 and ("%dh%02dm"):format(math.floor(s / 3600), math.floor(s % 3600 / 60))
    or math.floor(s / 86400) .. "d"
end

local function who(r) return (r.app or ""):lower():find("codex", 1, true) and "Codex" or (r.app or ""):lower():find("claude", 1, true) and "Claude" or "An agent" end

-- ------------------------------------------------------------------ data
local function rebuild(self)
  local rows = {}
  for _, r in ipairs(self.agents) do rows[#rows + 1] = r end
  for _, r in ipairs(self.held) do rows[#rows + 1] = r end
  for _, r in ipairs(self.shared) do if not self.state.ignore[r.root] then rows[#rows + 1] = r end end
  table.sort(rows, function(a, b)
    if look(a)[1] ~= look(b)[1] then return look(a)[1] < look(b)[1] end
    if a.since ~= b.since then
      if waiting(a) then return a.since < b.since end        -- whoever has waited longest
      return a.since > b.since
    end
    return a.id < b.id
  end)
  self.rows = rows
  for i, r in ipairs(rows) do if r.id == self.sel_id then self.cur = i; break end end
  self.cur = math.max(1, math.min(self.cur, math.max(#rows, 1)))

  for _, r in ipairs(rows) do
    if r.what == "shared" and C.first(self, r.key) then
      C.notify(self, "Two agents are editing one checkout", r.name .. ": " .. r.text)
    end
  end
  local fresh = {}
  for _, r in ipairs(rows) do
    if waiting(r) and (r.what == "held" or os.time() - r.since >= PATIENCE) and C.first(self, r.id .. " " .. r.since) then
      fresh[#fresh + 1] = r
    end
  end
  if #fresh == 1 then
    local r = fresh[1]
    C.notify(self, r.what == "held" and "Job needs your approval" or who(r) .. (r.what == "permission" and " needs approval" or " is waiting for you"),
      r.where .. ": " .. (r.text ~= "" and r.text or r.name))
  elseif #fresh > 1 then C.notify(self, #fresh .. " things need you", fresh[1].where .. ": " .. fresh[1].name .. ", ...") end
end

local function load_agents(self)
  C.run(self, "agents", { "env", "REX_AUTOSTART=0", "rex", "do", STATUS }, function(out, err)
    self.err = err
    if not out then return end
    local agents = {}
    for line in out:gmatch("[^\n]+") do
      local ok, p = pcall(rex.json.decode, line)
      if ok and type(p) == "table" then
        -- The record without an id is the program itself; the others are its background tasks. One of those can
        -- be the part that waits for you.
        local root, block, tasks = nil, nil, 0
        for _, r in ipairs(p.records) do
          if r.state == "blocked" and (not block or not r.id) then block = r end
          if not r.id then root = r elseif r.state == "working" then tasks = tasks + 1 end
        end
        local r = block or root or p.records[1]
        agents[#agents + 1] = { id = p.block_id, session_id = p.session_id, window_id = p.window_id, where = p.session,
          name = p.title ~= "" and p.title or p.label, app = r.effective_app or r.app, tasks = tasks, since = epoch(r.updated_at),
          what = r.state == "blocked" and (r.kind or "blocked") or r.state, text = r.msg or r.title or "" }
      end
    end
    self.agents, self.at = agents, os.date("%H:%M:%S")
    rebuild(self)
  end)
end

local function load_shared(self)
  C.run(self, "shared", { "nice", "/usr/bin/python3", "-I", SHARED, C.HOME, tostring(SHARED_WINDOW) }, function(out, err)
    if not out then self.msg = "shared folders: " .. err; return end
    local shared = {}
    for line in out:gmatch("[^\n]+") do
      local ok, p = pcall(rex.json.decode, line)
      if ok and type(p) == "table" then
        local names, ids = {}, {}
        for i, a in ipairs(p.agents) do names[i], ids[i] = a.name, a.id end
        table.sort(ids)
        local both = #p.both
        shared[#shared + 1] = { id = "shared " .. p.root, key = "shared " .. p.root .. " " .. table.concat(ids, " "), what = "shared",
          root = p.root, agents = p.agents, both = p.both, tasks = 0, since = p.agents[1].last,
          where = p.root:match("([^/]*)/[^/]*$") or "", name = p.root:match("[^/]*$"),
          text = table.concat(names, " + ") .. (both > 0 and (", %d file%s in common"):format(both, both == 1 and "" or "s") or "") }
      end
    end
    self.shared = shared
    rebuild(self)
  end, 50)
end

local function load_held(self) approve.load(self, function() rebuild(self) end) end

-- ------------------------------------------------------------------ actions
-- Show a pane: focus it, then ask the Rex app to switch to its session and window.
local function jump(self, r)
  local at = { session_id = r.session_id }
  local ok, err = rex.call("session.attach", at)
  if ok then ok, err = rex.call("session.focus_block", { session_id = r.session_id, block_id = r.id }) end
  if not ok then self.msg = "could not go there: " .. tostring(err); return end
  local list = rex.call("client.list", {})
  local app
  for _, c in ipairs(list and list.clients or {}) do
    if c.info and c.info.kind == "app" then app = app or c.client_id end
  end
  -- with several apps connected, the one this block is shown in
  local me = rex.block(self.id)
  if me then
    local bs = rex.call("session.list_blocks", { session_id = me.session_id })
    for _, b in ipairs(bs and bs.blocks or {}) do
      if b.block_id == self.id then
        for _, c in ipairs(list and list.clients or {}) do
          if c.client_id == b.owner and c.info and c.info.kind == "app" then app = b.owner end
        end
      end
    end
  end
  if not app then self.msg = "focused it, but no Rex app is connected to show it"; return end
  ok, err = rex.call("client.perform", { client_id = app, action = "session.select", timeout_ms = 3000,
    args = { session_id = r.session_id, window_id = r.window_id } })
  if not ok then self.msg = "the Rex app did not switch: " .. tostring(err) end
end

-- ------------------------------------------------------------------ drawing
local function keys_line(f, y, ...) U.keys(f, y, "", ...) end

local function draw_shared(self, f)
  local r = self.look
  f:print(2, 1, S.warn(#r.agents .. " agents are editing the same checkout"))
  f:print(2, 2, S.label(r.root))
  local _, rest = f:cut_top(3)
  local body, foot = rest:cut_bottom(2)
  local top, files = body:cut_top(math.min(#r.agents + 2, body.height))
  top:list{ items = r.agents, columns = { { title = " Agent", max_width = 44 }, { title = "Corral", max_width = 20 },
      { title = "Edits", align = "right" }, { title = "Last edit", align = "right" } },
    row = function(a) return { " " .. a.name, a.where, tostring(a.edits), ago(a.last) .. " ago" } end }
  if #r.both == 0 then files:print(2, 1, S.dim("No file was edited by more than one of them in the last hour."))
  else
    files:print(2, 1, S.danger("Edited by more than one of them:"))
    for i = 1, math.min(#r.both, files.height - 1) do files:print(4, i + 1, r.both[i]) end
  end
  keys_line(foot, 2, { "i", "stop warning about this checkout" }, { "Esc/q", "back" })
end

local HELP = {
  "Agents", { "enter", "go to the pane, or review the job" }, { "n", "next one waiting; again for the one after" },
  { "I", "bring ignored checkouts back" }, { "r", "refresh now" },
  "A shared checkout", { "i", "stop warning about it" },
  "Move", { "j/k", "down, up" }, { "PgUp/PgDn", "ten rows" }, { "home/end", "first, last" }, { "q", "back, or close the block" },
}

local function draw(self, f)
  if self.help then return U.draw_help(self, f, "Agents", HELP) end
  if self.look then return draw_shared(self, f) end
  local n = 0
  for _, r in ipairs(self.rows) do if waiting(r) then n = n + 1 end end
  local x = f:print(2, 1, S.title("◆ Agents"))
  x = f:print(x + 2, 1, n > 0 and S.danger(n .. " need" .. (n == 1 and "s" or "") .. " you") or S.dim("nothing needs you"))
  if self.err or self.held_err then f:print(x + 2, 1, S.warn(self.err or "held jobs: " .. self.held_err)) end
  local _, rest = f:cut_top(2)
  -- the whole message of the selected row, which the table has no room for
  local r = self.rows[self.cur]
  local text = {}
  if r and r.text ~= "" and f.height >= 9 then
    text = U.wrap((r.text:gsub("%c", " ")), f.width - 4)
    if #text > 3 then text = { text[1], text[2], text[3] .. " …" } end
  end
  local body, foot = rest:cut_bottom(2 + #text)
  local st = r and waiting(r) and S.danger or S.label
  for i, l in ipairs(text) do foot:print(2, i, st(l)) end
  _, foot = foot:cut_top(#text)
  if #self.rows == 0 then body:print(2, 1, S.dim(self.at and "No agents running." or "Loading..."))
  else
    local wide = f.width >= 100
    local cols = { { title = " State", min_width = 9 }, { title = "Where", max_width = wide and 20 or 12 }, { title = "Name", max_width = wide and 44 or 24 },
      { title = "For", align = "right" } }
    if wide then cols[#cols + 1] = { title = "What", max_width = math.max(20, f.width - 86) } end
    body:list{ items = self.rows, columns = cols, selected = self.cur, selected_style = S.sel,
      row = function(r)
        local l = look(r)
        local cells = { l[3](" " .. l[2]), r.where, r.name .. (r.tasks > 0 and (" +%d"):format(r.tasks) or ""), ago(r.since) }
        if wide then cells[#cells + 1] = S.dim((r.text:gsub("%c", " "))) end
        return cells
      end }
  end
  if self.msg then foot:print(2, 1, S.warn(self.msg)) end
  keys_line(foot, 2, { "enter", r and (r.job and "review job" or r.root and "show who") or "go to pane" }, { "n", "next waiting" }, { "?", "all keys" }, { "q", "close" })
end

-- ------------------------------------------------------------------ keys
local function open_row(self, r)
  if not r then return end
  if r.job then approve.open(self, r.job) elseif r.root then self.look = r else jump(self, r) end
end

rex.block_type{
  name = "com.loulou.cluster.agents",
  title = "Agents",
  description = "Coding agents in every session, and corral jobs waiting for approval.",
  create = function(self)
    self.agents, self.held, self.shared, self.rows, self.cur = {}, {}, {}, {}, 1
    self.state.ignore = self.state.ignore or {}          -- checkouts that are shared on purpose
    self:set_title("Agents")
    C.tidy()
    self:every(0.2, function() if next(self.jobs_running or {}) then C.collect(self) end end)
    self:every(EVERY, function() load_agents(self) end)
    self:every(EVERY * 2, function() load_held(self) end)
    self:every(SHARED_EVERY, function() load_shared(self) end)
    load_agents(self); load_held(self); load_shared(self)
  end,
  key = function(self, ev)
    local k = ev.text or ev.key
    if k == "ctrl+c" then return self:close() end
    if U.help_key(self, k) then return self:redraw() end
    self.msg = nil
    if self.look then
      if k == "i" then
        self.state.ignore[self.look.root] = true
        self.msg = "no more warnings about " .. self.look.root:match("[^/]*$") .. "; I brings ignored checkouts back"
        self.look = nil; rebuild(self)
      elseif k == "esc" or k == "q" then self.look = nil end
      return self:redraw()
    end
    if k == "q" then return self:close()
    elseif MOVE[k] then
      self.cur = math.max(1, math.min(self.cur + MOVE[k], math.max(#self.rows, 1)))
      self.sel_id = self.rows[self.cur] and self.rows[self.cur].id
    elseif k == "enter" then open_row(self, self.rows[self.cur])
    elseif k == "n" then
      local first, after, passed                 -- the one after the last one opened with n, then around again
      for i, w in ipairs(self.rows) do
        if waiting(w) then
          first = first or i
          if passed and not after then after = i end
          if w.id == self.n_last then passed = true end
        end
      end
      local i = after or first
      if i then self.cur, self.n_last, self.sel_id = i, self.rows[i].id, self.rows[i].id; open_row(self, self.rows[i])
      else self.msg = "nothing is waiting for you" end
    elseif k == "I" then self.state.ignore = {}; self.msg = "watching every checkout again"; rebuild(self)
    elseif k == "r" then load_agents(self); load_held(self); load_shared(self) end
    self:redraw()
  end,
  draw = draw,
}
