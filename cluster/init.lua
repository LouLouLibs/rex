-- Rex blocks for the cluster: Slurm jobs, coding agents and corral sessions.
--
--   rex block new com.loulou.cluster.jobs      my jobs, running and finished
--   rex block new com.loulou.cluster.agents    coding agents, and jobs waiting for approval
--   rex block new com.loulou.cluster.corral    corral sessions
--   rex block new com.loulou.cluster.project   what is new, waiting and running in the project of this session
--   (com.loulou.cluster.approve is the floating pane those two open to approve a held job)
--
-- Loaded by the rex.plugin line in ../init.lua. After an edit to this file: rex config reload. That does not notice
-- edits to the files it loads (cluster/*.lua); for those: rex api call server.plugin_restart '{"name":"cluster"}'
-- Written for Rex 1.1.0-preview.2, whose block API is experimental and undocumented.
-- The jobs block is in slurm.lua; keys shared by all blocks are in ui.lua. The full corral ls stays one key away: m.

require("cluster.slurm")       -- the jobs block
require("cluster.agents")      -- the agents block
require("cluster.project")     -- one project, or all of them
require("cluster.dashboard")   -- opens the blocks when the server starts

local C = require("cluster.common")
local U = require("cluster.ui")
local approve = require("cluster.approve")

local HOME = C.HOME
local CORRAL = C.which("corral")
local TSPIN = HOME .. "/.local/share/cargo/bin/tspin"
local REGISTRY = HOME .. "/.local/state/microvm"
local FAST = 5            -- seconds between corral ls calls

local style = rex.tui.style
local S = {
  title = style{ bold = true, fg = "cyan" }, dim = style{ dim = true }, bold = style{ bold = true },
  good = style{ fg = "green" }, wait = style{ fg = "yellow" }, bad = style{ fg = "red" },
  alert = style{ bold = true, fg = "red" }, sel = style{ reverse = true },
}
local STATES = {
  RUNNING = S.good, COMPLETED = S.good, PENDING = S.wait, CONFIGURING = S.wait, COMPLETING = S.wait,
  SUSPENDED = S.wait, CANCELLED = S.dim, ENDED = S.dim,
}
-- A narrow pane has room for the symbol only; a state without one keeps its first two letters.
local function short_state(s)
  local icon = U.job_icon(s)
  return (STATES[s] or S.bad)(icon ~= " " and icon or s:sub(1, 2))
end
local function state_span(s)
  s = s ~= "" and s or "?"
  return (STATES[s] or S.bad)(U.job_icon(s) .. " " .. s)
end

-- ------------------------------------------------------------------ helpers
local function sh(argv, timeout)
  local r, err = rex.exec(argv, { timeout = timeout or 15 })
  if not r then return nil, err end
  if r.timed_out then return nil, argv[1]:match("[^/]*$") .. " did not answer" end
  if not r.ok then
    local msg = (r.stderr or ""):match("[^\n]+") or ("exit " .. r.code)
    return nil, argv[1]:match("[^/]*$") .. ": " .. msg
  end
  return r.stdout
end

local function split(line, sep)
  local out = {}
  for f in (line .. sep):gmatch("(.-)%" .. sep) do out[#out + 1] = (f:gsub("^%s+", ""):gsub("%s+$", "")) end
  return out
end

local function read(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a"); f:close()
  return s
end

-- Open a command in a terminal below this block.
local function open(self, label, command, cwd)
  local me, err = rex.block(self.id)
  if not me then self.msg = err; return self:redraw() end
  local sid = me.session_id
  local ok
  ok, err = rex.call("session.attach", { session_id = sid })
  if ok then
    ok, err = rex.call("session.new_split", {
      session_id = sid, anchor_id = self.id, direction = "vertical", side = "after", focus = true,
      layout = { block = { flavor = "com.superlogical.terminal.shell", label = label,
                           -- corral itself calls nickel, which is not on the Rex server's PATH; a plain shell sets its own
                           options = { command = command, cwd = cwd, env = command and { PATH = C.PATH, COLORTERM = "truecolor" } or nil } } },
    })
  end
  if ok then C.hand_over(sid, ok) end
  self.msg = not ok and ("could not open a pane: " .. tostring(err)) or nil
  self:redraw()
end

local function follow(self, label, path)
  if not path or path == "" then self.msg = "no log file known"; return self:redraw() end
  local f = io.open(path, "r")
  if not f then self.msg = "no log yet: " .. path; return self:redraw() end
  f:close()
  local t = io.open(TSPIN, "r")
  if t then t:close() end
  open(self, label, t and { TSPIN, "-f", path } or { "tail", "-n", "200", "-F", path })
end

local function move(self, n, key)
  if not U.MOVE[key] then return false end
  self.sel = math.max(1, math.min(n, (self.sel or 1) + U.MOVE[key]))
  self:redraw()
  return true
end

-- The last lines: a question, or a message above the keys. Returns the frame above them.
local function footer(self, frame, ...)
  local text = self.ask and U.wrap(self.ask.text, frame.width - 2) or self.msg and U.wrap(self.msg, frame.width - 2) or {}
  local rest, f = frame:cut_bottom(#text + 1)
  for i, l in ipairs(text) do f:print(2, i, (self.ask and S.alert or S.wait)(l)) end
  if self.ask then U.keys(f, #text + 1, "", { "y", "yes" }, { "any other key", "no" }) else U.keys(f, #text + 1, "", ...) end
  return rest
end

local function answer(self, k)
  if not self.ask then self.msg = nil; return false end
  local ask = self.ask
  self.ask = nil
  if k == "y" then ask.run() end
  self:redraw()
  return true
end

-- The job this Rex server runs in (from its cgroup). Cancelling it would end Rex and every pane.
local HOST_JOB = (read("/proc/self/cgroup") or ""):match("/job_(%d+)")

local function stamp(self)
  return S.dim(self.at and ("updated " .. self.at) or "loading...")
end

-- ------------------------------------------------------------------ corral
-- `corral ls --plain` has fixed columns, so cut each line where the header's words start.
local COLS = { "BACKEND", "PROJECT", "SESSION", "STATE", "JOB/WHERE", "LEFT", "ELAPSED", "CPUS", "MEM" }

local function corral_rows(self)
  local rows, ended = {}, 0
  for _, r in ipairs(self.rows or {}) do
    if r.live or self.all then rows[#rows + 1] = r end
    if not r.live then ended = ended + 1 end
  end
  return rows, ended
end

local function corral_load(self)
  C.run(self, "live", { CORRAL, "ls", "--all", "--plain" }, function(out, err)
    self.err = err
    if not out then return end
    local rows, at = {}, nil
    for line in out:gmatch("[^\n]+") do
      if not at then
        at = {}
        for i, c in ipairs(COLS) do at[i] = line:find(c, 1, true) end
        if #at ~= #COLS then self.err = "corral ls: unknown table format"; return end
      elseif not line:match("^%.%.%.") then
        local r = {}
        for i, c in ipairs(COLS) do
          r[c] = line:sub(at[i], (at[i + 1] or #line + 2) - 1):gsub("^%s+", ""):gsub("%s+$", "")
        end
        r.job, r.node = r["JOB/WHERE"]:match("^(%d+)@(.*)$")      -- not 123_4 or 123+1: those are more than job 123
        r.job = r.job or r["JOB/WHERE"]:match("^%d+$")
        r.live = r.STATE ~= "ENDED" and r.STATE ~= "exited" and r.STATE ~= "stale"
        rows[#rows + 1] = r
      end
    end
    local on = corral_rows(self)[self.sel or 1]
    self.rows, self.at = rows, os.date("%H:%M:%S")
    for i, r in ipairs(on and on.job and corral_rows(self) or {}) do if r.job == on.job then self.sel = i end end    -- stay on the same session
  end)
end

local function stop(self, r)
  if r.job == HOST_JOB then
    self.msg = "job " .. r.job .. " runs this Rex server; cancel it from a shell if you mean it"
    return self:redraw()
  end
  self.ask = { text = "Stop " .. r.PROJECT .. " " .. r.SESSION .. ", " .. r.STATE:lower() .. "? This runs scancel " .. r.job, run = function()
    local now                                 -- the table may have moved on since the question
    for _, x in ipairs(self.rows or {}) do if x.job == r.job then now = x end end
    if not now or not now.live then self.msg = "job " .. r.job .. " has already ended"; return end
    if now.STATE ~= r.STATE then self.msg = "job " .. r.job .. " is now " .. now.STATE:lower() .. "; press x again if you still mean it"; return end
    self.msg = "stopping " .. r.job .. "..."
    C.run(self, "scancel " .. r.job, { "scancel", r.job }, function(out, err)
      self.msg = out and "stopped " .. r.job or err
      corral_load(self)
    end)
  end }
  self:redraw()
end

-- The session's directory in corral's registry: the one whose job.id is this job.
local function corral_dir(r)
  if not r.job then return nil end
  local out = sh({ "find", REGISTRY, "-maxdepth", "5", "-name", "job.id", "-path", "*/apptainer/*" })
  for path in (out or ""):gmatch("[^\n]+") do
    if (read(path) or ""):match("%d+") == r.job then
      local dir = path:match("^(.*)/job%.id$")
      local ok, info = pcall(rex.json.decode, read(dir .. "/session.json") or "")
      return dir, ok and type(info) == "table" and info or {}
    end
  end
end

-- corral wants the policy file. The registry has a copy, so take the file that is identical to it.
local function corral_policy(dir, project)
  local want = read(dir .. "/etc/microvm-loaded.ncl")
  if not want or not project then return nil end
  local out = sh({ "find", project, "-maxdepth", "4", "-path", "*/envs/vm/*.ncl", "-not", "-path", "*/.git/*" })
  for path in (out or ""):gmatch("[^\n]+") do
    if read(path) == want then return path end
  end
end

local HELP = {
  "Sessions", { "enter", "a shell inside the session" }, { "d", "a shell in its project folder, outside" }, { "l", "follow its log" },
  { "b", "jobs its agents want approved" }, { "x", "stop it (asks first)" }, { "a", "show ended ones too" }, { "m", "the full corral ls" }, { "r", "refresh now" },
  "Move", { "j/k", "down, up" }, { "PgUp/PgDn", "ten rows" }, { "home/end", "first, last" }, { "q", "close the block" },
}
U.legend(HELP, "run", "queue", "move", "hold", "ok", "fail", "time", "mem", "node", "cancel", "idle")

rex.block_type{
  name = "com.loulou.cluster.corral",
  title = "Corral sessions",
  description = "Corral sessions: open a shell in one, follow its log, stop it.",
  create = function(self)
    self.held = {}                            -- first: the block can draw while the calls below wait
    self:set_title("Corral")
    C.tidy()
    self:every(0.2, function() if next(self.jobs_running or {}) then C.collect(self) end end)
    local function held() approve.load(self, function() end) end
    self:every(FAST, function() corral_load(self) end)
    self:every(FAST * 2, held)
    corral_load(self); held()
  end,
  key = function(self, ev)
    local k = ev.text or ev.key
    if k == "ctrl+c" then return self:close() end
    if answer(self, k) then return end
    if U.help_key(self, k) then return self:redraw() end
    local rows = corral_rows(self)
    if move(self, #rows, k) then return end
    local r = rows[self.sel or 1]
    if k == "q" then self:close()
    elseif k == "r" then corral_load(self)
    elseif k == "a" then self.all = not self.all; self.sel = 1; self:redraw()
    elseif k == "b" then
      if #self.held == 0 then self.msg = "no job is waiting for approval"
      else
        local job = self.held[1].job
        for i = #self.held, 1, -1 do if r and self.held[i].by == r.job then job = self.held[i].job end end
        approve.open(self, job)
      end
      self:redraw()
    elseif k == "m" then open(self, "corral", { CORRAL, "ls" })
    elseif not r then return
    elseif r.BACKEND ~= "apptainer" then self.msg = "only apptainer sessions here; press m for corral ls"; self:redraw()
    elseif k == "x" then
      if r.live and r.job then stop(self, r)
      else self.msg = "this session has already ended"; self:redraw() end
    elseif k == "enter" or k == "d" or k == "l" or k == "O" then
      local dir, info = corral_dir(r)
      if not dir then self.msg = "session not found in " .. REGISTRY; return self:redraw() end
      if k == "l" or k == "O" then return follow(self, "log " .. r.job, dir .. "/job-" .. r.job .. ".log") end
      if k == "d" then return open(self, r.PROJECT, nil, info.project) end
      if r.STATE ~= "RUNNING" then self.msg = "the session is not running"; return self:redraw() end
      local policy = corral_policy(dir, info.project)
      if not policy then self.msg = "policy changed since launch; press m, then enter"; return self:redraw() end
      local cmd = { CORRAL, "apptainer", "--policy", policy, "--project", info.project }
      if type(info.session) == "string" then cmd[#cmd + 1] = "--session"; cmd[#cmd + 1] = info.session end
      cmd[#cmd + 1] = "shell"
      open(self, "cage " .. r.PROJECT, cmd, info.project)
    end
  end,
  draw = function(self, frame)
    if self.help then return U.draw_help(self, frame, "Corral", HELP) end
    local rows, ended = corral_rows(self)
    local top, body = frame:cut_top(2)
    local x = top:print(2, 1, S.title("◆ Corral"))
    x = top:print(x + 2, 1, ("%d live"):format(#(self.rows or {}) - ended))
    if #self.held > 0 then x = top:print(x + 2, 1, S.alert(#self.held .. " to approve (b)")) end
    if ended > 0 and frame.width >= 60 then x = top:print(x, 1, S.dim(("  %d ended%s"):format(ended, self.all and "" or " hidden (a)"))) end
    if self.err or self.held_err then top:print(2, 2, S.alert(self.err or "held jobs: " .. self.held_err))
    elseif x + 20 < frame.width then top:print_right(1, stamp(self)) end
    local function holds(r)
      local n = 0
      for _, h in ipairs(self.held) do if r.job and h.by == r.job then n = n + 1 end end
      return n
    end
    local main = #self.held > 0 and { "b", "approve" } or { "enter", "shell" }
    body = footer(self, body, main, { "l", "log" }, { "x", "stop" }, { "d", "host shell" }, { "a", "ended" }, { "?", "all keys" }, { "q", "close" })
    if #rows == 0 then return body:print(1, 1, S.dim(self.at and "No live sessions." or "Loading...")) end
    self.sel = math.max(1, math.min(#rows, self.sel or 1))
    -- a narrow pane keeps what tells sessions apart and how long they last
    local wide, slim = frame.width >= 90, frame.width < 56
    local cols = {}
    local function col(title, get, extra) extra = extra or {}; extra.title = title; cols[#cols + 1] = { spec = extra, get = get } end
    if not slim then col(" PROJECT", function(r) return " " .. r.PROJECT end, { max_width = wide and 28 or 16 }) end
    col(slim and " SESSION" or "SESSION", function(r)
      return slim and " " .. (r.SESSION ~= "-" and r.SESSION or r.PROJECT) or r.SESSION end, { max_width = slim and 12 or 16 })
    col(slim and "ST" or "STATE", function(r) return slim and short_state(r.STATE) or state_span(r.STATE) end)
    col("JOB", function(r) return wide and r["JOB/WHERE"] or r.job or r["JOB/WHERE"] end)
    if #self.held > 0 then col(slim and "?" or "HELD", function(r) local n = holds(r); return n > 0 and S.alert(U.ICON.hold .. " " .. n) or "" end, { align = "right" }) end
    col("LEFT", function(r) return r.LEFT end, { align = "right" })
    if wide then
      for _, c in ipairs{ "ELAPSED", "CPUS", "MEM" } do col(c, function(r) return r[c] end, { align = "right" }) end
    end
    local specs = {}
    for i, c in ipairs(cols) do specs[i] = c.spec end
    body:list{ items = rows, selected = self.sel, selected_style = S.sel, columns = specs,
      row = function(r)
        local cells = {}
        for i, c in ipairs(cols) do cells[i] = c.get(r) end
        return cells
      end }
  end,
}
