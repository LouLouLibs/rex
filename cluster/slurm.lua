-- The Slurm job monitor as a Rex block: slurm-monitor (~/local/cluster-utilities), ported.
-- Loaded by init.lua. Same views and keys as the Go version; see KEYS near the end.
--
--   rex block new com.loulou.cluster.jobs                          last 24h, 50 finished jobs
--   rex block new com.loulou.cluster.jobs '{"hours":72,"items":0}' last 3 days, no limit
--
-- Commands never run inside a key handler: rex.exec freezes the block until the command ends, and
-- squeue can hang on MSI. run() starts them in the background and a timer picks up the output.

local C0 = require("cluster.common")
local U = require("cluster.ui")
local MOVE = U.MOVE
local HOME, USER, BIN, PATH = C0.HOME, C0.USER, C0.BIN, C0.PATH
local run, collect, attach, notify, slurp = C0.run, C0.collect, C0.attach, C0.notify, C0.slurp
local FAST, MEM, SLOW, PRIO = 5, 15, 30, 60    -- seconds between squeue, sstat, sacct and sprio calls
-- Warnings. A job is near its end at 15 minutes left, or at a fifth of its limit if that is shorter. The job
-- that runs Rex itself warns a day and an hour ahead, because it takes every pane with it.
local LEFT_WARN, LEFT_SHARE, HOST_WARN = 900, 0.2, { 3600, 86400 }
local DONE_ROWS = 6                            -- finished jobs shown until f is pressed
local MEM_WARN = 0.9                           -- share of the requested memory
local SCRATCH = "/scratch.global/" .. USER
local SCAN = HOME .. "/.local/state/rex-cluster/scratch.tsv"

-- ------------------------------------------------------------------ styles (the Go version's colors)
local style = rex.tui.style
local C = { green = "#87d787", lime = "#afd75f", yellow = "#ffd75f", orange = "#ff875f", red = "#ff5f5f",
  blue = "#5fafff", sky = "#87d7ff", amber = "#ffaf5f", gray = "#767676", text = "#e4e4e4" }
local S = {
  title = style{ bold = true, fg = C.amber }, key = style{ bold = true, fg = C.amber }, count = style{ fg = C.sky },
  label = style{ bold = true, fg = C.sky }, dim = style{ fg = C.gray }, warn = style{ fg = "#ffaf00" },
  danger = style{ bold = true, fg = C.red }, plain = style{}, bold = style{ bold = true },
  sel = style{ fg = "#ffffd7", bg = "#5f5fd7" }, sel2 = style{ bg = "#444444" },
}
local fg = {}
for k, v in pairs(C) do fg[k] = style{ fg = v } end
local STATE = { RUNNING = style{ bold = true, fg = C.green }, PENDING = fg.yellow, COMPLETING = fg.blue,
  CONFIGURING = fg.blue, SUSPENDED = fg.orange, PREEMPTED = fg.orange, FAILED = fg.red, TIMEOUT = fg.red,
  CANCELLED = fg.red, OUT_OF_MEMORY = fg.red, NODE_FAIL = fg.red, BOOT_FAIL = fg.red, DEADLINE = fg.red }
local ALERT = { FAILED = true, TIMEOUT = true, OUT_OF_MEMORY = true, NODE_FAIL = true, BOOT_FAIL = true,
  DEADLINE = true, PREEMPTED = true }
local DONE = { COMPLETED = true, CANCELLED = true }
for k in pairs(ALERT) do DONE[k] = true end

-- 1 = no recent use, 0.5 = using exactly your share, 0 = heavy use
local function share_style(v)
  return v >= 0.5 and fg.green or v >= 0.3 and fg.lime or v >= 0.15 and fg.yellow or v >= 0.05 and fg.orange or fg.red
end
local function rank_style(rank, n) return share_style(n == 0 and 1 or 1 - (rank - 1) / n) end
local function mem_style(f) return f >= 0.9 and fg.red or f >= 0.75 and fg.orange or f < 0.25 and fg.yellow or fg.green end
local function cpu_style(f) return f < 0.25 and fg.yellow or f < 0.6 and S.plain or fg.green end

-- ------------------------------------------------------------------ small helpers
local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end
local function lines(s) return (s or ""):gmatch("[^\n]+") end
local function split(line)
  local out = {}
  for f in (line .. "|"):gmatch("([^|]*)|") do out[#out + 1] = trim(f) end
  return out
end
local function int(s) return math.floor(tonumber(s) or 0) end
local function pct(f) return ("%.0f%%"):format(f * 100) end
local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local function quote(s)
  if s:match("^[%w/%.%-_%+,:@%%]+$") then return s end
  return "'" .. s:gsub("'", "'\\''") .. "'"
end
local function which(name)
  for _, d in ipairs(BIN) do
    local f = io.open(d .. "/" .. name, "r")
    if f then f:close(); return d .. "/" .. name end
  end
end

-- "1-02:03:04", "02:03:04" or "38:08.546" in seconds; 0 when there is no number
local function seconds(s)
  local days, rest = (s or ""):match("^(%d+)%-(.*)$")
  local t, n = 0, 0
  for p in (rest or s or ""):gmatch("[^:]+") do
    local v = tonumber(p)
    if not v then return 0 end
    t, n = t * 60 + v, n + 1
  end
  if n == 1 then t = t * 60 end
  return (tonumber(days) or 0) * 86400 + t
end
local function hms(s)
  s = math.floor(s)
  local d = s >= 86400 and ("%d-"):format(math.floor(s / 86400)) or ""
  return d .. ("%02d:%02d:%02d"):format(math.floor(s % 86400 / 3600), math.floor(s % 3600 / 60), s % 60)
end
local function short(s) return (s:gsub("^(%d+)%-", "%1d ")) end       -- 15-01:02:03 -> 15d 01:02:03

local UNIT = { K = 1 / 1048576, M = 1 / 1024, G = 1, T = 1024, P = 1048576 }
local function gb(s)
  local v, u = (s or ""):match("^([%d%.]+)([KMGTP]?)")
  v = tonumber(v)
  if not v then return 0 end
  return v * (u == "" and 1 / 1073741824 or UNIT[u])
end
local function mem_text(s)
  local g = gb(s)
  return g == 0 and s or g >= 1 and ("%.1fG"):format(g) or ("%.1fM"):format(g * 1024)
end
local function req_gb(req, cpus)          -- older Slurm marks memory per CPU with "c"
  return gb(req) * ((req or ""):match("c$") and math.max(cpus, 1) or 1)
end
local function mem_frac(used, req, cpus)
  local r = req_gb(req, cpus)
  if (used or 0) > 0 and r > 0 then return used / r end
end
local function cpu_frac(j)
  if j.secs > 0 and j.ncpu > 0 and (j.cputime or 0) > 0 then return j.cputime / (j.secs * j.ncpu) end
end

-- Colors by comment. corral marks a cage's job "corral" and a job sent from it "corral:<the cage's job id>",
-- so a cage and its jobs share a color. Any other comment has one color per text. Colors go out in the order
-- the keys are first seen, and a key keeps its color as long as the block lives.
local HUES = { "#5fafff", "#d787ff", "#5fd7af", "#ffaf5f", "#ff87af", "#afaf5f", "#87afaf", "#af87ff" }
for i, h in ipairs(HUES) do HUES[i] = style{ fg = h } end
local hue_of, hue_n = {}, 0
local function comment_style(j)
  local c = j.comment
  if c == "NA" then return S.dim end
  local key = c:match("^corral:(%d+)") or (c == "corral" and j.id) or c
  if not hue_of[key] then
    hue_n = hue_n + 1
    hue_of[key] = HUES[(hue_n - 1) % #HUES + 1]
  end
  return hue_of[key]
end

-- The state with its symbol. An array drawn as one row takes the symbol of its most active tasks.
local function state_icon(j)
  if not j.group then return U.job_icon(j.state, j.node) end
  local s = j.group.states
  return U.job_icon(s.RUNNING and "RUNNING" or s.PENDING and "PENDING" or next(s))
end
-- Red for a pending job that needs you: its symbol alone is easy to miss.
local function state_style(j)
  local icon = state_icon(j)
  return (icon == U.ICON.hold or icon == U.ICON.stuck) and S.danger or STATE[j.state] or S.plain
end
local function comment_text(j)
  if j.comment == "corral" then return U.ICON.cage .. " corral" end
  return j.comment:match("^corral:%d") and "↳ " .. j.comment or j.comment
end

-- The job this Rex server runs in (from its cgroup). Cancelling it would end Rex and every pane.
local HOST_JOB = (slurp("/proc/self/cgroup") or ""):match("/job_(%d+)")

-- ------------------------------------------------------------------ panes
local function terminal(label, argv)
  return { block = { flavor = "com.superlogical.terminal.shell", label = label, options = {
    shell = "none", command = argv, cwd = HOME,
    env = { PATH = PATH, COLORTERM = "truecolor", HELIX_RUNTIME = HOME .. "/.config/helix/runtime" } } } }
end

-- Full-screen programs (editor, lnav, tailspin) open in a floating pane that closes when they end.
local function float(self, label, argv)
  local sid, err = attach(self)
  local ok = sid
  if sid then
    ok, err = rex.call("session.new_layer", { session_id = sid, bounds = { 0.04, 0.04, 0.92, 0.92 }, focus = true,
      layout = terminal(label, argv) })
  end
  if ok then C0.hand_over(sid, ok) else self.msg = "could not open a pane: " .. tostring(err) end
  self:redraw()
end

-- Follow a log in a pane below. Asking again for the same job goes to the pane that is already there.
local function below(self, id, path, focus)
  local sid, err = attach(self)
  if not sid then self.msg = tostring(err); return self:redraw() end
  local old = self.panes[id]
  if old and rex.call("session.focus_block", { session_id = sid, block_id = old }) then return end
  local tspin = which("tspin")
  local ok
  ok, err = rex.call("session.new_split", { session_id = sid, anchor_id = self.id, direction = "vertical", side = "after",
    ratio = 0.6, focus = focus,
    layout = terminal("log " .. id, tspin and { tspin, "-f", path } or { "tail", "-n", "200", "-F", path }) })
  if ok then C0.hand_over(sid, ok); self.panes[id] = ok.block_ids[1]; self.msg = "following " .. path:match("[^/]*$") .. " in the pane below"
  else self.msg = "could not open a pane: " .. tostring(err) end
  self:redraw()
end

-- ------------------------------------------------------------------ rows: filter, sort, group
local SORTS = { "queue order", "state", "name", "elapsed", "time left", "memory use" }
local ABBREV = { RUNNING = "R", PENDING = "PD", COMPLETING = "CG", CONFIGURING = "CF", SUSPENDED = "S", FAILED = "F",
  CANCELLED = "CA", TIMEOUT = "TO", OUT_OF_MEMORY = "OOM", PREEMPTED = "PR" }
local function state_rank(s)
  return s == "RUNNING" and 0 or (s == "COMPLETING" or s == "CONFIGURING") and 1 or s == "PENDING" and 2 or 3
end
local function is_task(j) return j.task ~= nil and j.task ~= "" and j.task ~= "N/A" end

-- Tasks in an array spec such as "5-30%4", "1,3,7-9" or "0-99:2"
local function count_tasks(spec)
  local n = 0
  for part in spec:gsub("[%[%]]", ""):gsub("%%.*$", ""):gmatch("[^,]+") do
    local a, b = part:match("^(%d+)%-(%d+)")
    if a then n = n + math.floor((b - a) / (tonumber(part:match(":(%d+)$")) or 1)) + 1
    elseif part:match("^%d+$") then n = n + 1 end
  end
  return math.max(n, 1)
end
local function tasks(j) return is_task(j) and count_tasks(j.task) or 1 end
local function cancel_id(j) return j.group and j.group.id or j.id end

local function states_text(states)
  local keys, out = {}, {}
  for k in pairs(states) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b)
    if state_rank(a) ~= state_rank(b) then return state_rank(a) < state_rank(b) end
    return a < b
  end)
  for _, k in ipairs(keys) do out[#out + 1] = (ABBREV[k] or k) .. " " .. states[k] end
  return table.concat(out, " · ")
end

local function group_rows(rows)
  local out, at = {}, {}
  for _, j in ipairs(rows) do
    if not is_task(j) then out[#out + 1] = j
    else
      local g = at[j.array]
      if not g then
        g = {}
        for k, v in pairs(j) do g[k] = v end
        g.id, g.group, g.rank = j.array .. "_*", { id = j.array, tasks = 0, states = {} }, 3
        g.left, g.used, g.cpus = "", "", ""
        at[j.array] = g; out[#out + 1] = g
      end
      local n = tasks(j)
      g.group.tasks = g.group.tasks + n
      g.group.states[j.state] = (g.group.states[j.state] or 0) + n
      g.rank = math.min(g.rank, state_rank(j.state))
      g.state, g.node = states_text(g.group.states), g.group.tasks .. " tasks"
    end
  end
  return out
end

local function sort_rows(self, rows)
  local mode = SORTS[self.sort]
  if mode == "queue order" then return end
  local key = {}
  for i, j in ipairs(rows) do
    local k
    if mode == "state" then k = j.rank or state_rank(j.state)
    elseif mode == "name" then k = j.name:lower()
    elseif mode == "elapsed" then k = -seconds(j.used)
    elseif mode == "time left" then k = seconds(j.left); if k == 0 then k = 1e18 end
    else k = -(mem_frac(self.mem[j.id], self.req[j.id], int(j.cpus)) or 0) end
    key[j] = { k, i }
  end
  table.sort(rows, function(a, b)
    if key[a][1] ~= key[b][1] then return key[a][1] < key[b][1] end
    return key[a][2] < key[b][2]
  end)
end

local function matches(filter, ...)
  if filter == "" then return true end
  for _, v in ipairs{ ... } do if v:lower():find(filter, 1, true) then return true end end
  return false
end

local time_left, host_mem, watch_id           -- below

-- What the ! view keeps: jobs near a limit, jobs that wait for something that will not come by itself, watched jobs,
-- and among the finished ones those that failed.
local STUCK = { "Never", "Held", "launch failed", "BadConstraints", "InvalidAccount", "InvalidQOS", "PartitionTimeLimit" }
local function attention(self, j)
  if j.over then return ALERT[j.state] end
  if self.state.watch[watch_id(j)] then return true end
  if j.state == "PENDING" then
    for _, w in ipairs(STUCK) do if j.node:find(w, 1, true) then return true end end
    return false
  end
  local _, near = time_left(j)
  local m
  if j.id == HOST_JOB then m = host_mem() else m = mem_frac(self.mem[j.id], self.req[j.id], int(j.cpus)) end
  return near or (m or 0) >= MEM_WARN
end

-- Recompute what is shown, keeping the cursor on the same job.
local function rebuild(self)
  local f, rows = self.filter:lower(), {}
  local function keep(j)
    return (not self.only or attention(self, j)) and matches(f, j.id, j.name, j.comment, j.state, j.part, j.node)
  end
  for _, j in ipairs(self.live) do
    if keep(j) then rows[#rows + 1] = j end
  end
  if self.group then rows = group_rows(rows) end
  sort_rows(self, rows)
  self.view, self.done_view = rows, {}
  for _, j in ipairs(self.done) do
    if keep(j) then table.insert(self.done_view, j) end
  end
  for i, j in ipairs(rows) do
    if j.id == self.sel_id or cancel_id(j) == self.sel_id then self.cur = i; break end
  end
  for i, j in ipairs(self.done_view) do if j.id == self.done_id then self.done_cur = i; break end end
  self.cur = clamp(self.cur, 1, math.max(#rows, 1))
  self.done_cur = clamp(self.done_cur, 1, math.max(#self.done_view, 1))
  if self.in_done and #self.done_view == 0 then self.in_done = false end
  if not self.in_done and #rows == 0 and #self.done_view > 0 then self.in_done = true end
  self.sel_id = rows[self.cur] and rows[self.cur].id
end

local function focused(self)
  local j = self.in_done and self.done_view[self.done_cur] or not self.in_done and self.view[self.cur] or nil
  if j then return j, j.group and j.group.id or j.id end
end

-- ------------------------------------------------------------------ data
local load_done, load_mem, check_limits, check_watches

local function load_live(self)
  run(self, "live", { "squeue", "--me", "--all", "--noheader", "--format=%i|%A|%F|%K|%T|%R|%P|%C|%m|%L|%M|%k|%j" }, function(out, err)
    self.err = err
    if not out then return end             -- keep the last good table, and say how old it is
    local jobs, now = {}, {}
    for line in lines(out) do
      -- the job's own text (comment, name) comes last, so a "|" in it cannot shift the ids
      local f = split(line)
      if #f >= 13 and f[1]:match("^%d+") == f[3] then
        jobs[#jobs + 1] = { id = f[1], raw = f[2], array = f[3], task = f[4], state = f[5], node = f[6], part = f[7], cpus = f[8],
          req = f[9], left = f[10], used = f[11], comment = (f[12] == "" or f[12] == "(null)") and "NA" or f[12],
          name = table.concat(f, "|", 13) }
        now[f[1]] = f[5]
      end
    end
    local ended, started
    for id in pairs(self.states) do if not now[id] and not id:find("[", 1, true) then ended = true end end   -- a waiting range just shrinks
    for id, s in pairs(now) do if s == "RUNNING" and self.states[id] ~= s then started = true end end
    self.live, self.states, self.loaded, self.at = jobs, now, true, os.date("%H:%M:%S")
    for id in pairs(self.marked) do
      local found = false
      for _, j in ipairs(jobs) do if j.id == id or is_task(j) and j.array == id then found = true; break end end
      if not found then self.marked[id] = nil end
    end
    rebuild(self)
    if ended then load_done(self) end      -- a job left the queue: show how it ended without waiting
    if started then load_mem(self) end
    check_limits(self)
    check_watches(self)
  end)
end

load_mem = function(self)
  local all, running = {}, {}
  for _, j in ipairs(self.live) do
    all[#all + 1] = j.id
    if j.state == "RUNNING" then running[#running + 1] = j.id end
  end
  if #all > 0 then
    run(self, "req", { "sacct", "-X", "-n", "-P", "-j", table.concat(all, ","), "--format=JobID,ReqMem" }, function(out)
      for line in lines(out) do local f = split(line); if f[2] then self.req[f[1]] = f[2] end end
    end)
  end
  if #running > 0 then
    run(self, "mem", { "sstat", "-a", "-n", "-P", "--format=JobID,MaxRSS", "-j", table.concat(running, ",") }, function(out)
      if not out then return end
      self.mem = {}
      for line in lines(out) do
        local id, rss = line:match("^([^%.|]+)[^|]*|(.*)$")
        if id then self.mem[id] = math.max(self.mem[id] or 0, gb(rss)) end
      end
      rebuild(self)
      check_limits(self)
    end)
  end
end

-- Memory of the job that runs Rex, now. sstat only knows its highest use ever, which stays high for good.
host_mem = function()
  local g = "/sys/fs/cgroup/memory" .. ((slurp("/proc/self/cgroup") or ""):match("memory:(/slurm/uid_%d+/job_%d+)") or "/none")
  local used = tonumber((slurp(g .. "/memory.stat") or ""):match("total_rss (%d+)"))
  local limit = tonumber((slurp(g .. "/memory.limit_in_bytes") or ""):match("%d+"))
  return used and limit and limit > 0 and used / limit or nil
end

-- Seconds left, and whether that is close to the end.
time_left = function(j)
  local left, used = seconds(j.left), seconds(j.used)
  if j.state ~= "RUNNING" or j.group or left <= 0 then return nil end
  if j.id == HOST_JOB then return left, left <= HOST_WARN[2] end
  return left, left <= math.min(LEFT_WARN, (left + used) * LEFT_SHARE)
end

local function in_words(s)
  if s >= 86400 then return ("%.1f days"):format(s / 86400) end
  if s >= 3600 then return ("%dh%02dm"):format(math.floor(s / 3600), math.floor(s % 3600 / 60)) end
  return math.max(1, math.floor(s / 60)) .. " min"
end

-- Warn once per job about running out of time or memory.
check_limits = function(self)
  local fresh, running = {}, {}
  for _, j in ipairs(self.live) do
    if j.state == "RUNNING" then
      running[j.id] = true
      local host = j.id == HOST_JOB
      local name = host and "the job running Rex" or (j.comment == "corral" and "corral session " or "") .. j.name
      local left, near = time_left(j)
      if near then
        local key = "time " .. j.id
        if host then
          local last = left <= HOST_WARN[1]
          if last then C0.first(self, key .. " day") end    -- the last mark also settles the earlier one
          key = key .. (last and " hour" or " day")
        end
        if C0.first(self, key) then
          fresh[#fresh + 1] = { warn = "TIME", id = j.id, name = name, text = in_words(left) .. " left", clock = os.date("%H:%M") }
        end
      end
      local f
      if host then f = host_mem() else f = mem_frac(self.mem[j.id], self.req[j.id], int(j.cpus)) end
      if f and f >= MEM_WARN and C0.first(self, "mem " .. j.id) then
        fresh[#fresh + 1] = { warn = "MEMORY", id = j.id, name = name, text = pct(f) .. " of its memory used", clock = os.date("%H:%M") }
      end
    end
  end
  for i = #self.alerts, 1, -1 do             -- a warning about a job that has ended is no longer news
    if self.alerts[i].warn and not running[self.alerts[i].id] then table.remove(self.alerts, i) end
  end
  for i = #fresh, 1, -1 do table.insert(self.alerts, 1, fresh[i]) end
  if #fresh == 1 then notify(self, "SLURM: " .. fresh[1].text, fresh[1].id .. " " .. fresh[1].name)
  elseif #fresh > 1 then
    notify(self, "SLURM: " .. #fresh .. " jobs near a limit", fresh[1].name .. " (" .. fresh[1].text .. "), ...")
  end
end

-- Watches (key w): say when a job starts and when it ends, then forget it. They are kept in self.state, so they
-- survive a reload or a restart of Rex, and whatever happened meanwhile is told afterwards.
-- An end is only announced once sacct gives a final state: leaving squeue is not proof.
watch_id = function(j)                 -- a waiting range such as 12_[3-9] changes name as it starts: watch the array
  if j.group then return j.group.id end
  return is_task(j) and not j.task:match("^%d+$") and j.array or j.id
end

local FINAL = { COMPLETED = true, CANCELLED = true, REVOKED = true }
for k in pairs(ALERT) do FINAL[k] = true end

check_watches = function(self)
  local gone = {}
  for id, w in pairs(self.state.watch) do
    local live, running = false, false
    for _, j in ipairs(self.live) do
      if j.id == id or is_task(j) and j.array == id then
        live = true
        if j.state == "RUNNING" then running = true end
      end
    end
    if running and w.waiting then
      w.waiting = nil
      notify(self, "SLURM job started", id .. " " .. w.name)
      self.msg = "started: " .. id .. " " .. w.name
    elseif not live then gone[#gone + 1] = id end
  end
  if #gone == 0 or rex.time.monotonic() < (self.watch_next or 0) then return end
  self.watch_next = rex.time.monotonic() + 10
  run(self, "watch", { "sacct", "-X", "-n", "-P", "-j", table.concat(gone, ","), "--format=JobID,State,Elapsed" }, function(out)
    local n, open, count, took, array = {}, {}, {}, {}, {}
    for line in lines(out) do
      local f = split(line)
      local state = (f[2] or ""):match("^%S+") or ""
      for _, id in ipairs(gone) do
        if f[1] == id or f[1]:match("^(%d+)_") == id then
          n[id], count[id] = (n[id] or 0) + 1, count[id] or {}
          count[id][state] = (count[id][state] or 0) + 1
          took[id] = f[3]
          if f[1] ~= id then array[id] = true end
          if not FINAL[state] then open[id] = true end
        end
      end
    end
    for _, id in ipairs(gone) do
      local w = self.state.watch[id]
      if w and n[id] and not open[id] then
        local text, last = {}, nil
        for s, c in pairs(count[id]) do text[#text + 1] = c .. " " .. s; last = s end
        table.sort(text)
        local what = array[id] and table.concat(text, ", ") or last .. " after " .. short(took[id])
        -- it may have been requeued meanwhile; and sacct can lag, so an array must read the same twice
        local back = false
        for _, j in ipairs(self.live) do if j.id == id or is_task(j) and j.array == id then back = true end end
        if back then w.read = nil
        elseif array[id] and w.read ~= what then w.read = what
        else
        self.state.watch[id] = nil
        self.msg = id .. " " .. w.name .. ": " .. what
        -- a failure alert may have announced the same end already, or be about to
        if not self.alerted[id] then notify(self, "SLURM job " .. (array[id] and "array ended" or last), id .. " " .. w.name .. ": " .. what) end
        self.told[id] = true
        end
      end
    end
  end)
end

local function toggle_watch(self)
  local j = focused(self)
  if not j then return end
  if j.over then self.msg = "that job has already finished"; return end
  local id = watch_id(j)
  if self.state.watch[id] then self.state.watch[id] = nil; self.msg = "no longer watching " .. id; rebuild(self); return end
  local running = false
  for _, l in ipairs(self.live) do if (l.id == id or is_task(l) and l.array == id) and l.state == "RUNNING" then running = true end end
  self.state.watch[id] = { name = j.name, waiting = not running or nil }
  rebuild(self)
  self.msg = "watching " .. id .. ": you will be told when it " .. (running and "ends" or "starts and when it ends")
end

local function raise_alerts(self, done)
  local fresh, news = {}, {}
  for _, j in ipairs(done) do
    if ALERT[j.state] and not self.alerted[j.id] and j.stop >= self.started then
      self.alerted[j.id] = true
      fresh[#fresh + 1] = j
      if C0.first(self, "end " .. j.id .. " " .. j.stop) and not self.told[j.id] then news[#news + 1] = j end     -- a watch may have told you already
    end
  end
  for i = #fresh, 1, -1 do table.insert(self.alerts, 1, fresh[i]) end
  if #news == 1 then notify(self, "SLURM job " .. news[1].state, news[1].id .. " " .. news[1].name)
  elseif #news > 1 then notify(self, "SLURM", #news .. " jobs failed: " .. news[1].name .. ", ...") end
end

-- Memory and CPU time are recorded per step, so sacct runs without -X and the steps are folded in.
load_done = function(self)
  run(self, "done", { "sacct", "-n", "-P", "--starttime=now-" .. self.hours .. "hours", "--endtime=now",
    "--state=CD,F,TO,CA,OOM,BF,DL,NF,PR",
    "--format=JobID,State,End,Elapsed,ReqMem,AllocCPUS,TotalCPU,ElapsedRaw,MaxRSS,Partition,NodeList,JobName,Comment" }, function(out)
    if not out then return end
    local jobs, by, peak = {}, {}, {}
    for line in lines(out) do
      local f = split(line)
      if #f >= 13 then
        local id, step = f[1]:match("^([^%.]+)(%.?)")
        peak[id] = math.max(peak[id] or 0, gb(f[9]))
        local state = f[2]:match("^%S+") or ""
        if step == "" and not by[id] and DONE[state] then
          local j = { id = id, state = state, stop = f[3], used = f[4], req = f[5], ncpu = int(f[6]), cputime = seconds(f[7]),
            secs = int(f[8]), part = f[10], node = f[11], name = f[12], comment = f[13] == "" and "NA" or f[13], over = true }
          by[id] = j; jobs[#jobs + 1] = j
        end
      end
    end
    for _, j in ipairs(jobs) do j.peak = peak[j.id] end
    table.sort(jobs, function(a, b) if a.stop ~= b.stop then return a.stop > b.stop end return a.id > b.id end)
    self.done = {}
    for i = 1, self.items > 0 and math.min(#jobs, self.items) or #jobs do self.done[i] = jobs[i] end
    rebuild(self)
    raise_alerts(self, jobs)                 -- all of them: the list above may be cut short
  end)
end

local PRIO_SH = [[m=$(printf '\001')
squeue -u "$1" -t PD --start --noheader --format='%A|%i|%S|%r|%j' || exit; echo "$m"
sprio -w --noheader --format='%A|%F|%J|%P|%Q'; echo "$m"
sprio --noheader --format='%i|%r|%u|%Y|%A|%F|%J|%P|%Q' || exit; echo "$m"
sshare -U -u "$1" --noheader -P --format=Partition,FairShare,EffectvUsage; echo "$m"
sacct -u "$1" -S now-30days -E now -X --noheader -P --format=Partition | tr ',' '\n' | sort | uniq -c]]

local function median(t)
  if #t == 0 then return 0 end
  table.sort(t)
  return t[math.floor(#t / 2) + 1]
end

local function load_prio(self)
  run(self, "prio", { "sh", "-c", PRIO_SH, "sh", USER }, function(out, err)
    if not out then self.prio.err = (err or ""):gsub("^sh: ", ""); return end
    local part = {}
    for p in (out .. "\1"):gmatch("([^\1]*)\1") do part[#part + 1] = p end
    local info = { jobs = {}, proj = {} }
    local pending, by, samples, users, use = {}, {}, {}, {}, {}
    for l in lines(part[1]) do
      local f = split(l)
      if #f >= 5 then pending[f[1]] = { label = f[2], start = f[3], reason = f[4], name = f[5] } end
    end
    local w = split((part[2] or ""):match("[^\n]+") or "")
    if #w == 5 then for i = 1, 5 do w[i] = int(w[i]) end; info.w = w end
    for l in lines(part[3]) do
      local id, p, u, pr, age, fs, size, pp, qos =
        l:match("^%s*([^|]-)%s*|%s*([^|]-)%s*|%s*([^|]-)%s*|%s*(%d+)%s*|%s*(%d+)%s*|%s*(%d+)%s*|%s*(%d+)%s*|%s*(%d+)%s*|%s*(%d+)")
      if id then
        pr, fs = int(pr), int(fs)
        by[p] = by[p] or {}; table.insert(by[p], pr)
        local s = samples[p] or { {}, {}, {} }
        samples[p] = s
        table.insert(s[1], int(size)); table.insert(s[2], int(pp)); table.insert(s[3], int(qos))
        users[u] = math.max(users[u] or 0, fs)
        local m = pending[id]
        if m and u == USER then
          table.insert(info.jobs, { id = id, label = m.label, name = m.name, part = p, prio = pr, age = int(age), fs = fs,
            size = int(size), pp = int(pp), qos = int(qos), start = m.start, reason = m.reason })
        end
      end
    end
    local function rank(p, prio)
      local r = 1
      for _, v in ipairs(by[p] or {}) do if v > prio then r = r + 1 end end
      return r, #(by[p] or {})
    end
    for _, j in ipairs(info.jobs) do j.rank, j.n = rank(j.part, j.prio) end
    table.sort(info.jobs, function(a, b) if a.rank ~= b.rank then return a.rank < b.rank end return a.id < b.id end)
    for l in lines(part[4]) do
      local f = split(l)
      if #f >= 3 and (not info.share or f[1] == "") then info.share, info.usage = tonumber(f[2]), f[3] end
      if f[1] == "" then break end
    end
    if info.share and info.w then
      local mine = math.floor(info.share * info.w[2])
      info.rank, info.users = 1, 1
      for u, v in pairs(users) do
        if u ~= USER then info.users = info.users + 1; if v > mine then info.rank = info.rank + 1 end end
      end
      for l in lines(part[5]) do
        local n, p = l:match("^%s*(%d+)%s+(%S+)")
        if n then use[p] = int(n) end
      end
      for _, j in ipairs(info.jobs) do use[j.part] = (use[j.part] or 0) + 1 end
      local names = {}
      for p in pairs(use) do names[#names + 1] = p end
      table.sort(names, function(a, b) if use[a] ~= use[b] then return use[a] > use[b] end return a < b end)
      -- A new job has age 0; its other factors are taken as typical for the partition.
      for _, p in ipairs(names) do
        local s = samples[p]
        local prio = mine + (s and median(s[1]) + median(s[2]) + median(s[3]) or 0)
        local r, n = rank(p, prio)
        table.insert(info.proj, { part = p, prio = prio, rank = r, n = n })
      end
    end
    self.prio = info
  end)
end

-- ------------------------------------------------------------------ logs
-- Expand sbatch's %j %A %a %x %u %N %% (with padding such as %4a). nil if something is left.
local function expand(p, info)
  local bad = false
  local out = p:gsub("%%(%d*)(.?)", function(w, c)
    if c == "%" then return "%" end
    local v = info[c]
    if not v or v == "" then bad = true; return "" end
    if c == "j" or c == "A" or c == "a" then v = ("0"):rep(int(w) - #v) .. v end
    return v
  end)
  return not bad and out or nil
end

local function first_node(list)
  if list:find(" ") then return "" end                       -- "None assigned"
  local pre, n = list:match("^([^%[,]+)%[(%d+)")
  return pre and pre .. n or list:match("^[^,]+") or ""
end

-- done(path) once the job's log is known; path is "" when there is none.
local function with_log(self, id, done)
  if self.logs[id] then return done(self.logs[id]) end
  self.waiting[id] = done
  run(self, "log " .. id, { "sacct", "-j", id, "-X", "-n", "-P", "--format=JobIDRaw,JobID,User,NodeList,JobName,WorkDir,StdOut" }, function(out)
    local f = split((out or ""):match("[^\n]+") or "")
    local path
    if #f >= 7 then
      local a, t = f[2]:match("^(%d+)_(%d+)$")
      local pat = f[7] ~= "" and f[7] or t and "slurm-%A_%a.out" or "slurm-%j.out"
      path = expand(pat, { j = f[1], A = a or f[1], a = t or "4294967294", x = f[5], u = f[3], N = first_node(f[4]) })
      if path and path:sub(1, 1) ~= "/" and f[6] ~= "" then path = f[6] .. "/" .. path end
    end
    local function finish(p)
      self.logs[id] = p or ""
      local cb = self.waiting[id]
      self.waiting[id] = nil
      if cb then cb(self.logs[id]) end
    end
    if path then return finish(path) end
    run(self, "log2 " .. id, { "scontrol", "show", "job", id }, function(o) finish((o or ""):match("StdOut=(%S+)")) end)
  end)
end

local function open_log(self, how)
  local _, id = focused(self)
  if self.mode == "detail" then id = self.detail.id end
  if not id then return end
  with_log(self, id, function(path)
    if path == "" then self.msg = "no log file found for job " .. id; return self:redraw() end
    local f = io.open(path, "r")
    if not f then self.msg = "the log does not exist yet, or was cleaned up: " .. path; return self:redraw() end
    f:close()
    if how == "below" or how == "enter" then return below(self, id, path, how == "enter") end
    if how == "e" then return float(self, "log " .. id, { which("hx") or which("vim") or "vi", path }) end
    local lnav, tspin = which("lnav"), which("tspin")
    if how == "l" and lnav then return float(self, "log " .. id, { lnav, path }) end
    if how == "l" then self.msg = "lnav is not installed; opened tailspin instead" end
    if tspin then return float(self, "log " .. id, { tspin, path }) end
    float(self, "log " .. id, { "less", "-R", "+G", path })
  end)
end

-- The last n lines, from at most the last 64 KiB. Progress bars keep their final state.
local function tail(path, n)
  local f = io.open(path, "r")
  if not f then return { "(no such file yet)" } end
  local size = f:seek("end")
  f:seek("set", math.max(size - 65536, 0))
  local s = f:read("*a") or ""
  f:close()
  local all = {}
  for l in (s:gsub("\n+$", "") .. "\n"):gmatch("([^\n]*)\n") do all[#all + 1] = l end
  if size > 65536 and #all > 1 then table.remove(all, 1) end
  local out = {}
  for i = math.max(1, #all - n + 1), #all do
    local l = all[i]:gsub("\r+$", ""):gsub("^.*\r", "")
    l = l:gsub("\27%][^\7\27]*\7?", ""):gsub("\27%[[%d;:?]*[ -/]*[@-~]", ""):gsub("\27.", ""):gsub("\t", "    ")
    out[#out + 1] = (l:gsub("%c", ""))
  end
  if size == 0 then return { "(empty)" } end
  return out
end

local function refresh_tail(self)
  if not self.tail_on then return end
  local _, id = focused(self)
  self.tail_id = id
  if not id then self.tail = nil; return end
  local path = self.logs[id]
  if not path then
    self.tail = { head = "locating..." }
    return with_log(self, id, function() refresh_tail(self); self:redraw() end)
  end
  self.tail = path == "" and { head = "no log file found" } or { head = path:match("[^/]*$"), lines = tail(path, 15) }
end

-- ------------------------------------------------------------------ detail and submit command
local function efficiency(j)
  local out = {}
  local m, c = mem_frac(j.peak, j.req, j.ncpu), cpu_frac(j)
  if m then out[#out + 1] = ("MemEfficiency=%s (peak %.1fG of %.1fG requested)"):format(pct(m), j.peak, req_gb(j.req, j.ncpu)) end
  if c then out[#out + 1] = ("CPUEfficiency=%s (%s CPU time over %d CPUs × %s)"):format(pct(c), hms(j.cputime), j.ncpu, j.used) end
  if #out > 0 then out[#out + 1] = "" end
  return out
end

local FIELDS = { "JobID", "JobName", "Partition", "Account", "AllocCPUS", "State", "ExitCode", "Submit", "Start", "End",
  "Elapsed", "TimelimitRaw", "MaxRSS", "MaxVMSize", "AveCPU", "ReqMem", "NodeList", "WorkDir" }
local IS_MEM = { MaxRSS = true, MaxVMSize = true, ReqMem = true, MinMemoryNode = true }

local function open_detail(self)
  local j, id = focused(self)
  if not j then return end
  local d = { id = id, name = j.name, lines = { "Loading..." }, top = 0 }
  self.mode, self.detail = "detail", d
  local function from_sacct(first)
    run(self, "detail " .. id, { "sacct", "-j", id, "-n", "-P", "--format=" .. table.concat(FIELDS, ",") }, function(out, err)
      if not out then first[#first + 1] = err end
      for line in lines(out) do
        local f = split(line)
        local step = f[1]:match("%.(.*)$")
        if #f >= #FIELDS and (not step or step == "batch") then
          if step then first[#first + 1] = ""; first[#first + 1] = "── batch step ──" end
          for i, h in ipairs(FIELDS) do
            if f[i] ~= "" then first[#first + 1] = h:gsub("Raw$", "") .. "=" .. (IS_MEM[h] and mem_text(f[i]) or f[i]) end
          end
        end
      end
      d.lines = first
    end)
  end
  if j.over then return from_sacct(efficiency(j)) end
  run(self, "scontrol " .. id, { "scontrol", "show", "job", id }, function(out, err)
    -- sacct answers from the database even when slurmctld does not
    if not out then return from_sacct({ "(" .. err .. "; showing the sacct record instead)", "" }) end
    local ls = {}
    for line in lines(out) do
      local cur
      for tok in line:gmatch("%S+") do
        if tok:find("=", 1, true) and cur then ls[#ls + 1] = cur; cur = tok
        else cur = cur and cur .. " " .. tok or tok end
      end
      if cur then ls[#ls + 1] = cur end
    end
    d.lines = ls
  end)
end

local function open_submit(self)
  local j, id = focused(self)
  if self.mode == "detail" then id, j = self.detail.id, self.detail end
  if not id then return end
  local c = { id = id, name = j.name, loading = true, from = self.mode }
  self.mode, self.submit = "submit", c
  run(self, "submit " .. id, { "sacct", "-j", id, "-X", "-n", "-P", "--format=JobName,WorkDir,Submit,StdOut,SubmitLine" }, function(out, err)
    c.loading = false
    -- SubmitLine comes last because it may itself contain "|"
    local _, dir, at, log, line = ((out or ""):match("[^\n]+") or ""):match("^([^|]*)|([^|]*)|([^|]*)|([^|]*)|(.*)$")
    if not line then c.err = err or "sacct has no record of job " .. id; return end
    c.dir, c.at, c.log, c.line = dir, at, log, line
    if line == "" then c.err, c.line = "SLURM did not record a submit line for this job", nil; return end
    c.again = dir ~= "" and "cd " .. quote(dir) .. " && " .. line or line
  end)
end

-- ------------------------------------------------------------------ cancel
-- What scancel would end for these ids, from the whole queue: a filter hides jobs, it does not spare them.
-- An id is a job, a task, or an array (then every task of it counts).
local function scope(self, ids)
  local out = { rows = {}, tasks = 0, running = 0, host = false }
  local mark = {}
  for _, id in ipairs(ids) do
    local row = { id = id, name = "", used = "", node = "", states = {}, n = 0 }
    for _, j in ipairs(self.live) do
      if j.id == id or j.array == id then
        local n = tasks(j)
        row.n, row.name = row.n + n, j.name
        row.states[j.state] = (row.states[j.state] or 0) + n
        if j.id == id then row.used, row.node = j.used, j.node else row.node = row.n .. " tasks" end
        if j.state == "RUNNING" then out.running = out.running + 1 end
        if HOST_JOB and (j.raw == HOST_JOB or j.id == HOST_JOB or j.array == HOST_JOB) then out.host = true end
      end
    end
    if id == HOST_JOB then out.host = true end
    if row.n > 0 then
      out.tasks = out.tasks + row.n
      out.rows[#out.rows + 1] = row
      mark[#mark + 1] = id .. "=" .. states_text(row.states)
    end
  end
  out.mark = table.concat(mark, " ")           -- changes when a job starts, ends or joins
  return out
end

local function plan_cancel(self, c)
  c.scope = scope(self, c.whole and { c.array } or c.ids)
  if c.scope.host then
    self.mode, self.msg = "list", "that would end job " .. HOST_JOB .. ", which runs this Rex server and every pane; cancel it from a shell if you mean it"
  elseif #c.scope.rows == 0 then self.mode, self.msg = "list", "nothing left to cancel"
  else self.mode, self.cancel = "cancel", c end
end

local function open_cancel(self)
  if self.in_done then self.msg = "that job has already finished"; return end
  local c, one = { ids = {} }, nil
  if next(self.marked) then
    for id in pairs(self.marked) do c.ids[#c.ids + 1] = id end
    table.sort(c.ids)
  else
    one = self.view[self.cur]
    if not one then return end
    c.ids[1] = cancel_id(one)
  end
  if one and not one.group and is_task(one) and scope(self, { one.array }).tasks > tasks(one) then c.array = one.array end
  plan_cancel(self, c)
end

local function confirm_cancel(self)
  local c, before = self.cancel, self.cancel.scope.mark
  plan_cancel(self, c)                         -- the queue may have moved since the question was asked
  if self.mode ~= "cancel" then return end
  if c.scope.mark ~= before then c.note = "This changed while you were looking. Check it again."; return end
  local ids, argv = {}, { "scancel" }
  for i, r in ipairs(c.scope.rows) do ids[i], argv[i + 1] = r.id, r.id end
  local text = table.concat(ids, " ")
  self.mode, self.msg = "list", "cancelling " .. text .. "..."
  local ok = run(self, "scancel " .. text, argv, function(out, err)
    if not out then self.msg = "scancel " .. text .. ": " .. err; return end
    self.msg = "cancelled " .. text
    for _, id in ipairs(ids) do self.marked[id] = nil end
    load_live(self)
  end)
  if not ok then self.msg = "already cancelling " .. text end
end

-- ------------------------------------------------------------------ storage
local function load_quota(self)
  for _, q in ipairs{ { "home", "userquota" }, { "project", "groupquota" } } do
    run(self, q[2], { q[2] }, function(out, err)
      local r = { err = err }
      local part
      for line in lines(out) do
        part = line:match("^(%u+)%s+|%s*$") or part
        local k, v = line:match("^(%a[%a ]-)%s+|%s*(.-)%s*$")
        if part and k and v and v ~= "" then r[part .. " " .. k] = v end
      end
      if out and not r["BYTES Usage"] then r.err = q[2] .. ": unexpected output" end
      self.quota[q[1]] = r
    end, 30)
  end
end

local load_scan
load_scan = function(self)
  local part = not self.scan_idle and slurp(SCAN .. ".part") or nil     -- idle: what an interrupted scan left behind
  local text = part or slurp(SCAN)
  local rows, sum = {}, { bytes = 0, files = 0, old = 0, oldb = 0, soon = 0, soonb = 0 }
  for line in lines(text) do
    local b, c, o, ob, w, wb, name = line:match("^(%d+)\t(%d+)\t(%d+)\t(%d+)\t(%d+)\t(%d+)\t(.*)$")
    if b then
      local r = { bytes = tonumber(b), files = tonumber(c), old = tonumber(o), oldb = tonumber(ob), soon = tonumber(w), soonb = tonumber(wb), name = name }
      rows[#rows + 1] = r
      for k in pairs(sum) do sum[k] = sum[k] + r[k] end
    end
  end
  table.sort(rows, function(a, b)            -- most at risk first
    if a.oldb + a.soonb ~= b.oldb + b.soonb then return a.oldb + a.soonb > b.oldb + b.soonb end
    if a.bytes ~= b.bytes then return a.bytes > b.bytes end
    return a.name < b.name
  end)
  self.scan = { rows = rows, sum = sum, partial = part ~= nil, any = text ~= nil,
    unread = not part and select(2, (slurp(SCAN .. ".err") or ""):gsub("\n", "\n")) or 0, date = self.scan and self.scan.date }
  -- a running scan holds the lock
  run(self, "scandate", { "sh", "-c", [[flock -n "$1.lock" true && echo idle || echo busy; date -r "$1" '+%b %d %H:%M' 2>/dev/null; :]], "sh", SCAN }, function(out)
    local was = self.scan_idle
    self.scan_idle = (out or ""):match("^idle") ~= nil
    self.scan.date = trim((out or ""):match("\n([^\n]+)") or "")
    if self.scan_idle ~= was then load_scan(self) end
  end)
end

local function start_scan(self)
  self.scan_idle = nil
  local ok = run(self, "scan", { "bash", HOME .. "/.config/rex/cluster/scratch-scan.sh", SCRATCH, SCAN }, function(_, err)
    self.msg = err and "the scan stopped: " .. err or "the scan is finished"
    load_scan(self)
  end, 1900)
  self.msg = ok and "scanning " .. SCRATCH .. "; you can leave this screen" or "a scan is already running"
end

local function size_text(b)
  local u = { "B", "K", "M", "G", "T" }
  local i = 1
  while b >= 1000 and i < #u do b, i = b / 1024, i + 1 end
  return (i == 1 and "%d%s" or "%.1f%s"):format(b, u[i])
end
local function count_text(n)
  return n >= 1e6 and ("%.1fM"):format(n / 1e6) or n >= 1e4 and ("%.0fk"):format(n / 1e3) or tostring(n)
end

-- ------------------------------------------------------------------ drawing
local keys_line = U.keys

local function next_in(self)
  return math.max(0, math.ceil((self.next_at or 0) - rex.time.monotonic()))
end

-- Print lines from an offset; returns the offset after clamping it.
local function scroll(f, all, top, draw)
  top = clamp(top, 0, math.max(#all - f.height, 0))
  for i = 1, math.min(f.height, #all - top) do draw(i, all[top + i]) end
  return top
end

local function draw_detail(self, f)
  local d = self.detail
  local head, rest = f:cut_top(3)
  local x = head:print(2, 1, S.title("◆ Job Detail: " .. d.id))
  head:print(x + 2, 1, S.dim(d.name))
  head:print(2, 2, S.dim("─────────────────────────"))
  local body, foot = rest:cut_bottom(3)
  d.top = scroll(body, d.lines, d.top, function(y, line)
    local k, v = line:match("^([%w_/:]+)=(.*)$")
    if not k then return body:print(2, y, line) end
    local at = body:print(2, y, S.label(k))
    at = body:print(at, y, S.dim("="))
    body:print(at, y, v)
  end)
  if #d.lines > body.height then
    foot:print(2, 1, S.dim(("%d-%d of %d lines"):format(d.top + 1, math.min(#d.lines, d.top + body.height), #d.lines)))
  end
  if self.msg then foot:print(2, 2, S.warn(self.msg)) end
  keys_line(foot, 3, "", { "Esc/q", "back" }, { "j/k", "scroll" }, { "e", "editor" }, { "l", "lnav" }, { "t", "tailspin" },
    { "O", "log below" }, { "c", "copy submit cmd" })
end

local function draw_submit(self, f)
  local c = self.submit
  local x = f:print(2, 1, S.title("◆ Copy submit command: " .. c.id))
  f:print(x + 2, 1, S.dim(c.name))
  f:print(2, 2, S.dim("─────────────────────────"))
  local body, foot = f:cut_bottom(2)
  local y = 4
  local function block(label, text)
    body:print(2, y, S.label(label)); y = y + 1
    local w = rex.text.wrap(text, math.max(f.width - 8, 20))
    if type(w) == "string" then local t = {}; for l in lines(w) do t[#t + 1] = l end; w = t end
    for _, l in ipairs(w) do body:print(5, y, l); y = y + 1 end
    y = y + 1
  end
  if c.loading then body:print(2, y, S.dim("Loading..."))
  elseif c.err then body:print(2, y, S.warn(c.err))
  else
    block("Command", c.line); block("Run from", c.dir); block("To run it again from anywhere", c.again)
    body:print(2, y, S.dim("Submitted " .. c.at .. "   ·   output " .. c.log))
    body:print(2, y + 1, S.dim("SLURM stores the arguments without their original quoting; check arguments that had spaces."))
  end
  if self.msg then foot:print(2, 1, S.warn(self.msg)) end
  keys_line(foot, 2, "", { "y", "copy command" }, { "Y", "copy with cd" }, { "Esc/q", "back" })
end

local function draw_cancel(self, f)
  local c, s = self.cancel, self.cancel.scope
  local rows, one = s.rows, s.rows[1]
  local array = #rows == 1 and (c.whole or one.n > 1)
  local what = array and "the array " .. one.id or #rows .. " job" .. (#rows == 1 and "" or "s")
  if s.tasks > #rows then what = what .. (" (%d tasks)"):format(s.tasks) end
  f:print(2, 1, S.danger("⚠ Cancel " .. what .. "?"))
  f:print(2, 2, S.dim("─────────────────────────"))
  local _, rest = f:cut_top(3)
  local ids = {}
  for i, r in ipairs(rows) do ids[i] = r.id end
  local body, foot = rest:cut_top(clamp(rest.height - 9, 2, #rows + 1))
  if #rows > body.height - 1 then f:print(2, 2, S.warn(("%d more not shown in this list"):format(#rows - body.height + 1))) end
  body:list{ items = rows, columns = { { title = "JobID" }, { title = "State" }, { title = "Job Name" }, { title = "Elapsed", align = "right" }, { title = "Node" } },
    row = function(r)
      local text = states_text(r.states)
      local only = next(r.states)
      if r.n == 1 then text = (STATE[only] or S.plain)(only) end
      return { r.id, text, r.name, short(r.used), r.node }
    end }
  foot:print(2, 1, S.danger(c.note or ""))
  local x = foot:print(2, 2, S.dim("This runs:  "))
  foot:print(x, 2, S.bold("scancel " .. table.concat(ids, " ")))
  if s.running > 0 then
    foot:print(2, 4, S.warn(s.running .. " running job(s) will be killed now. Work since their last checkpoint is lost."))
  end
  foot:print(2, 5, S.warn("This cannot be undone." .. (self.err and "  The queue was last read at " .. (self.at or "?") .. "." or "")))
  if c.array then
    x = foot:print(2, 7, S.key("a"))
    foot:print(x, 7, S.dim(c.whole and "  cancel only task " .. c.ids[1] .. " instead"
      or ("  cancel the whole array %s instead (%d tasks)"):format(c.array, scope(self, { c.array }).tasks)))
  end
  x = foot:print(2, 9, S.danger("y"))
  x = foot:print(x, 9, S.dim("  yes, cancel      "))
  x = foot:print(x, 9, S.key("any other key"))
  foot:print(x, 9, S.dim("  no, keep them"))
end

local function start_text(s)
  local y, mo, d, h, mi, se = (s or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
  if not y then return "—" end
  local t = os.time{ year = int(y), month = int(mo), day = int(d), hour = int(h), min = int(mi), sec = int(se) }
  local m = math.floor((t - os.time()) / 60 + 0.5)
  local rel = m >= 1440 and ("in %dd%dh"):format(math.floor(m / 1440), math.floor(m % 1440 / 60))
    or m >= 60 and ("in %dh%02dm"):format(math.floor(m / 60), m % 60) or m > 0 and ("in %dm"):format(m) or "now"
  return os.date("%b %d %H:%M", t) .. " (" .. rel .. ")"
end

local function draw_prio(self, f)
  local p = self.prio
  local seen, n = {}, 0
  for _, j in ipairs(p.jobs or {}) do if not seen[j.id] then seen[j.id] = true; n = n + 1 end end
  local head, rest = f:cut_top(5)
  local x = head:print(2, 1, S.title("◆ Queue Priority"))
  x = head:print(x + 2, 1, S.count(tostring(n)))
  x = head:print(x, 1, S.dim(" pending"))
  if p.share then
    x = head:print(x, 1, S.dim("  ·  fairshare "))
    x = head:print(x, 1, share_style(p.share)(("%.6f"):format(p.share)))
    head:print(x, 1, S.dim("  ·  effective usage " .. p.usage))
  end
  if p.w then head:print(2, 2, S.dim(("weights: age %d · fairshare %d · jobsize %d · partition %d · qos %d"):format(p.w[1], p.w[2], p.w[3], p.w[4], p.w[5]))) end
  if p.users then
    x = head:print(2, 3, S.dim("fairshare rank "))
    x = head:print(x, 3, S.count("#" .. p.rank))
    head:print(x, 3, S.dim((" of %d users with jobs in the queue"):format(p.users)))
  end
  head:print(2, 4, S.dim("─────────────────────────"))
  local body, foot = rest:cut_bottom(3)
  if p.err then body:print(2, 1, S.warn(p.err))
  elseif not p.jobs then body:print(2, 1, S.dim("Loading..."))
  else
    if #p.proj > 0 then
      local top
      top, body = body:cut_top(math.min(#p.proj + 3, math.max(4, math.floor(body.height / 2))))
      top:print(2, 1, S.dim("If you submitted a job now"))
      local _, t = top:cut_top(1)
      t:list{ items = p.proj, columns = { { title = "Partition" }, { title = "Rank", align = "right" }, { title = "Est. Priority", align = "right" } },
        row = function(q)
          if q.n == 0 then return { q.part, fg.green("queue empty"), "—" } end
          return { q.part, rank_style(q.rank, q.n)(q.rank .. " / " .. q.n), tostring(q.prio) }
        end }
    end
    body:print(2, 1, S.dim("Your pending jobs"))
    local _, t = body:cut_top(1)
    if #p.jobs == 0 then t:print(2, 1, S.dim("No pending jobs."))
    else
      self.prio_cur = clamp(self.prio_cur, 1, #p.jobs)
      t:list{ items = p.jobs, selected = self.prio_cur, selected_style = S.sel2,
        columns = { { title = "JobID" }, { title = "Job Name", max_width = 24 }, { title = "Partition" }, { title = "Rank", align = "right" },
          { title = "Priority", align = "right" }, { title = "Age", align = "right" }, { title = "FairShare", align = "right" },
          { title = "JobSize", align = "right" }, { title = "Part", align = "right" }, { title = "QOS", align = "right" },
          { title = "Est. Start" }, { title = "Reason" } },
        row = function(j)
          return { j.label, j.name, j.part, rank_style(j.rank, j.n)(j.rank .. " / " .. j.n), tostring(j.prio), tostring(j.age),
            tostring(j.fs), tostring(j.size), tostring(j.pp), tostring(j.qos), start_text(j.start), j.reason }
        end }
    end
  end
  foot:print(2, 2, S.dim("Rank = position among pending jobs in the partition by priority; backfill can start smaller jobs earlier."))
  keys_line(foot, 3, "Updated " .. (self.at or "-") .. "  ·  ", { "Esc/q/p", "back" }, { "j/k", "scroll" })
end

local function draw_storage(self, f)
  f:print(2, 1, S.title("◆ Storage"))
  f:print(2, 2, S.dim("─────────────────────────"))
  local y = 3
  for _, q in ipairs{ { "home", HOME }, { "project", "/projects/standard (whole group)" } } do
    local r = self.quota[q[1]]
    local x = f:print(2, y, S.label(q[1]))
    f:print(math.max(x + 1, 11), y, S.dim(q[2])); y = y + 1
    if not r then f:print(4, y, S.dim("Loading...")); y = y + 1
    elseif r.err then f:print(4, y, S.warn(r.err)); y = y + 1
    else
      for _, k in ipairs{ { "BYTES", "space" }, { "FILES", "files" } } do
        local p = tonumber((r[k[1] .. " Percent used"] or ""):match("[%d%.]+")) or 0
        local st = p >= 90 and fg.red or p >= 75 and fg.yellow or fg.green
        local n = clamp(math.floor(p / 5 + 0.5), 0, 20)
        x = f:print(4, y, S.dim(k[2] .. "  "))
        x = f:print(x, y, st(("█"):rep(n)))
        x = f:print(x, y, S.dim(("░"):rep(20 - n)))
        x = f:print(x, y, st(("  %3.0f%%"):format(p)))
        f:print(x, y, ("   %s of %s"):format(r[k[1] .. " Usage"] or "?", r[k[1] .. " Quota"] or "?")); y = y + 1
      end
    end
  end
  y = y + 1
  local s = self.scan or { rows = {}, sum = {} }
  local x = f:print(2, y, S.label("scratch"))
  x = f:print(x + 1, y, S.dim(" " .. SCRATCH .. "  "))
  if s.any then
    x = f:print(x, y, ("%s in %s files"):format(size_text(s.sum.bytes), count_text(s.sum.files)))
    f:print(x, y, s.partial and S.warn("  scanning, partial") or S.dim("  scanned " .. (s.date or "") .. (s.unread > 0 and ("  (%d paths could not be read)"):format(s.unread) or "")))
    y = y + 1
    x = f:print(4, y, (s.sum.old > 0 and fg.red or fg.green)(("%s past 30 days"):format(size_text(s.sum.oldb))))
    x = f:print(x, y, S.dim("  ·  "))
    x = f:print(x, y, (s.sum.soon > 0 and fg.yellow or fg.green)(("%s within a week of it"):format(size_text(s.sum.soonb))))
    f:print(x, y, S.dim("  ·  MSI deletes scratch files after 30 days, without backup"))
  else f:print(x, y, S.warn("not scanned yet: press s")) end
  local _, rest = f:cut_top(y + 1)
  local body, foot = rest:cut_bottom(3)
  if #s.rows > 0 then
    self.store_cur = clamp(self.store_cur or 1, 1, #s.rows)
    body:list{ items = s.rows, selected = self.store_cur, selected_style = S.sel2,
      columns = { { title = "  Folder", max_width = 44 }, { title = "Size", align = "right" }, { title = "Files", align = "right" },
        { title = "Past 30 days", align = "right" }, { title = "Within a week", align = "right" } },
      row = function(r)
        return { "  " .. r.name, size_text(r.bytes), count_text(r.files),
          r.old > 0 and fg.red(size_text(r.oldb) .. " / " .. count_text(r.old)) or S.dim("–"),
          r.soon > 0 and fg.yellow(size_text(r.soonb) .. " / " .. count_text(r.soon)) or S.dim("–") }
      end }
  end
  if self.msg then foot:print(2, 2, S.warn(self.msg)) end
  keys_line(foot, 3, "", { "Esc/q/u", "back" }, { "j/k", "scroll" }, { "s", "scan scratch (takes minutes)" }, { "r", "refresh" })
end

local function draw_box(self, f)          -- estimated rank of a job submitted now, bottom right
  local n = math.min(#self.prio.proj, 4)
  local w = f.width
  f:print(1, 1, S.dim("╭" .. ("─"):rep(w - 2) .. "╮"))
  f:print(1, 2, S.dim("│ est. rank if submitted now"))
  for i = 1, n do
    local p = self.prio.proj[i]
    f:print(1, 2 + i, S.dim("│ "))
    f:print(3, 2 + i, p.part)
    local r = p.n == 0 and "queue empty" or ("#%d / %d"):format(p.rank, p.n)
    f:print(w - 1 - rex.text.width(r), 2 + i, rank_style(p.rank, p.n)(r))
  end
  for y = 2, n + 2 do f:print(w, y, S.dim("│")) end
  f:print(1, n + 3, S.dim("╰" .. ("─"):rep(w - 2) .. "╯"))
end

local function draw_list(self, f)
  local wide = f.width >= 120              -- a narrow pane drops the Comment column and shortens names
  local slim = f.width < 100
  local name_w = wide and 50 or slim and 14 or 26
  local bar, foot
  -- header
  local x = f:print(2, 1, S.title("◆ SLURM Job Monitor"))
  x = f:print(x + 2, 1, S.count(tostring(#self.live)))
  x = f:print(x, 1, S.dim(" jobs"))
  local mods = {}
  if self.filter ~= "" and not self.typing then mods[#mods + 1] = ('filter "%s" (%d shown)'):format(self.filter, #self.view) end
  if self.only then mods[#mods + 1] = "only what needs attention" end
  if self.sort > 1 then mods[#mods + 1] = "sorted by " .. SORTS[self.sort] end
  if self.group then mods[#mods + 1] = "arrays grouped" end
  if next(self.marked) then local n = 0; for _ in pairs(self.marked) do n = n + 1 end; mods[#mods + 1] = n .. " marked" end
  if next(self.state.watch) then local n = 0; for _ in pairs(self.state.watch) do n = n + 1 end; mods[#mods + 1] = n .. " watched" end
  if #mods > 0 then x = f:print(x, 1, S.warn("  ·  " .. table.concat(mods, "  ·  "))) end
  local p = self.prio
  if p.share then
    local a, b = ("● %.3f"):format(p.share), p.users and ("  ·  #%d/%d users in queue"):format(p.rank, p.users) or ""
    if x + 12 + rex.text.width(a .. b) > f.width then b = "" end
    local at = f.width - rex.text.width("fairshare " .. a .. b)
    if at > x then
      at = f:print(at, 1, S.dim("fairshare "))
      at = f:print(at, 1, share_style(p.share)(a))
      f:print(at, 1, S.dim(b))
    end
  end
  f:print(2, 2, S.dim("─────────────────────────"))
  -- alerts, filter, warnings
  local y = 3
  for i, a in ipairs(self.alerts) do
    if i == 4 then f:print(2, y, S.danger(("✖ … and %d more"):format(#self.alerts - 3))); y = y + 1; break end
    if a.warn then f:print(2, y, S.warn(("%s %s %s  %s: %s (at %s)"):format(a.warn == "TIME" and U.ICON.time or U.ICON.mem, a.warn, a.id, a.name, a.text, a.clock)))
    else f:print(2, y, S.danger(("%s %s %s  %s at %s"):format(U.job_icon(a.state), a.state, a.id, a.name, a.stop:sub(12, 16)))) end
    y = y + 1
  end
  if #self.alerts > 0 then f:print(4, y, S.dim("press d to dismiss")); y = y + 1 end
  if self.typing then
    x = f:print(2, y, S.key("/"))
    x = f:print(x, y, self.filter .. "█")
    f:print(x, y, S.dim(("   %d shown · Enter keep · Esc clear"):format(#self.view + #self.done_view))); y = y + 1
  end
  if self.err then
    f:print(2, y, S.warn("⚠ " .. self.err .. (self.at and "; showing jobs as of " .. self.at or ""))); y = y + 1
  end
  _, bar = f:cut_top(y)
  -- status and keys
  bar, foot = bar:cut_bottom(2)
  if self.msg then foot:print(2, 1, S.warn(self.msg))
  else foot:print(2, 1, S.dim(("Updated %s  ·  next in %ds"):format(self.at or "-", next_in(self)))) end
  local d = #self.alerts > 0 and { "d", "dismiss alerts" } or { "u", "storage" }
  keys_line(foot, 2, "", { "enter", "log" }, { "v", "detail" }, { "x", "cancel" }, { "w", "watch" }, { "!", "needs attention" }, { "/", "filter" },
    d, { "p", "priority" }, { "l", "lnav" }, { "c", "copy submit cmd" }, { "?", "all keys" }, { "q", "close" })
  -- log tail
  if self.tail_on then
    local pane
    local n = clamp(math.floor(f.height / 4), 4, 15)
    bar, pane = bar:cut_bottom(n + 1)
    local t = self.tail or {}
    pane:print(2, 1, S.dim("── log" .. (self.tail_id and " of " .. self.tail_id or "") .. " ── " .. (t.head or "") .. " ──"))
    local ls = t.lines or {}
    local from = math.max(0, #ls - n)
    for i = 1, math.min(n, #ls) do pane:print(2, i + 1, ls[from + i]) end
  end
  -- active jobs
  if #self.view == 0 then
    local text = not self.loaded and (self.err and "" or "Loading jobs...") or self.only and "No running or pending job needs attention." or #self.live > 0 and "No jobs match the filter." or "No jobs found."
    bar:print(2, 1, S.dim(text))
    _, bar = bar:cut_top(2)
  else
    local top
    top, bar = bar:cut_top(math.min(#self.view + 1, #self.done_view > 0 and math.max(4, bar.height - 8) or bar.height))
    local cols = { { title = "  JobID" }, { title = "State" }, { title = "Job Name", max_width = name_w } }
    if wide then cols[#cols + 1] = { title = "Comment", max_width = 30 } end
    for _, c in ipairs{ { title = "Time Left", align = "right" }, { title = "Elapsed", align = "right" }, { title = "Node", max_width = slim and 8 or 24 },
      { title = "#CPUs", align = "right" }, { title = "Req Mem", align = "right" }, { title = "Peak Mem", align = "right" } } do
      if not (slim and c.title == "#CPUs") then cols[#cols + 1] = c end
    end
    top:list{ items = self.view, columns = cols, selected = not self.in_done and self.cur or nil, selected_style = S.sel,
      row = function(j)
        local mark = self.marked[cancel_id(j)]
        local mem = ""
        if not j.group and j.state == "RUNNING" then
          local u = self.mem[j.id]
          local fr = mem_frac(u, self.req[j.id], int(j.cpus))
          mem = fr and mem_style(fr)(("%.1fG %s"):format(u, pct(fr))) or u and u > 0 and ("%.1fG"):format(u) or "–"
        end
        local r = { mark and S.danger("✓ " .. j.id) or self.state.watch[watch_id(j)] and S.key("◉ " .. j.id) or "  " .. j.id, state_style(j)(state_icon(j) .. " " .. j.state), j.name }
        if wide then r[#r + 1] = comment_style(j)(comment_text(j)) end
        local _, near = time_left(j)
        r[#r + 1] = near and S.danger(U.ICON.time .. " " .. short(j.left)) or short(j.left)
        for _, v in ipairs{ short(j.used), j.node } do r[#r + 1] = v end
        if not slim then r[#r + 1] = j.cpus end
        r[#r + 1] = j.req; r[#r + 1] = mem
        return r
      end }
  end
  -- finished jobs, with the estimated-rank box beside them when it fits
  if self.prio.proj and #self.prio.proj > 0 and f.width >= 128 and bar.height >= 7 then
    local w = 30
    for i = 1, math.min(#self.prio.proj, 4) do
      local q = self.prio.proj[i]
      w = math.max(w, #q.part + #("#%d / %d"):format(q.rank, q.n) + 6)
    end
    local side
    bar, side = bar:cut_right(w)
    local h = math.min(#self.prio.proj, 4) + 3
    local _, box = side:cut_bottom(h)
    draw_box(self, box)
  end
  if #self.done_view > 0 and bar.height >= 4 then
    local head, t = bar:cut_top(2)
    local n, short_list = #self.done_view, not (self.all_done or self.only or self.filter ~= "")
    x = head:print(2, 2, S.dim(("Finished (last %dh)   %s%d"):format(self.hours, self.in_done and self.done_cur .. " of " or "", n)))
    if n > DONE_ROWS and (short_list or self.all_done) then
      x = head:print(x + 2, 2, S.key("f")); head:print(x, 2, S.dim(short_list and (" shows all, not just %d"):format(DONE_ROWS) or " shows fewer"))
    end
    if short_list then t = t:cut_top(math.min(t.height, DONE_ROWS + 1)) end
    local noted, today = false, os.date("%Y-%m-%d")
    for _, j in ipairs(self.done_view) do if j.comment ~= "NA" then noted = true end end
    local cols = { { title = "  JobID" }, { title = "State" }, { title = "Job Name", max_width = math.min(name_w, 40) } }
    if wide and noted then cols[#cols + 1] = { title = "Comment", max_width = 30 } end
    for _, c in ipairs{ { title = "Ended", align = "right" }, { title = "Elapsed", align = "right" }, { title = "Mem", align = "right" }, { title = "CPU", align = "right" } } do cols[#cols + 1] = c end
    t:list{ items = self.done_view, columns = cols, selected = self.in_done and self.done_cur or nil, selected_style = S.sel2,
      row = function(j)
        local m, c = mem_frac(j.peak, j.req, j.ncpu), cpu_frac(j)
        local r = { S.dim("  " .. j.id), (STATE[j.state] or S.dim)(state_icon(j) .. " " .. j.state), S.dim(j.name) }
        if wide and noted then r[#r + 1] = S.dim(j.comment) end
        for _, v in ipairs{ S.dim((j.stop:sub(1, 10) == today and "" or j.stop:sub(6, 10) .. " ") .. j.stop:sub(12, 16)), S.dim(short(j.used)), m and mem_style(m)(pct(m)) or "", c and cpu_style(c)(pct(c)) or "" } do r[#r + 1] = v end
        return r
      end }
  end
end

-- ------------------------------------------------------------------ keys
local function step(self, d)
  if self.in_done then
    if d < 0 and self.done_cur == 1 and #self.view > 0 then self.in_done, self.cur = false, #self.view
    else self.done_cur = clamp(self.done_cur + d, 1, #self.done_view) end
  elseif d > 0 and self.cur >= #self.view and #self.done_view > 0 then self.in_done, self.done_cur = true, 1
  else self.cur = clamp(self.cur + d, 1, math.max(#self.view, 1)) end
end

local function moved(self)
  if self.in_done then self.done_id = self.done_view[self.done_cur] and self.done_view[self.done_cur].id
  else self.sel_id = self.view[self.cur] and self.view[self.cur].id end
  refresh_tail(self)
end

local function key_filter(self, ev, k)
  if k == "enter" then self.typing = false
  elseif k == "esc" then self.typing, self.filter = false, ""
  elseif k == "backspace" then self.filter = self.filter:gsub("[%z\1-\127\194-\244][\128-\191]*$", "")
  elseif ev.text then self.filter = self.filter .. ev.text end
  rebuild(self); moved(self)
end

local function key_list(self, k)
  if MOVE[k] and math.abs(MOVE[k]) <= 10 then
    for _ = 1, math.abs(MOVE[k]) do step(self, MOVE[k] > 0 and 1 or -1) end
    return moved(self)
  end
  if k == "q" or k == "Q" then return self:close()
  elseif k == "esc" then
    if next(self.marked) then self.marked = {} elseif self.only then self.only = false; rebuild(self) elseif self.filter ~= "" then self.filter = ""; rebuild(self) end
  elseif k == "home" then self.in_done, self.cur = #self.view == 0, 1; self.done_cur = 1; moved(self)
  elseif k == "end" or k == "G" then
    if #self.done_view > 0 then self.in_done, self.done_cur = true, #self.done_view else self.cur = math.max(#self.view, 1) end
    moved(self)
  elseif k == "v" or k == "V" then open_detail(self)
  elseif k == "c" then open_submit(self)
  elseif k == "p" or k == "P" then self.mode, self.prio_cur = "prio", 1; load_prio(self)
  elseif k == "u" then self.mode = "storage"; load_quota(self); load_scan(self)
  elseif k == "enter" then open_log(self, "enter")
  elseif k == "O" then open_log(self, "below")
  elseif k == "o" then self.tail_on = not self.tail_on; refresh_tail(self)
  elseif k == "e" or k == "E" then open_log(self, "e")
  elseif k == "l" or k == "L" then open_log(self, "l")
  elseif k == "t" or k == "T" then open_log(self, "t")
  elseif k == " " then
    local j = not self.in_done and self.view[self.cur]
    if j then
      local id = cancel_id(j)
      self.marked[id] = not self.marked[id] or nil
      if self.cur < #self.view then self.cur = self.cur + 1; moved(self) end
    end
  elseif k == "x" then open_cancel(self)
  elseif k == "w" then toggle_watch(self)
  elseif k == "!" then self.only = not self.only; rebuild(self); moved(self)
  elseif k == "/" then self.typing = true
  elseif k == "s" then self.sort = self.sort % #SORTS + 1; rebuild(self)
  elseif k == "g" then self.group = not self.group; rebuild(self)
  elseif k == "f" then self.all_done = not self.all_done
  elseif k == "d" then self.alerts = {}
  elseif k == "r" then load_live(self); load_mem(self); load_done(self); load_prio(self) end
end

local HELP = {
  "Jobs", { "v", "details" }, { "x", "cancel (asks first)" }, { "space", "mark, to cancel several" },
  { "w", "watch: tell me when it starts and ends" }, { "c", "copy its submit command" }, { "p", "queue priority" },
  "Logs", { "enter", "open in a pane below" }, { "O", "same, but stay here" }, { "o", "last lines, in this pane" },
  { "l", "lnav" }, { "t", "tailspin" }, { "e", "editor" },
  "View", { "!", "only what needs attention" }, { "/", "filter by any column" }, { "s", "sort" }, { "g", "group arrays" }, { "f", "all finished jobs, or the newest few" },
  { "u", "storage" }, { "d", "dismiss alerts" }, { "r", "refresh now" },
  "Move", { "j/k", "down, up" }, { "PgUp/PgDn", "ten rows" }, { "home/end", "first, last" },
  { "Esc", "clear marks, then !, then filter" }, { "q", "back, or close the block" },
}
U.legend(HELP, "run", "queue", "hold", "dep", "stuck", "move", "pause", "ok", "fail", "time", "mem", "node", "cancel", "cage")

rex.block_type{
  name = "com.loulou.cluster.jobs",
  title = "Slurm jobs",
  description = "Slurm job monitor: my jobs, their logs, priority, efficiency and alerts.",
  options = { hours = "number?", items = "number?" },
  create = function(self)
    local o = self.options or {}
    self.hours, self.items = int(o.hours or 24), int(o.items or 50)
    self.jobs_running, self.quota = {}, {}
    self.live, self.done, self.view, self.done_view, self.states = {}, {}, {}, {}, {}
    self.mem, self.req, self.logs, self.waiting, self.panes, self.marked = {}, {}, {}, {}, {}, {}
    self.state.watch, self.told = self.state.watch or {}, {}
    self.alerts, self.alerted, self.started = {}, {}, os.date("%Y-%m-%dT%H:%M:%S")
    self.cur, self.done_cur, self.prio_cur, self.sort, self.filter, self.mode = 1, 1, 1, 1, "", "list"
    self.prio = {}
    self:set_title("Slurm jobs")
    C0.tidy()
    self:every(0.2, function() if next(self.jobs_running) then collect(self) end end)
    self:every(1, function() if self.mode == "list" then self:redraw() end end)       -- the countdown
    self:every(FAST, function()
      self.next_at = rex.time.monotonic() + FAST
      load_live(self); refresh_tail(self)
    end)
    self:every(MEM, function() load_mem(self); if self.mode == "prio" then load_prio(self) end
      if self.mode == "storage" then load_scan(self) end end)
    self:every(SLOW, function() load_done(self) end)
    self:every(PRIO, function() load_prio(self) end)
    self.next_at = rex.time.monotonic() + FAST
    load_live(self); load_done(self); load_prio(self)
  end,
  -- KEYS. ev.text is the typed character (so "G" and "g" differ); ev.key names the others.
  key = function(self, ev)
    local k = ev.text or ev.key
    if k == "ctrl+c" then return self:close() end
    self.msg = nil
    if not self.typing and self.mode ~= "cancel" and U.help_key(self, k) then return self:redraw() end
    if self.typing then key_filter(self, ev, k)
    elseif self.mode == "list" then key_list(self, k)
    elseif self.mode == "cancel" then
      if k == "y" then confirm_cancel(self)
      elseif k == "a" and self.cancel.array then self.cancel.whole, self.cancel.note = not self.cancel.whole, nil; plan_cancel(self, self.cancel)
      else self.mode = "list" end          -- a stray key never cancels anything
    elseif self.mode == "submit" then
      if k == "esc" or k == "q" then self.mode = self.submit.from
      elseif k == "y" and self.submit.line then self:copy(self.submit.line); self.msg = "copied the command to the clipboard"
      elseif k == "Y" and self.submit.line then self:copy(self.submit.again); self.msg = "copied the command, with cd, to the clipboard" end
    elseif self.mode == "prio" then
      if k == "esc" or k == "q" or k == "p" then self.mode = "list"
      elseif k == "r" then load_prio(self)
      elseif MOVE[k] then self.prio_cur = self.prio_cur + MOVE[k] end
    elseif self.mode == "storage" then
      if k == "esc" or k == "q" or k == "u" then self.mode = "list"
      elseif MOVE[k] then self.store_cur = (self.store_cur or 1) + MOVE[k]
      elseif k == "s" then start_scan(self)
      elseif k == "r" then load_quota(self); load_scan(self) end
    elseif self.mode == "detail" then
      if k == "esc" or k == "q" then self.mode = "list"
      elseif MOVE[k] then self.detail.top = math.max(0, self.detail.top + MOVE[k])
      elseif k == "c" then open_submit(self)
      elseif k == "e" or k == "l" or k == "t" then open_log(self, k)
      elseif k == "O" then open_log(self, "below")
      elseif k == "enter" then open_log(self, "enter") end
    end
    self:redraw()
  end,
  draw = function(self, f)
    if self.help then U.draw_help(self, f, "Slurm", HELP)
    elseif self.mode == "detail" then draw_detail(self, f)
    elseif self.mode == "submit" then draw_submit(self, f)
    elseif self.mode == "cancel" then draw_cancel(self, f)
    elseif self.mode == "prio" then draw_prio(self, f)
    elseif self.mode == "storage" then draw_storage(self, f)
    else draw_list(self, f) end
  end,
}
