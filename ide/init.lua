-- PROTOTYPE. One screen for everything on the cluster: a list of Slurm jobs, corral sessions, agents and pull requests
-- on the left, whatever is selected on the right, and a bar on top that always shows the essentials.
--
--   rex block new com.loulou.ide.main
--
-- Loaded by this line in ../init.lua, next to the "cluster" plugin (a plugin of its own, so an error here cannot take
-- the other blocks down; restart it with: rex api call server.plugin_restart '{"name":"ide"}'):
--   rex.plugin{ name = "ide", module = "ide" }
--
-- It changes nothing on the cluster, except for m, which types your answer or message into an agent's pane. Opening things (enter) uses
-- floating panes, and held jobs go to the approval pane of ../cluster.
-- Data comes from the same places as the other blocks: squeue, corral ls, agents-status.lua and project-scan.py.

local C = require("cluster.common")
local U = require("cluster.ui")
local RE = require("ide.restart")
local I = U.ICON
-- approve.lua also declares the approval block, which the cluster plugin already provides: only take its functions.
local approve
do
  local declare = rex.block_type
  rex.block_type = function() end
  local ok, m = pcall(require, "cluster.approve")
  rex.block_type = declare
  approve = assert(ok and m, m)
end

local PROJECTS = C.settings.projects or {}
local SCAN = C.HOME .. "/.config/rex/cluster/project-scan.py"
local CORRAL = C.which("corral")
local HOST_JOB = (C.slurp("/proc/self/cgroup") or ""):match("/job_(%d+)")      -- the job this Rex server runs in
local WIDE = 90                     -- columns below which list and details take turns
local TTL = { screen = 2, log = 3, details = 30, inside = 60, script = 3600, pr = 120 }     -- seconds before the right side reads again

-- ------------------------------------------------------------------ styles
local style = rex.tui.style
-- Red needs you, amber failed or runs low, blue runs, green went well; orange and light blue are titles and headings.
local HEX = { text = "#e4e4e4", soft = "#9e9e9e", dim = "#767676", faint = "#5f5f5f", key = "#ffaf5f", busy = "#5fafff", warn = "#ffaf00", danger = "#ff5f5f", good = "#87d787" }
local S = {
  dim = style{ fg = "#767676" }, faint = style{ fg = HEX.faint }, label = style{ bold = true, fg = "#87d7ff" }, title = style{ bold = true, fg = HEX.key },
  key = style{ bold = true, fg = HEX.key }, warn = style{ fg = HEX.warn }, danger = style{ bold = true, fg = HEX.danger }, good = style{ fg = HEX.good }, busy = style{ fg = HEX.busy },
  line = style{ fg = "#4e4e4e" }, plain = style{}, bold = style{ bold = true }, bad = style{ fg = HEX.warn },
}
local HEX_OF = { [S.dim] = HEX.dim, [S.busy] = HEX.busy, [S.warn] = HEX.warn, [S.bad] = HEX.warn, [S.danger] = HEX.danger, [S.good] = HEX.good }
local BAR, SEL, URGENT, MILD, BAND = "#262626", "#3a3a3a", "#3a1a1a", "#33270f", "#303030"
local cache_style = {}
local function on(bg, fg, bold)                      -- a style with a background, made once
  local k = bg .. (fg or "") .. (bold and "b" or "")
  cache_style[k] = cache_style[k] or style{ bg = bg ~= "" and bg or nil, fg = fg, bold = bold or nil }
  return cache_style[k]
end

-- ------------------------------------------------------------------ text
local width = rex.text.width
local function fit(text, w)
  if w < 1 then return "" end
  if #text <= w then return text end
  if not text:find("[\128-\255]") then return text:sub(1, w - 1) .. "…" end
  if width(text) <= w then return text end
  local out, used = {}, 1
  for ch in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
    local cw = width(ch)
    if used + cw > w then break end
    out[#out + 1], used = ch, used + cw
  end
  return table.concat(out) .. "…"
end
local function clean(s) return ((type(s) == "string" and s or ""):gsub("\t", "    "):gsub("%c", " ")) end
local function hm(s)
  return s < 60 and s .. "s" or s < 3600 and math.floor(s / 60) .. "m" or s < 172800 and ("%dh%02d"):format(math.floor(s / 3600), math.floor(s % 3600 / 60)) or math.floor(s / 86400) .. "d"
end
local function seconds(s)                            -- Slurm's 1-02:03:04
  local d, rest = (s or ""):match("^(%d+)%-(.*)$")
  local t = 0
  for n in (rest or s or ""):gmatch("%d+") do t = t * 60 + tonumber(n) end
  return t + (tonumber(d) or 0) * 86400
end
local function gb(s)
  local n, u = (s or ""):match("^([%d%.]+)([KMGT]?)")
  return n and tonumber(n) * ({ K = 1 / 1048576, M = 1 / 1024, G = 1, T = 1024 })[u ~= "" and u or "M"] or 0
end
local function gtext(g) return g >= 10 and ("%.0fG"):format(g) or ("%.1fG"):format(g) end

-- A line of terminal output as { text, style } parts, with its colors.
local BASE = { "#3a3a3a", "#ff5f5f", "#87d787", "#ffaf00", "#5fafff", "#d787d7", "#5fd7d7", "#d0d0d0", "#767676", "#ff8787", "#afffaf", "#ffd75f", "#87d7ff", "#ffafff", "#87ffff", "#ffffff" }
local function color256(n)
  if n < 16 then return BASE[n + 1] end
  if n > 231 then local v = 8 + (n - 232) * 10; return ("#%02x%02x%02x"):format(v, v, v) end
  n = n - 16
  local function c(v) return v == 0 and 0 or 55 + v * 40 end
  return ("#%02x%02x%02x"):format(c(math.floor(n / 36)), c(math.floor(n / 6) % 6), c(n % 6))
end
local ansi_styles, ansi_count = {}, 0
local function ansi_style(a)
  local k = (a.fg or "") .. "/" .. (a.bg or "") .. (a.bold and "b" or "") .. (a.dim and "d" or "") .. (a.rev and "r" or "")
  if not ansi_styles[k] then
    if ansi_count > 500 then ansi_styles, ansi_count = {}, 0 end
    ansi_styles[k], ansi_count = style{ fg = a.fg, bg = a.bg, bold = a.bold, dim = a.dim, reverse = a.rev }, ansi_count + 1
  end
  return ansi_styles[k]
end
local function sgr(a, codes)
  local n = {}
  for v in (codes:gsub(":", ";") .. ";"):gmatch("(%d*);") do n[#n + 1] = tonumber(v) or 0 end
  local i = 1
  while i <= #n do
    local v = n[i]
    if v == 0 then a.fg, a.bg, a.bold, a.dim, a.rev = nil, nil, nil, nil, nil
    elseif v == 1 then a.bold = true elseif v == 2 then a.dim = true elseif v == 7 then a.rev = true
    elseif v == 22 then a.bold, a.dim = nil, nil elseif v == 27 then a.rev = nil
    elseif v >= 30 and v <= 37 then a.fg = BASE[v - 29] elseif v == 39 then a.fg = nil
    elseif v >= 40 and v <= 47 then a.bg = BASE[v - 39] elseif v == 49 then a.bg = nil
    elseif v >= 90 and v <= 97 then a.fg = BASE[v - 81] elseif v >= 100 and v <= 107 then a.bg = BASE[v - 91]
    elseif v == 38 or v == 48 then
      local c
      if n[i + 1] == 5 then c = color256(math.min(n[i + 2] or 0, 255)); i = i + 2
      elseif n[i + 1] == 2 then c = ("#%02x%02x%02x"):format(math.min(n[i + 2] or 0, 255), math.min(n[i + 3] or 0, 255), math.min(n[i + 4] or 0, 255)); i = i + 4 end
      if v == 38 then a.fg = c else a.bg = c end
    elseif v == 58 then i = i + (n[i + 1] == 5 and 2 or 4) end
    i = i + 1
  end
end
local function ansi(line, a)                         -- a carries the colors on from one line to the next
  line = line:gsub("\r+$", ""):gsub("^.*\r", ""):gsub("\27%][^\7\27]*\27\\", ""):gsub("\27%][^\7\27]*\7", ""):gsub("\t", "    ")
  local parts, at = {}, 1
  local function add(s)
    s = s:gsub("\27[%(%)].", ""):gsub("\27%[[%d;:?<>=]*[ -/]*[@-~]", ""):gsub("%c", "")
    if s ~= "" then parts[#parts + 1] = { s, ansi_style(a) } end
  end
  while true do
    local s, e, codes = line:find("\27%[([%d;:]*)m", at)
    if not s then add(line:sub(at)); break end
    add(line:sub(at, s - 1)); sgr(a, codes); at = e + 1
  end
  return parts
end
-- Rex writes cells a program skipped over as "cursor right", not as spaces.
local function gaps(text) return (text:gsub("\27%[(%d*)C", function(n) return (" "):rep(math.min(math.max(tonumber(n) or 1, 1), 500)) end)) end
local function ansi_lines(text)
  local out, a = {}, {}
  text = gaps(text)
  for l in (text:gsub("%s+$", "") .. "\n"):gmatch("([^\n]*)\n") do out[#out + 1] = ansi(l, a) end
  return out
end

-- Print a line (a string, or parts) cut to the width of f.
local function put(f, x, y, line, w)
  w = w or f.width - x + 1
  if type(line) == "string" then f:print(x, y, S.plain(fit(line, w))); return end
  for _, p in ipairs(line) do
    if w <= 0 then return end
    local t = fit(p[1], w)
    f:print(x, y, (p[2] or S.plain)(t))
    local n = width(t)
    x, w = x + n, w - n
  end
end

-- ------------------------------------------------------------------ data
-- C.run, but done is called from drain and not from inside C.collect: done may start commands and wait for Rex, and
-- C.collect is walking through its table of commands then.
local function start(self, name, argv, done, limit)
  return C.run(self, name, argv, function(out, err) self.results[#self.results + 1] = { done, out, err } end, limit)
end
local function drain(self)
  while self.results[1] do
    local r = table.remove(self.results, 1)
    r[1](r[2], r[3])
    self:redraw()
  end
end

local function project_of(dir)
  for _, p in ipairs(PROJECTS) do
    for _, root in ipairs(p.paths or {}) do if dir == root or dir:sub(1, #root + 1) == root .. "/" then return p.name end end
  end
end
local function project_named(folder)                 -- corral ls gives only the folder's name
  for _, p in ipairs(PROJECTS) do for _, root in ipairs(p.paths or {}) do if root:match("[^/]*$") == folder then return p.name end end end
end
local function project_session(label) for _, p in ipairs(PROJECTS) do if p.session == label then return p.name end end end

-- Slurm can stop answering for hours. Then only the short squeue below is tried, less and less often, and all else that
-- needs Slurm waits for it: a crowd of commands that hang helps nobody. self.slurm: true, false, or nil before the first answer.
local OUT = {}                                         -- for the time that Slurm is silent
OUT.node = (C.slurp("/proc/sys/kernel/hostname") or "this node"):match("^[^%s.]+") or "this node"
OUT.logins = { "ahl01", "ahl02", "ahl03", "ahl04" }      -- L asks the first of these that answers
OUT.format = "%i\t%A\t%T\t%M\t%L\t%C\t%m\t%r\t%N\t%P\t%k\t%Z\t%j"
OUT.silent = "Slurm is not responding on node " .. OUT.node
function OUT.next_try(self)
  if (self.jobs_running or {}).jobs then return "trying again now" end
  local left = math.max(self.out.next - os.time(), 1)
  return "next try in " .. (left >= 60 and math.ceil(left / 60) .. "m" or left .. "s") .. "; r tries now"
end
-- The lines under Slurm jobs while it is silent: what is wrong, why, and what helps.
function OUT.lines(self)
  local o, d = self.out, self.out.why
  return { { "not responding on node " .. OUT.node .. " since " .. os.date("%H:%M", o.since), S.warn }, { d and d.what or "looking for the cause..." },
    d and d.todo and { d.todo } or nil, { OUT.next_try(self), S.dim },
    (self.jobs_running or {}).login and { "asking a login node...", S.key }
      or o.login and { ("below: from login node %s at %s; L asks again"):format(o.login, os.date("%H:%M", o.login_at)), S.key }
      or { "L asks a login node, once", S.key } }
end
function OUT.said(self, err)
  if err then
    local o = self.out or { since = os.time(), wait = 15 }
    if not o.asked then o.wait = math.min(o.wait * 2, 300) end      -- a try you asked for does not make the wait longer
    o.next, o.asked = os.time() + o.wait, nil
    self.slurm, self.out = false, o
    if not err:find("did not answer within", 1, true) then o.why = { what = clean(err) }; return end      -- it says so itself
    start(self, "slurm check", { "/usr/bin/python3", "-I", C.HOME .. "/.config/rex/ide/slurm-check.py" }, function(text, e)
      local ok, d = pcall(rex.json.decode, text or "")
      o.why = ok and type(d) == "table" and type(d.what) == "string" and { what = clean(d.what), todo = type(d.todo) == "string" and clean(d.todo) or nil }
        or o.why or { what = "the cause could not be found" .. (e and ": " .. clean(e) or "") }
    end)
  elseif not self.slurm then
    local back = self.out ~= nil
    self.slurm, self.out = true, nil
    self.load_slurm(self, back)
  end
end
function OUT.jobs(out)
  local jobs = {}
  for line in out:gmatch("[^\n]+") do
    local f = {}
    for v in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = v end
    if #f >= 13 then
      jobs[#jobs + 1] = { id = f[1], raw = f[2], state = f[3], used = f[4], left = f[5], cpus = tonumber(f[6]) or 0, mem = f[7], why = f[8],
        node = f[9], part = f[10], comment = f[11], dir = f[12], name = table.concat(f, " ", 13) }
    end
  end
  return jobs
end
local function load_jobs(self, force)
  if self.out and os.time() < self.out.next then
    if not force then return end
    self.out.asked = true
  end
  start(self, "jobs", { "squeue", "--me", "--all", "-h", "-o", OUT.format }, function(out, err)
    self.errs.jobs = err
    if not out then return OUT.said(self, err) end
    self.jobs, self.jobs_at = OUT.jobs(out), os.time()
    OUT.said(self)
  end)
end

local function load_mem(self)
  if not self.slurm then return end
  local ids = {}
  for _, j in ipairs(self.jobs or {}) do if j.state == "RUNNING" then ids[#ids + 1] = j.id end end
  if #ids == 0 then return end
  start(self, "mem", { "sstat", "-a", "-n", "-P", "--format=JobID,MaxRSS", "-j", table.concat(ids, ",") }, function(out)
    if not out then return end
    local mem = {}
    for id, rss in out:gmatch("([^%.|\n]+)[^|\n]*|([^\n]*)") do mem[id] = math.max(mem[id] or 0, gb(rss)) end
    self.peak = mem
  end)
end

local COLS = { "BACKEND", "PROJECT", "SESSION", "STATE", "JOB/WHERE", "LEFT", "ELAPSED", "CPUS", "MEM" }
function OUT.cages(out)                                -- the table of corral ls, or nil when it looks different
  local rows, at = {}, nil
  for line in out:gmatch("[^\n]+") do
    if not at then
      at = {}
      for i, c in ipairs(COLS) do at[i] = line:find(c, 1, true) end
      if #at ~= #COLS then return nil end
    elseif not line:match("^%.%.%.") then
      local r = {}
      for i, c in ipairs(COLS) do r[c] = line:sub(at[i], (at[i + 1] or #line + 2) - 1):gsub("^%s+", ""):gsub("%s+$", "") end
      r.job = r["JOB/WHERE"]:match("^(%d+)@") or r["JOB/WHERE"]:match("^%d+$")
      r.live = r.STATE ~= "ENDED" and r.STATE ~= "exited" and r.STATE ~= "stale"
      rows[#rows + 1] = r
    end
  end
  return rows
end
local function load_cages(self)                       -- corral asks Slurm as well
  if not self.slurm then return end
  start(self, "cages", { CORRAL, "ls", "--all", "--plain" }, function(out, err)
    self.errs.cages = err
    if not out then return end
    local rows = OUT.cages(out)
    if rows then self.cages = rows else self.errs.cages = "corral ls: unknown table format" end
  end)
end
-- Jobs and corral sessions once through a login node, for when Slurm is silent here. Only the L key does this.
function OUT.ask_login(self, quiet)                    -- quiet: says nothing, so that it never covers another message
  local say = function(m) if not quiet then self.msg = m end end
  if self.slurm then self.msg = "Slurm answers on this node; r refreshes"; return end
  if (self.jobs_running or {}).login then say("a login node is being asked already"); return end
  local argv = { "sh", C.HOME .. "/.config/rex/ide/login.sh", OUT.format, CORRAL }
  for _, n in ipairs(OUT.logins) do argv[#argv + 1] = n end
  say("asking a login node...")
  start(self, "login", argv, function(out, err)
    local o = self.out
    if not o then return end                         -- Slurm answers here again, so that is newer
    local node, jobs, cages, rc = (out or ""):match("^@([^\n]+)\n(.-)@corral\n(.*)@rc (%d+)")
    if not node then say("no answer: " .. (err and clean(err):gsub("^sh: ", "") or "unreadable")); return end
    self.jobs, self.jobs_at, o.login, o.login_at = OUT.jobs(jobs), os.time(), node, os.time()
    cages = rc == "0" and OUT.cages(cages) or nil
    o.cages = cages ~= nil
    if cages then self.cages = cages end
    say("from login node " .. node .. (cages and "" or "; it could not list the corral sessions"))
  end, 90)
end

function OUT.tools(self, keys, short)                         -- C and a, for the line with the keys; a click presses them as well
  local done = false
  for _, it in ipairs(self.items) do done = done or it.over ~= nil end
  local function add(k, what) keys[#keys + 1] = { k, what, function() OUT.show(self, k) end } end
  if done or self.state.hide_done then add("C", (self.state.hide_done and not self.old and "show " or "hide ") .. (short and "done" or "finished")) end
  add("a", self.old and ((self.jobs_running or {})["scan week"] and not self.week and "looking..." or "hide older") or "show older")
end
OUT.CANCEL = require("ide.cancel")
-- An agent's own window, over the dashboard while you answer it: a second view of its pane (ide/view), which stays where it is.
-- Every key goes to the agent but ctrl+q, which closes the window, with the shells you opened beside it (a pane that still
-- runs something stays); so does o again.
OUT.VIEW = C.which("rex-view")
function OUT.viewed(self, id)                          -- the pane that shows this agent, or any agent without id
  local v = self.state.view
  if not v or id and v.id ~= id then return end
  local sid = C.attach(self)
  local l = sid and rex.call("session.list_blocks", { session_id = sid })
  for _, b in ipairs(l and l.blocks or {}) do if b.block_id == v.block then return v.block, sid end end
end
function OUT.look(self, it)
  local a = it.agent
  local open, at = OUT.viewed(self)
  local same = open and self.state.view.id == a.id
  if open then
    rex.call("com.superlogical.terminal.write", { session_id = at, block_id = open, args = { data = "\17" } })      -- ctrl+q
    for _ = 1, 10 do rex.sleep(0.1); if not OUT.viewed(self) then break end end
    if OUT.viewed(self) then rex.call("block.close", { session_id = at, block_id = open }) end
    self.state.view = nil
  end
  if same then return end
  local sid, err = C.attach(self)
  if not sid then self.msg = "could not open its window here: " .. tostring(err); return end
  local ok
  ok, err = rex.call("session.new_layer", { session_id = sid, bounds = { 0.04, 0.04, 0.92, 0.92 }, focus = true,
    layout = { block = { flavor = "com.superlogical.terminal.shell", label = it.name .. "  ·  ctrl+q closes",
      options = { shell = "none", command = { "sh", "-c", OUT.HOLD, "sh", OUT.VIEW, a.session_id, a.id, sid }, env = { PATH = C.PATH, COLORTERM = "truecolor" } } } } })
  if not ok then self.msg = "could not open its window here: " .. tostring(err); return end
  C.hand_over(sid, ok)
  self.state.view = { id = a.id, block = ok.block_ids[1] }
end
function OUT.fresh(self)                               -- after a job was ended
  if self.out then return OUT.ask_login(self, true) end
  load_jobs(self, true); load_cages(self)
end
-- Whether x can end what the cursor is on.
function OUT.can_end(it) return it and it.job and it.job ~= HOST_JOB and (it.slurm or it.cage and it.cage.live) end

-- What Claude Code itself wrote down about each agent: its last message, whether that ends on a question, your last prompt,
-- and its recap. By pane; agents.py finds and reads the transcripts, from where it stopped the last time.
local function know_of(self, a)                       -- only what belongs to the program that runs in that pane now
  local k = a.app == "claude-code" and self.know[a.id]
  return k and k.pid == a.pid and k or nil
end
local function load_know(self)
  local rows, asked = {}, {}
  for _, a in ipairs(self.agents or {}) do
    if a.app == "claude-code" and tonumber(a.pid) then
      local k = know_of(self, a)
      k = k and k.path and k or nil
      rows[#rows + 1] = rex.json.encode{ block = a.id, pid = ("%d"):format(a.pid), title = clean(a.name), path = k and k.path, size = k and k.size } .. "\n"
      asked[a.id] = { pid = a.pid, at = os.time(), had = k }
    end
  end
  if #rows == 0 then self.know, self.errs.know = {}, nil; return end
  if (self.jobs_running or {}).know then return end
  local file = ("/tmp/rex-cluster-%s/know-%s"):format(C.USER, self.id:match("[^:]*$"))      -- not as arguments: anyone here can read those
  local f = io.open(file, "w")
  if not f then return end
  f:write(table.concat(rows)); f:close()
  start(self, "know", { "nice", "/usr/bin/python3", "-I", C.HOME .. "/.config/rex/ide/agents.py", file }, function(out, err)
    self.errs.know = err
    if not out then return end
    local now, is = {}, {}
    for _, a in ipairs(self.agents or {}) do is[a.id] = a.pid; now[a.id] = know_of(self, a) end      -- forgets those that are gone
    for line in out:gmatch("[^\n]+") do
      local ok, d = pcall(rex.json.decode, line)
      local q = ok and type(d) == "table" and asked[d.block]
      if q and is[d.block] == q.pid then             -- another program may run in that pane by now
        local k = {}
        if d.path and not d.first then for x, v in pairs(q.had or {}) do k[x] = v end end
        for x, v in pairs(d) do k[x] = v end
        k.pid, k.at, k.lines = q.pid, q.at, nil
        now[d.block] = k
      end
    end
    self.know = now
  end, 60)
end
local function load_agents(self)
  C.agents(self, function(agents, err)
    self.errs.agents = err
    if not agents then return end
    self.agents = agents
    local mark = {}
    for _, a in ipairs(agents) do mark[#mark + 1] = a.id .. a.what .. a.since end
    mark = table.concat(mark, " ")
    if mark ~= self.agents_mark then self.agents_mark = mark; load_know(self) end      -- one started, stopped or went on
  end)
end
-- Panes with a shell inside a corral session, by the session's job: each runs srun --jobid JOB on its own terminal,
-- or ssh to a login node.
local PANES = [[env REX_AUTOSTART=0 rex do "$1" || exit; echo; ps -u "$(id -u)" -o pid=,tty=,args= ]]
local function load_panes(self)
  start(self, "panes", { "sh", "-c", PANES, "sh", C.HOME .. "/.config/rex/ide/panes.lua" }, function(out, err)
    self.errs.panes = err
    if not out then return end
    local tty, job, panes, places = {}, {}, {}, {}
    for line in out:gmatch("[^\n]+") do
      local pid, t, args = line:match("^%s*(%d+)%s+(%S+)%s+(.*)$")
      if pid then
        tty[pid] = t
        local j = t ~= "?" and RE.job_of(args) or nil
        if j then job[t] = j end
      end
    end
    for line in out:gmatch("[^\n]+") do
      local ok, b = false, nil
      if line:sub(1, 1) == "{" then ok, b = pcall(rex.json.decode, line) end
      if ok and b.tab_n then places[b.id] = b end
      local j = ok and b.pid and job[tty[("%d"):format(b.pid)] or ""]
      if j then panes[j] = panes[j] or {}; table.insert(panes[j], b) end
    end
    self.panes, self.places = panes, places
    RE.remember(self, know_of)
  end)
end
-- What an agent is called: your Rex session and tab, not the title it gives itself, which says what it does at the moment but
-- not for which project. Returns the name in the list, below its session, and the full one. Sets where it goes in the list.
local function name_agents(self)
  local tabs, res = {}, {}
  for _, a in ipairs(self.agents or {}) do
    local p = self.places and self.places[a.id]
    if p then tabs[p.window_id] = tabs[p.window_id] or {}; table.insert(tabs[p.window_id], p) end
  end
  for _, a in ipairs(self.agents or {}) do
    local p, session = self.places and self.places[a.id], clean(a.where)
    if not p then res[a.id] = { short = clean(a.name), full = session .. " › " .. clean(a.name), at = { 1e9, 0, 0, 0 } }      -- just started
    else
      local tab, all, place = clean(p.tab), tabs[p.window_id], ""
      if #all == 2 and p.x and all[1].x and all[2].x then
        local o = all[1] == p and all[2] or all[1]
        place = p.x < o.x and ", left" or p.x > o.x and ", right" or p.y < o.y and ", top" or ", bottom"
      elseif #all > 1 then
        table.sort(all, function(c, d) return c.id < d.id end)
        for i, o in ipairs(all) do if o == p then place = ", " .. i end end
      end
      local short = (tab ~= "" and tab or "tab " .. ("%d"):format(p.tab_n)) .. place
      res[a.id] = { short = short, full = tab == session and short or session .. " › " .. short, hint = tab == "" and clean(a.name) or nil, at = { p.session_n, p.tab_n, p.y or 0, p.x or 0 } }
    end
  end
  return res
end
local function load_held(self) return self.slurm and approve.load(self, function() self.errs.held = self.held_err end) end
local function load_scan(self, kind, force)
  if kind ~= "prs" and not self.slurm then return end
  local list = {}
  for _, p in ipairs(PROJECTS) do list[#list + 1] = { name = p.name, paths = p.paths, skip = p.skip and #p.skip > 0 and p.skip or nil } end
  if #list == 0 then return end
  start(self, "scan " .. kind, { "nice", "/usr/bin/python3", "-I", SCAN, kind .. (force and "!" or ""), rex.json.encode(list) }, function(out, err)
    local ok, d = pcall(rex.json.decode, out or "")
    ok = ok and type(d) == "table" and d.projects
    local into = kind == "jobs" and "ended" or kind      -- week: only while a shows older jobs
    self.errs[into] = not ok and (err or "unreadable answer") or nil
    if ok then self[into] = d.projects end
    if ok and kind == "prs" then self.load_alerts(self, force) end
  end, 60)
end
-- What stands in the way of the open pull requests, from prs.py: { at, prs = { ["owner/name#number"] = ... } }. The last
-- answer stays when GitHub does not reply; the details then say how old it is.
local function load_alerts(self, force)
  local argv = { "nice", "/usr/bin/python3", "-I", C.HOME .. "/.config/rex/ide/prs.py", force and "!" or nil }
  for _, p in pairs(self.prs or {}) do for _, x in ipairs(p.open or {}) do argv[#argv + 1] = x.repo .. "#" .. x.number end end
  start(self, "alerts", argv, function(out, err)
    local ok, d = pcall(rex.json.decode, out or "")
    ok = ok and type(d) == "table" and type(d.prs) == "table"
    self.errs.alerts = not ok and (err or "unreadable answer") or nil
    if ok then self.alerts = d end
  end, 40)
end
-- In words, most urgent first; nil when nothing is in the way.
local function in_the_way(a)
  if not a then return nil end
  local w = {}
  if a.conflict then w[#w + 1] = "conflicts" end
  if #a.failed > 0 then w[#w + 1] = #a.failed .. (#a.failed == 1 and " check failed" or " checks failed") end
  if #a.threads > 0 then w[#w + 1] = #a.threads .. (#a.threads == 1 and " open thread" or " open threads") end
  return #w > 0 and table.concat(w, ", ") or nil
end
-- Your place in the queue: { jobs, proj = where a new job would land, share, usage, rank, users, weights }, from queue.py.
local function load_prio(self)
  if not self.slurm then return end
  start(self, "prio", { "/usr/bin/python3", "-I", C.HOME .. "/.config/rex/ide/queue.py", C.USER }, function(out, err)
    local ok, d = pcall(rex.json.decode, out or "")
    ok = ok and type(d) == "table" and type(d.jobs) == "table" and type(d.proj) == "table"
    self.errs.priority = not ok and (err or "unreadable answer") or nil
    if not ok then return end
    d.at, d.by_id = os.time(), {}
    for _, j in ipairs(d.jobs) do d.by_id[j.id] = d.by_id[j.id] or j end      -- of several partitions, the best place
    self.prio = d
  end, 50)                                           -- the machine can be busy; the last answer stays meanwhile
end
-- Running jobs that do nothing any more, from job.py: job -> { since, wrote = when its log was last written to }.
local function load_stalled(self)
  if not self.slurm then return end
  start(self, "stalled", { "nice", "/usr/bin/python3", "-I", C.HOME .. "/.config/rex/ide/job.py", "stalled", HOST_JOB or "" }, function(out, err)
    local ok, d = pcall(rex.json.decode, out or "")
    ok = ok and type(d) == "table"
    self.stall_miss = ok and 0 or (self.stall_miss or 0) + 1      -- the machine can be busy: once is nothing
    self.errs["stalled jobs"] = self.stall_miss > 2 and (err or "unreadable answer") or nil
    self.stalled = ok and d or self.stall_miss <= 2 and self.stalled or {}
  end, 90)
end
-- 1 = no recent use, 0.5 = using exactly your share, 0 = heavy use; a place in the queue on the same scale
local function share_color(v) return v >= 0.3 and "good" or v >= 0.05 and "warn" or "bad" end
local function rank_part(q)
  if q.n == 0 then return { "empty queue", S.good } end
  return { ("#%d of %d"):format(q.rank, q.n), S[share_color(1 - (q.rank - 1) / q.n)] }
end
local function start_text(s)
  local y, mo, d, h, mi, se = (s or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
  if not y then return nil end
  local t = os.time{ year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(h), min = tonumber(mi), sec = tonumber(se) }
  return t > os.time() and "in " .. hm(t - os.time()) or "now"
end

local function load_slurm(self, back, force)          -- back: after a time without answers
  load_prio(self); load_cages(self); load_held(self); RE.load(self, start, CORRAL); load_scan(self, "jobs", force)
  if not back then return end
  load_mem(self); load_stalled(self)
  for _, s in pairs(self.cache) do if s.err then s.at = nil end end      -- the open details try again at once
end
local function load_all(self, force)
  self.load_alerts, self.load_slurm, self.ask_login = load_alerts, load_slurm, OUT.ask_login
  load_jobs(self, true); load_slurm(self, false, force); load_agents(self); load_panes(self); load_scan(self, "prs", force)
end

-- The memory of the job that runs Rex, now, from its cgroup.
local function host_mem()
  local g = "/sys/fs/cgroup/memory" .. ((C.slurp("/proc/self/cgroup") or ""):match("memory:(/slurm/uid_%d+/job_%d+)") or "/none")
  local used = tonumber((C.slurp(g .. "/memory.stat") or ""):match("total_rss (%d+)"))
  local limit = tonumber((C.slurp(g .. "/memory.limit_in_bytes") or ""):match("%d+"))
  return used and limit and limit > 0 and used / limit or nil
end

-- ------------------------------------------------------------------ the list
local WAITS = { permission = "asks for approval", question = "asks a question", auth = "needs a login", blocked = "waits for you" }
local ALERT = { permission = "🙋", blocked = "🙋", auth = "🔑", question = "💬", held = "🙋", failed = "💥", low = "🧨", fix = "🚧", stalled = "💤" }      -- only for what wants attention; not 🔔 ⏳ ⏰: some fonts draw those themselves, small and gray
local QUIET = { permission = "!", blocked = "!", auth = "⚷", question = "?", held = "!", failed = "✗", low = "◷", fix = "↯", stalled = "⚠" }      -- the same as small symbols; e switches
local QUIET_BAR = { ["Needs you"] = "!", Slurm = "≡", Priority = "◆", Corral = "▣", Agents = "◉", ["Pull requests"] = "⋈", ["Rex job"] = "⌂" }
-- What color a small symbol has: strong ones, so that a glance finds them. Names and times keep their quiet colors.
local VIVID = { ["!"] = "#ff3b3b", ["?"] = "#ff5fff", ["⚷"] = "#ffd700", ["↯"] = "#ff5faf", ["✗"] = "#ff8700", ["◷"] = "#ffaf00", ["⚠"] = "#ffaf00", ["●"] = "#00afff", ["✓"] = "#5fff00", ["+"] = "#00ffd7", ["✎"] = "#af87ff" }
local VIVID_BAR = { ["Needs you"] = "#ff3b3b", Slurm = "#00afff", Priority = "#ffd700", Corral = "#ff8700", Agents = "#5fff00", ["Pull requests"] = "#ff5fff", ["Rex job"] = "#00ffd7" }
local SOON = 3600                                    -- seconds left from which a job or corral session is about to end
local STATE = { permission = "approval", question = "question", auth = "login", blocked = "waiting" }      -- in the list, in one word
local BAD = { OUT_OF_MEMORY = "out of memory", TIMEOUT = "time limit", FAILED = "failed", NODE_FAIL = "node failed", BOOT_FAIL = "node failed", PREEMPTED = "preempted", DEADLINE = "deadline" }
local KINDS = { { "job", "Slurm jobs" }, { "cage", "Corral" }, { "agent", "Agents" }, { "pr", "Pull requests" } }
local WORD = { job = "job", cage = "corral", agent = "agent", pr = "PR" }

-- The items of a section as rows, with the jobs that a corral session sent below the job that runs it. A family stands where the
-- first of its members would, so one that needs you brings the others along. folded: the keys of those shown without the jobs
-- below them; inside: gets the key of the fold for every job left out.
local function as_tree(items, folded, inside)
  local by_id, up, kids, rows, done = {}, {}, {}, {}, {}
  for _, it in ipairs(items) do if it.kind == "job" and it.job then by_id[it.job] = it end end
  for _, it in ipairs(items) do
    local p = it.kind == "job" and it.by and by_id[it.by]
    local x = p
    while x and x ~= it do x = up[x] end               -- never in a circle
    if p and not x then up[it] = p; kids[p] = kids[p] or {}; table.insert(kids[p], it) end
  end
  local function put_in(it, lead, branch)
    done[it] = true
    local r, below = { it = it, tree = branch and lead .. branch or nil }, kids[it] or {}
    rows[#rows + 1] = r
    if #below > 0 then r.key = it.key end
    if r.key and folded[it.key] then
      r.n, r.wants = 0, 0
      local function leave_out(p)
        for _, k in ipairs(kids[p] or {}) do
          done[k], inside[k.key] = true, it.key
          r.n, r.wants = r.n + 1, r.wants + ((k.need or k.failed or k.stalled) and 1 or 0)
          leave_out(k)
        end
      end
      return leave_out(it)
    end
    for i, k in ipairs(below) do put_in(k, branch and lead .. (branch == "└─ " and "   " or "│  ") or "", i == #below and "└─ " or "├─ ") end
  end
  for _, it in ipairs(items) do
    while up[it] do it = up[it] end
    if not done[it] then put_in(it, "") end
  end
  return rows
end

-- Everything as items: { kind, key, icon, st, name, right, project, need = why it needs you, rank, and its own data }
local function current(self) local r = self.rows[self.cur]; return r and r.it end

-- After anything that may have moved the selection: the tab of a job (never open the next one on its log), the scroll
-- position, the numbered links and an open menu belong to the item they were made for.
local function settle(self)
  local it = current(self)
  local key = it and it.key
  if key ~= self.settled then
    if self.settled then self.scroll = 0 end
    self.settled, self.tabs.job, self.links = key, nil, {}
  end
  if self.choice and self.choice.key ~= key then self.choice, self.msg = nil, "that one is gone from the list" end
end

-- What a heading counts: for jobs, live and finished apart.
local function count_text(g)
  if g.id ~= "job" then return tostring(#g.items) end
  local n = { 0, 0, 0 }
  for _, it in ipairs(g.items) do
    local i = it.over and 3 or it.slurm.state == "PENDING" and 2 or 1
    n[i] = n[i] + 1
  end
  local out = {}
  for i, word in ipairs{ "running", "queued", "finished" } do if n[i] > 0 then out[#out + 1] = n[i] .. " " .. word end end
  if g.hidden then out[#out + 1] = g.hidden .. " hidden" end
  return #out > 0 and table.concat(out, " · ") or "0"
end

-- Finished jobs you cleared from the list, shared by all dashboards: project and name -> { end of its newest run then, when }.
-- A newer run brings the line back. Slurm and the other blocks know nothing of this.
local CLEARED = C.HOME .. "/.local/state/rex-cluster/dashboard-cleared.json"
local cleared
local function clear_list()
  if not cleared then
    local ok, t = pcall(rex.json.decode, C.slurp(CLEARED) or "{}")
    cleared = {}
    for k, v in pairs(ok and type(t) == "table" and t or {}) do
      if type(v) == "table" and tonumber(v[1]) and tonumber(v[2]) and os.time() - v[2] < 9 * 86400 then cleared[k] = v end      -- jobs are listed for a week at most
    end
  end
  return cleared
end
local function set_cleared(key, value)
  clear_list()[key] = value
  local f = io.open(CLEARED .. ".new", "w")
  local ok = f and f:write(next(cleared) and rex.json.encode(cleared) or "{}")
  if f then ok = f:close() and ok end
  return ok and os.rename(CLEARED .. ".new", CLEARED)
end

-- When a job stalled, unless you cleared that; one that went on and stalled again shows again.
local function stalled_since(self, raw, cleared_too)
  local x = self.stalled and self.stalled[raw]
  local c = x and clear_list()["stalled " .. raw]
  return x and (cleared_too or not c or x.since > c[1]) and x or nil
end

-- The question on which an agent stopped, if nobody answered it yet and you did not clear it. Rex only knows that it is done.
local STALE = 2 * 86400
local function asks(self, a, cleared_too)
  local k = know_of(self, a)
  if not k or not k.question or a.what ~= "done" and a.what ~= "idle" or a.since > k.at or a.tasks > 0 then return nil end
  local c = clear_list()["ask " .. a.id]
  if os.time() - k.said_at > STALE or c and c[3] == k.said_id and not cleared_too then return nil end
  return clean(k.question)
end

-- Agents hang below their Rex session and corral sessions below their project, as jobs do below the one that sent them. One
-- alone takes a single line. A folded family is one line too: it looks like its most urgent member, and that is the one the
-- keys and the details are about, unless you were on another of them.
local FOLD = {}                                        -- lists that fold: see FOLD.set
-- The family the cursor is in: its own when it has one, or else the one around it. Returns its key, whether it is open, and the
-- item the cursor goes to when it folds.
function FOLD.at(self)
  local r = self.rows[self.cur]
  if not r or not r.it then return nil end
  if r.key then return r.key, not r.n end
  if not r.tree then return nil end
  for j = self.cur - 1, 1, -1 do
    local q = self.rows[j]
    if q.head then return nil end
    if q.key and (q.sub or r.it.by and q.it and q.it.job == r.it.by) then return q.key, true, q.it end
  end
end
function FOLD.hint(self, keys)                         -- for the line with the keys
  local key, open = FOLD.at(self)
  if key and self.filter == "" then table.insert(keys, 2, { "space", open and "fold" or "unfold" }) end
end
function FOLD.families(self, rows, folded)
  local function name_of(it) return it.agent and it.session or it.cage and it.cage.PROJECT end
  local fams, order, out = {}, {}, {}
  for _, r in ipairs(rows) do
    local name = not self.by_project and name_of(r.it)
    local f = name and fams[name]
    if not f then f = { name = name, rows = {} }; order[#order + 1] = f; if name then fams[name] = f end end
    table.insert(f.rows, r)
  end
  for _, f in ipairs(order) do
    local first = f.rows[1].it
    local key = f.name and first.kind .. "s of " .. f.name
    if #f.rows < 2 then out[#out + 1] = f.rows[1]
    elseif folded[key] then
      local top, on_it, waits, busy = first, nil, 0, 0
      for _, r in ipairs(f.rows) do
        if (r.it.need and 0 or 1) * 10 + r.it.rank < (top.need and 0 or 1) * 10 + top.rank then top = r.it end
        if r.it.key == self.sel then on_it = r.it end
        waits, busy = waits + (r.it.need and 1 or 0), busy + (r.it.what == "working" and 1 or 0)
      end
      for _, r in ipairs(f.rows) do if r.it ~= (on_it or top) then self.inside[r.it.key] = key end end
      out[#out + 1] = { it = on_it or top, like = top, key = key, n = #f.rows, name = f.name,
        says = first.agent and (waits > 0 and waits .. " waiting" or busy > 0 and busy .. " working" or "") or "" }
    else
      out[#out + 1] = { sub = f.name, key = key }
      for i, r in ipairs(f.rows) do r.short, r.tree = true, i < #f.rows and "├─ " or "└─ "; out[#out + 1] = r end
    end
  end
  return out
end

local function rebuild(self)
  local items, by_job, cage_of = {}, {}, {}         -- by_job: Slurm jobs; cage_of: the corral session a job runs
  local function add(it) items[#items + 1] = it; return it end

  local held = {}
  for _, h in ipairs(self.held or {}) do held[h.job] = h end
  for _, r in ipairs(RE.rows(self, clear_list())) do
    if r.live or r.lately or self.old then
      local run = r.STATE == "RUNNING"
      local it = add{ kind = "cage", key = "cage " .. (r.job or r.PROJECT .. r.SESSION), icon = r.live and U.job_icon(r.STATE) or I.idle, st = run and S.busy or S.dim,
        name = (r.SESSION ~= "-" and r.PROJECT .. " · " .. r.SESSION or r.PROJECT), short = r.SESSION ~= "-" and r.SESSION or "main", right = r.live and hm(seconds(r.LEFT)) .. " left" or r.rec and RE.right(self, r) or "ended", at = r.ended, project = project_named(r.PROJECT),
        rank = r.live and 2 or r.lately and 3 or 5, cage = r, job = r.job }
      if r.job then cage_of[r.job] = it end
    end
  end
  for _, j in ipairs(self.jobs or {}) do
    do
      local cage = cage_of[j.id]                     -- the runner and the container it runs are two items, tied together
      if cage then
        cage.slurm, cage.project = j, cage.project or project_of(j.dir)
        if j.state == "RUNNING" then cage.right = hm(seconds(j.left)) .. " left" end
      end
      local lost = j.id == HOST_JOB and (j.state == "PENDING" or j.node ~= "" and j.node ~= OUT.node and j.state == "RUNNING") or nil      -- we run, but not for Slurm
      local h, run = j.state == "PENDING" and (held[j.id] or held[j.raw]) or nil, j.state == "RUNNING"
      local by = (j.comment or ""):match("^corral:(%d+)") or h and h.by
      local q = j.state == "PENDING" and self.prio and self.prio.by_id[j.raw]
      by_job[j.id] = add{ kind = "job", key = "job " .. j.id, icon = h and I.hold or U.job_icon(j.state, j.why), st = (h or lost) and S.danger or run and S.busy or S.dim, name = lost and "Rex's job, given up by Slurm" or j.id == HOST_JOB and "Rex runs here" or j.name,
        right = run and hm(seconds(j.left)) .. " left" or q and ("queued #%d/%d"):format(q.rank, q.n) or j.state:lower(), queue = q or nil, rank = (h or lost) and 0 or run and 2 or 3, project = project_of(j.dir) or cage and cage.project, by = by, runs = cage, held = h, slurm = j, job = j.id, sid = j.raw,
        stalled = run and not cage and stalled_since(self, j.raw) or nil, need = h and "job " .. j.name .. " waits for your approval" or lost and "Slurm gave up the job Rex runs in (" .. j.state:lower() .. "): save your work, Rex and its agents can end at any time" or nil,
        need_at = h and h.since or lost and 0 or nil, lost = lost }
    end
  end
  for _, it in ipairs(items) do
    local p = it
    for _ = 1, 5 do                                  -- a job sent by a job that a session sent, and so on
      if it.project or not p or not p.by then break end
      it.project = cage_of[p.by] and cage_of[p.by].project
      p = by_job[p.by]
    end
  end
  local live = {}                                      -- live runners of corral sessions, by name
  for _, it in ipairs(items) do if it.runs and it.slurm then live[it.slurm.name] = it end end
  for name, p in pairs(self.ended or {}) do
    for _, g in ipairs(p.ended or {}) do
      local n = 0
      for _, k in pairs(g.bad) do n = n + k end
      local fixed = n > 0 and g.last.state == "COMPLETED"      -- failed, but the newest run went well
      local e = n > 0 and not fixed and g.failed or g.last     -- the run this line is about
      local was_cage = (e.log or ""):match("/apptainer/.*job%-%d+%.log$")
      -- A session is started again and again under one name: its earlier runs are a note on the live one, not more jobs.
      -- Without a live one they are an ended session, listed with a like those.
      if was_cage and live[g.name] then live[g.name].earlier = g end
      local ck = name .. "\t" .. g.name
      local c = clear_list()[ck]
      local gone = c and g["end"] <= c[1]
      if not by_job[e.id] and (not (was_cage or gone) or self.old) then
        local alarm = n > 0 and not fixed and not was_cage and not gone
        local runs = g.ok + g.cancelled + n
        by_job[e.id] = add{ kind = "job", key = "job " .. e.id, icon = U.job_icon(e.state), st = n > 0 and S.warn or g.ok > 0 and S.good or S.dim,
          name = g.name .. (runs > 1 and " ×" .. runs or ""), right = (alarm and (BAD[e.state] or e.state:lower()) .. " " or "") .. C.ago(e["end"]), rank = alarm and 1 or 4, at = e["end"], project = name, failed = alarm, over = e, group = g, job = e.id, runs = cage_of[e.id], ran_cage = was_cage and true, clear = ck, cleared = gone, hide = self.state.hide_done and not alarm and not self.old }
      end
    end
  end
  -- with a: all others of the last week, dim, also those that failed: they are not news any more
  for name, p in pairs(self.old and self.week or {}) do
    local listed = {}
    for _, g in ipairs(((self.ended or {})[name] or {}).ended or {}) do listed[g.name] = true end
    for _, g in ipairs(p.ended or {}) do
      local e, n = g.last, g.ok + g.cancelled
      for _, k in pairs(g.bad) do n = n + k end
      if not listed[g.name] and not by_job[e.id] and not live[g.name] then
        by_job[e.id] = add{ kind = "job", key = "job " .. e.id, icon = U.job_icon(e.state), st = S.dim, name = g.name .. (n > 1 and " ×" .. n or ""), right = (BAD[e.state] and BAD[e.state] .. " " or "") .. C.ago(e["end"]),
          rank = 5, at = e["end"], project = name ~= "" and name or nil, over = e, group = g, job = e.id, runs = cage_of[e.id], ran_cage = (e.log or ""):match("/apptainer/.*job%-%d+%.log$") and true, cleared = true, past = true }
      end
    end
  end
  local called = name_agents(self)
  for _, a in ipairs(self.agents or {}) do
    local ask, by = asks(self, a), called[a.id]
    local what = ask and "question" or a.what
    local wait, working = WAITS[what], what == "working"
    add{ kind = "agent", key = "agent " .. a.id, what = what, ask = ask, icon = wait and (what == "question" and I.ask or a.what == "auth" and I.key or I.hold) or working and I.run or a.what == "error" and I.fail or a.what == "done" and I.ok or I.idle,
      st = ask and S.warn or wait and S.danger or working and S.busy or a.what == "error" and S.warn or a.what == "done" and S.good or S.dim, name = by.full, short = by.short, hint = by.hint, place = by.at, session = clean(a.where), right = C.ago(a.since), state = STATE[what] or what, project = project_session(a.where), agent = a, at = a.since,
      rank = ask and 0.5 or wait and 0 or a.what == "error" and 1 or working and 2 or a.what == "done" and 3 or 4, need = wait and by.full .. " " .. wait .. (ask and ": " .. ask or a.text ~= "" and ": " .. clean(a.text) or ""), need_at = wait and a.since }
  end
  for name, p in pairs(self.prs or {}) do
    for _, x in ipairs(p.open or {}) do
      local review = not x.draft and not x.mine and x.review ~= "APPROVED" and x.review ~= "CHANGES_REQUESTED"
      local bad = x.checks == "FAILURE" or x.checks == "ERROR"
      local alert = self.alerts and self.alerts.prs[x.repo .. "#" .. x.number]
      local way = in_the_way(alert)
      local alarm = way and not x.draft              -- a draft shows what is wrong, but does not ask for you
      add{ kind = "pr", key = "pr " .. x.url, alert = alert, way = way, need = alarm and "#" .. x.number .. " " .. clean(x.title) .. ": " .. way or nil, need_at = alarm and x.updated or nil,
        icon = alarm and I.fail or x.draft and I.edit or x.review == "APPROVED" and I.ok or bad and I.fail or review and I.new or I.idle,
        st = alarm and S.danger or way and S.warn or x.draft and S.dim or x.review == "APPROVED" and S.good or bad and S.bad or review and S.busy or S.dim,
        name = "#" .. x.number .. " " .. clean(x.title), right = C.ago(x.updated), rank = alarm and 0 or review and 1 or x.draft and 4 or 2, at = x.updated, project = name, pr = x, review = review }
    end
  end

  local A = not self.state.emojis and QUIET or ALERT
  for _, it in ipairs(items) do
    local j = it.slurm
    local left = (it.runs or it.kind == "cage" or j) and j and j.state == "RUNNING" and seconds(j.left) or 0
    it.soon = left > 0 and left < SOON
    it.emoji = it.held and A.held or it.need and (it.agent and A[it.what] or A.fix) or (it.failed or it.agent and it.agent.what == "error") and A.failed or it.stalled and A.stalled or it.soon and A.low or nil
    if it.stalled then it.note, it.rank = "stalled " .. hm(os.time() - it.stalled.since), 1.5 end
  end

  local order = {}
  for i, k in ipairs(KINDS) do order[k[1]] = i end
  table.sort(items, function(a, b)
    if a.kind ~= b.kind then return order[a.kind] < order[b.kind] end
    if a.place then                                  -- agents: as the sessions and tabs are in Rex, so that none jumps around
      for i = 1, 4 do if a.place[i] ~= b.place[i] then return a.place[i] < b.place[i] end end
      if a.session ~= b.session then return a.session < b.session end
      return a.key < b.key
    end
    if a.rank ~= b.rank then return a.rank < b.rank end
    if (a.at or 0) ~= (b.at or 0) then return (a.at or 0) > (b.at or 0) end
    return a.key < b.key
  end)
  self.items, self.by_key, self.by_job, self.cage_of = items, {}, by_job, cage_of
  for _, it in ipairs(items) do self.by_key[it.key] = it end

  -- the rows on screen: headings and items, by kind or by project
  local want = self.filter:lower()
  local groups, seen = {}, {}
  local function group(id, title) if not seen[id] then seen[id] = { title = title, items = {} }; groups[#groups + 1] = seen[id] end return seen[id] end
  if self.by_project then for _, p in ipairs(PROJECTS) do group(p.name, p.name) end; group("", "Other")
  else for _, k in ipairs(KINDS) do group(k[1], k[2]) end end
  for _, it in ipairs(items) do
    local text = (it.name .. " " .. (it.agent and clean(it.agent.name) .. " " or "") .. (it.project or "") .. " " .. WORD[it.kind] .. " " .. (it.job or "")):lower()
    if (not self.only or it.project == self.only) and (want == "" or text:find(want, 1, true)) then
      local g = group(self.by_project and (it.project or "") or it.kind, "Other")
      if it.hide then g.hidden = (g.hidden or 0) + 1 else g.items[#g.items + 1] = it end
    end
  end
  local ERR = { job = self.errs.jobs or self.errs.ended or self.errs.held or self.errs.priority or self.old and self.errs.week, cage = self.errs.cages or self.out and OUT.silent, agent = self.errs.agents, pr = self.errs.prs or self.errs.alerts }
  local OLD = { job = self.errs.jobs, cage = not (self.out and self.out.cages) and ERR.cage, agent = self.errs.agents, pr = self.errs.prs }      -- so an empty list says nothing
  local LOADED = { job = self.jobs, cage = self.cages, agent = self.agents, pr = self.prs }
  local folded = want == "" and self.state.folded or {}      -- a filter finds everything
  self.rows, self.inside, self.folds = {}, {}, {}
  for id, g in pairs(seen) do g.id = id end
  for _, g in ipairs(groups) do
    if not self.by_project or #g.items > 0 then
      if #self.rows > 0 then self.rows[#self.rows + 1] = {} end
      self.rows[#self.rows + 1] = { head = g.title, n = count_text(g), err = not self.by_project and ERR[g.id] or nil }
      local out = self.out and not self.by_project
      if out and g.id == "job" then
        for _, l in pairs(OUT.lines(self)) do
          for _, t in ipairs(U.wrap(l[1], math.max(20, (self.list_w or 50) - 5))) do self.rows[#self.rows + 1] = { note = t, style = l[2] or S.plain } end
        end
      end
      for _, r in ipairs(FOLD.families(self, as_tree(g.items, folded, self.inside), folded)) do
        if r.key then self.folds[#self.folds + 1] = r.key end
        self.rows[#self.rows + 1] = r
      end
      if #g.items == 0 and not (out and g.id == "job") then self.rows[#self.rows + 1] = { note = OLD[g.id] and (out and g.id == "cage" and "not known, corral needs Slurm" or "not known") or LOADED[g.id] and "none" or "loading..." } end
    end
  end
  -- stay on the same item; if it is gone, on the one now in its place
  local at
  for i, r in ipairs(self.rows) do if r.it and r.it.key == self.sel then at = i end end
  if not at then
    local from = self.touched and self.cur or 1       -- until a key is pressed: the first item, also once more arrive
    for d = 0, #self.rows do
      for _, i in ipairs{ from + d, from - d } do if not at and self.rows[i] and self.rows[i].it then at = i end end
    end
    if at and self.touched then self.sel = self.rows[at].it.key end
  end
  self.cur = at or 1
  settle(self)
end


-- The corral session an agent works in, by its pane, and the open pull request of the branch it is on.
local function container_of(self, a)
  for job, list in pairs(self.panes or {}) do for _, b in ipairs(list) do if b.id == a.id then return self.cage_of[job], job end end end
end
local function pr_of(self, it)
  local k = know_of(self, it.agent)
  local branch = k and k.branch
  if not branch or branch == "" or branch == "HEAD" or branch == "main" or branch == "master" then return end
  for _, x in ipairs(self.items) do if x.pr and x.project == it.project and x.pr.branch == branch then return x end end
end

-- What belongs with an item: first what it is directly tied to, then the rest of its project.
local function related(self, it)
  local out, have = {}, { [it.key] = true }
  local function add(x, how) if x and not have[x.key] then have[x.key] = true; out[#out + 1] = { it = x, how = how } end end
  if it.runs then add(it.runs, "runs") end
  if it.cage then add(self.by_job[it.job or ""], "runs on") end
  if it.agent then
    add(pr_of(self, it), "its PR")
    local cage, job = container_of(self, it.agent)
    add(cage, "runs in")
    if job then for _, x in ipairs(self.items) do if x.by == job then add(x, "sent from there") end end end
  end
  if it.pr then for _, x in ipairs(self.items) do if x.agent and pr_of(self, x) == it then add(x, "worked on by") end end end
  if it.by then add(self.cage_of[it.by], "sent by") end
  if it.kind == "cage" then for _, x in ipairs(self.items) do if x.by and x.by == it.job then add(x, "sent from here") end end end
  if it.project then
    for _, pass in ipairs{ true, false } do
      for _, x in ipairs(self.items) do
        if x.project == it.project and (x.kind ~= it.kind) == pass and x.rank < 4 then add(x, WORD[x.kind]) end
      end
    end
  end
  return out
end

-- ------------------------------------------------------------------ the right side
local TABS = {
  job = { { "details", "Details" }, { "script", "Script" }, { "log", "Log" }, { "queue", "Queue" } },
  cage = { { "shells", "Shells" }, { "inside", "Container" } },
  agent = { { "screen", "Screen" }, { "about", "About" } },
  pr = { { "text", "Description" }, { "files", "Files" }, { "checks", "Checks" }, { "talk", "Comments" }, { "fix", "To fix" } },
}
local HELD_TABS = { TABS.job[1], TABS.job[2], TABS.job[3], TABS.job[4], { "changed", "Changes" } }      -- since it was submitted
local function tabs_of(it) return it.held and HELD_TABS or TABS[it.kind] end
local function tab_at(self, it)                      -- a held job opens on what it would run; a pull request in trouble on what is wrong; an agent that asks on its message
  local n = self.tabs[it.kind]
  return n and tabs_of(it)[n] and n or (it.held or it.ask) and 2 or it.way and #TABS.pr or 1
end
local function tab_of(self, it) return tabs_of(it)[tab_at(self, it)][1] end
local function slot(self, it, tab)
  local k = it.key .. " " .. (it.kind == "pr" and "pr" or tab)
  self.cache[k] = self.cache[k] or {}
  return self.cache[k], k
end

local function read_tail(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local size = f:seek("end")
  f:seek("set", math.max(size - 65536, 0))
  local s = f:read("*a") or ""
  f:close()
  if size > 65536 then s = s:gsub("^[^\n]*\n", "", 1) end
  if s == "" then return { { { "(empty so far)", S.dim } } } end
  return ansi_lines(s)
end

-- A script exactly as it is: nothing in it may hide a part of it, so no colors, and what cannot be seen shows as a red ?.
local function script_lines(text)
  local out = {}
  for l in (text:gsub("\n+$", "") .. "\n"):gmatch("([^\n]*)\n") do
    l = l:gsub("\t", "    "):gsub("%c", "\1"):gsub("\226\128[\139-\143\170-\174]", "\1"):gsub("\226\129[\160-\169]", "\1")      -- also invisible and right-to-left marks
    local parts = {}
    for plain, odd in (l .. "\2"):gmatch("([^\1\2]*)([\1\2])") do
      if plain ~= "" then parts[#parts + 1] = { plain } end
      if odd == "\1" then parts[#parts + 1] = { "?", S.danger } end
    end
    out[#out + 1] = parts
  end
  return out
end
-- Long lines go on in the next row instead of ending at the edge.
local function wrap_parts(lines, w)
  local out = {}
  for _, l in ipairs(lines) do
    local row, used = {}, 0
    out[#out + 1] = row
    for _, p in ipairs(l) do
      local buf = {}
      for ch in p[1]:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        local cw = width(ch)
        if used + cw > w then
          if #buf > 0 then row[#row + 1] = { table.concat(buf), p[2] }; buf = {} end
          row, used = { { "↪ ", S.dim } }, 2
          out[#out + 1] = row
        end
        buf[#buf + 1], used = ch, used + cw
      end
      if #buf > 0 then row[#row + 1] = { table.concat(buf), p[2] } end
    end
  end
  return out
end

-- done(path) or done(nil, why): the log of a job or corral session.
local function with_log(self, it, done)
  if not it.job then return done(nil, "no job, so no log") end
  local path = self.logs[it.job] or it.over and it.over.log ~= "" and it.over.log
  if path then self.logs[it.job] = path; return done(path) end
  if self.log_wait[it.job] then table.insert(self.log_wait[it.job], done); return end
  local ended = it.cage and not it.cage.live          -- Slurm has forgotten it; corral keeps the log next to its job id
  if not ended and not self.slurm then return done(nil, OUT.silent) end
  self.log_wait[it.job] = { done }
  local function found(p, why)
    if p then self.logs[it.job] = p end
    local all = self.log_wait[it.job] or {}
    self.log_wait[it.job] = nil
    for _, d in ipairs(all) do d(p, why) end
  end
  start(self, "log of " .. it.job, ended and { "sh", "-c", [[find "$1" -maxdepth 5 -name "job-$2.log" -path '*/apptainer/*' | head -n 1]], "sh", C.HOME .. "/.local/state/microvm", it.job }
    or { "scontrol", "show", "job", it.sid or it.job }, function(out, err)
    if not out then return found(nil, err) end
    if ended then return found(out:match("[^\n]+"), "no log kept") end
    found(("\n" .. out):match("\n%s*StdOut=([^\n]+)"), "Slurm names no log file")
  end)
end

-- What job.py finds out about a job corral holds (what changed since it was submitted, earlier runs) or one that failed
-- (the error in its log). Read for the job on the right side only.
local function load_around(self, it, force)
  local argv
  if it.held and it.slurm then argv = { "held", it.held.dir, ("%d"):format(it.held.since), it.slurm.name }
  elseif it.failed then
    local log = it.over.log or ""
    argv = { "failed", log:match("^(.*)/[^/]*$") or "", it.over.id, log }
  else return end
  local s = slot(self, it, "around")
  if s.busy or not force and s.at and os.time() - s.at < (s.err and (self.out and 300 or 15) or it.held and 60 or 600) then return end
  s.busy = start(self, "around " .. it.key, { "nice", "/usr/bin/python3", "-I", C.HOME .. "/.config/rex/ide/job.py", unpack(argv) }, function(out, err)
    local ok, d = pcall(rex.json.decode, out or "")
    ok = ok and type(d) == "table"
    s.busy, s.at, s.err = nil, os.time(), not ok and (err or "unreadable answer") or nil
    if ok then s.d = d end
    if ok and it.failed and d.exists == true and self.logs[it.job] ~= d.log then      -- a job from a container writes where its script says
      self.logs[it.job] = d.log
      slot(self, it, "log").at = nil
    end
  end, 90) or nil
end

-- Read what the right side needs for this item and tab, unless what it has is recent enough.
local function load_view(self, it, force)
  local tab = tab_of(self, it)
  load_around(self, it, force)
  if tab == "shells" or tab == "queue" or tab == "changed" or tab == "about" then return end                   -- drawn from what is known already
  local s, k = slot(self, it, tab)
  local ttl = TTL[it.kind == "pr" and "pr" or tab]
  if s.err then ttl = math.min(ttl, 15) end
  if s.busy or not force and s.at and os.time() - s.at < ttl then return end
  local function done(lines, err)
    s.busy, s.at, s.err = nil, os.time(), err
    if lines then s.lines, s.v, s.read_at = lines, (s.v or 0) + 1, os.time() end
    self:redraw()
  end
  local function run(argv, use, limit)
    if not it.pr and not self.slurm then return done(nil, OUT.silent) end      -- all others here ask Slurm
    s.busy = true
    if not start(self, "view " .. k, argv, function(out, err) if out then use(out) else done(nil, err) end end, limit) then s.busy = nil end
  end

  if tab == "screen" then
    local a, mine = it.agent, rex.block(self.id)
    if a.id == self.id then return end
    s.busy = true                                      -- not in a pcall: rex.call cannot wait for its answer in there
    local r
    local ok, err = rex.call("session.attach", { session_id = a.session_id })
    if ok then
      r, err = rex.call("com.superlogical.terminal.format", { session_id = a.session_id, block_id = a.id,
        args = { format = "vt", trim = true, area = { from = { tag = "active", x = 0, y = 0 } } } })      -- the visible screen only
      if mine and mine.session_id ~= a.session_id and not self.jumping then rex.call("session.detach", { session_id = a.session_id }) end
    end
    return done(r and ansi_lines(r.content or ""), not r and "cannot read this pane: " .. tostring(err) or nil)
  elseif tab == "log" then
    s.busy = true
    with_log(self, it, function(path, why)
      if not path then return done(nil, why) end
      local lines = read_tail(path)
      s.path = path
      done(lines, not lines and "the log does not exist yet, or was cleaned up" or nil)
    end)
  elseif tab == "script" then
    if it.held then
      local text = C.slurp(it.held.dir .. "/script")
      return done(text and script_lines(text), not text and "corral kept no copy of the script" or nil)
    end
    if it.over then return done(nil, "Slurm keeps the script only while the job is in the queue") end
    run({ "scontrol", "write", "batch_script", it.sid or it.job, "-" }, function(out) done(script_lines(out)) end)
  elseif tab == "inside" then
    s.busy = true
    with_log(self, it, function(path, why)           -- corral keeps its records next to the log
      local dir = (path or ""):match("^(.*)/[^/]*$")
      if not dir then return done(nil, why or "corral's records were not found") end
      local ok, info = pcall(rex.json.decode, C.slurp(dir .. "/session.json") or "")
      info = ok and type(info) == "table" and info or {}
      local lines = {}
      for _, f in ipairs{ { "Session", info.session or "(the project's main one)" }, { "Project", info.project }, { "Instance", info.instance },
        { "Backend", info.backend }, { "Runs on job", it.job }, { "Records", dir } } do
        if type(f[2]) == "string" then lines[#lines + 1] = { { ("%-16s "):format(f[1]), S.dim }, { clean(f[2]) } } end
      end
      done(lines)
    end)
  elseif tab == "details" then
    if not it.job then return done(nil, "no job") end
    local over = it.over or not it.slurm
    run(over and { "sacct", "-j", it.job, "-X", "-n", "-P", "--format=JobID,JobName,State,ExitCode,Partition,AllocCPUS,ReqMem,Elapsed,Timelimit,Submit,Start,End,NodeList,WorkDir" }
      or { "scontrol", "show", "job", it.sid or it.job }, function(out)
      local lines = {}
      local function pair(a, b) if b and b ~= "" and b ~= "(null)" and b ~= "N/A" then lines[#lines + 1] = { { ("%-16s "):format(a), S.dim }, { clean(b) } } end end
      if over then
        local f, i = {}, 0
        for v in ((out:match("[^\n]+") or "") .. "|"):gmatch("([^|]*)|") do f[#f + 1] = v end
        for name in ("-,-,-,-,Partition,CPUs,Memory asked,-,Time limit,Submitted,Started,Ended,Node,Folder"):gmatch("[^,]+") do i = i + 1; if name ~= "-" then pair(name, f[i]) end end      -- the others are above the tabs
      else
        for _, f in ipairs{ { "Submitted", "SubmitTime" }, { "Started", "StartTime" }, { "Ends", "EndTime" }, { "Time limit", "TimeLimit" }, { "Waits for", "Dependency" }, {},
          { "Account" }, { "Memory/CPU", "MinMemoryCPU" }, { "Command" }, { "Folder", "WorkDir" }, { "Log", "StdOut" }, { "Comment" } } do
          if not f[1] then lines[#lines + 1] = {}
          else
            local key = f[2] or f[1]
            local pat = (key == "Command" or key == "WorkDir" or key == "StdOut" or key == "Comment") and "=([^\n]*)" or "=(%S*)"      -- a path can hold spaces
            local v = ("\n" .. out):match("%s" .. key .. pat)
            if v ~= "None" then pair(f[1], v and v:gsub("T(%d%d:)", " %1")) end
          end
        end
        self.logs[it.job] = self.logs[it.job] or ("\n" .. out):match("\n%s*StdOut=([^\n]+)")
      end
      done(lines)
    end)
  elseif it.pr then
    local x = it.pr
    run({ C.which("gh"), "pr", "view", tostring(x.number), "--repo", x.repo, "--json",
      "body,author,headRefName,baseRefName,additions,deletions,changedFiles,files,statusCheckRollup,reviews,comments,mergeable" }, function(out)
      local ok, d = pcall(rex.json.decode, out)
      if not ok or type(d) ~= "table" then return done(nil, "gh gave an unreadable answer") end
      s.pr = d
      done({})
    end, 30)
  end
end

-- Markdown, lightly: headings and code stand out, the rest is wrapped.
local function no_comments(text)                      -- without <!-- ... -->
  local out, at = {}, 1
  while true do
    local a = text:find("<!--", at, true)
    local _, b = text:find("-->", a or 1, true)
    if not a or not b then break end
    out[#out + 1], at = text:sub(at, a - 1), b + 1
  end
  return table.concat(out) .. text:sub(at)
end
local function markdown(text, w)
  local out, code = {}, false
  for l in (no_comments((text or ""):gsub("\r", "")) .. "\n"):gmatch("([^\n]*)\n") do
    if l:match("^%s*```") then code = not code
    elseif code then out[#out + 1] = { { "  " .. clean(l), S.good } }
    elseif l:match("^#+ ") then out[#out + 1] = { { clean(l:gsub("^#+ ", "")), S.label } }
    elseif l:match("^%s*|[%s:|%-]+|%s*$") then out[#out + 1] = { { ("─"):rep(math.min(w, 40)), S.faint } }
    elseif l:match("^%s*|") then out[#out + 1] = { { clean(l:gsub("%*%*", ""):gsub("`", "")) } }
    elseif l:match("^%s*$") then if #out > 0 and #out[#out] > 0 then out[#out + 1] = {} end
    else
      local lead, rest = clean(l:gsub("%*%*", ""):gsub("`", "")):match("^(%s*[%-%*]? ?)(.*)$")
      lead = lead:gsub("[%-%*]", "•")
      if width(lead) > w / 2 then lead = "" end
      for i, piece in ipairs(U.wrap(rest, w - width(lead))) do out[#out + 1] = { { (i == 1 and lead or (" "):rep(width(lead))) .. piece } } end
    end
  end
  return out
end

local function pr_lines(d, tab, w)
  local out = {}
  local function add(...) out[#out + 1] = { ... } end
  if tab == "text" then
    out = markdown(d.body, w)
    if #out == 0 then add{ "no description", S.dim } end
  elseif tab == "files" then
    add({ ("%d files  "):format(d.changedFiles or 0) }, { "+" .. (d.additions or 0), S.good }, { "  −" .. (d.deletions or 0), S.bad })
    add()
    for _, x in ipairs(d.files or {}) do add({ ("%7s"):format("+" .. (x.additions or 0)), S.good }, { ("%7s"):format("−" .. (x.deletions or 0)):gsub("^  ?", ""), S.bad }, { "  " .. clean(x.path) }) end
  elseif tab == "checks" then
    for _, c in ipairs(d.statusCheckRollup or {}) do
      local r = (c.conclusion and c.conclusion ~= "" and c.conclusion or c.state or c.status or "?"):upper()
      local good, bad = r == "SUCCESS", r == "FAILURE" or r == "ERROR" or r == "TIMED_OUT" or r == "CANCELLED"
      add({ good and I.ok or bad and I.fail or r:match("SKIP") and I.idle or I.queue, bad and S.warn or S.dim }, { " " .. clean(c.name or c.context) }, { "  " .. r:lower():gsub("_", " "), S.dim })
    end
    if #out == 0 then add{ "no checks", S.dim } end
  else
    local all = {}
    for _, r in ipairs(d.reviews or {}) do all[#all + 1] = { r.submittedAt or "", r.author, (r.state or ""):lower():gsub("_", " "), r.body } end
    for _, r in ipairs(d.comments or {}) do all[#all + 1] = { r.createdAt or "", r.author, "commented", r.body } end
    table.sort(all, function(a, b) return a[1] > b[1] end)              -- newest first
    for _, c in ipairs(all) do
      add({ clean(type(c[2]) == "table" and c[2].login or "?"), S.label }, { " " .. c[3] .. " · " .. c[1]:sub(1, 16):gsub("T", " ") .. " UTC", S.dim })
      for _, l in ipairs(markdown(c[4], w - 2)) do table.insert(l, 1, { "  " }); out[#out + 1] = l end
      add()
    end
    if #out == 0 then add{ "no comments", S.dim } end
  end
  return out
end

-- Claude Code ends its recaps with how to turn them off.
local function recap_text(k) return (clean(k.recap):gsub("%s*%(disable recaps in /config%)%s*$", "")) end

-- The About tab: what an agent asks, what it is for, what you said last, and its last message in full.
local function about_lines(self, it, w)
  local a, k, out = it.agent, know_of(self, it.agent), {}
  local function add(...) out[#out + 1] = { ... } end
  if a.app ~= "claude-code" then add{ "only what Claude Code writes down can be read, not " .. clean(a.app), S.dim }; return out end
  if not k or k.none then
    add{ k and k.none and "its messages cannot be shown: " .. clean(k.none) or self.errs.know and "its messages could not be read: " .. clean(self.errs.know) or "loading...", S.dim }
    return out
  end
  local ago = {}
  for i, at in ipairs{ k.recap_at or 0, k.prompt_at or 0, k.said_at or 0 } do ago[i] = C.ago(at) end
  local made = w .. table.concat(ago, " ") .. (it.ask or "")
  if k.lines and k.made == made then return k.lines end
  k.lines, k.made = out, made
  local function part(title, at, lines)
    if #lines == 0 then return end
    if #out > 0 then add() end
    add({ title, S.label }, { at and at > 0 and "  " .. C.ago(at) .. " ago" or "", S.dim })
    for _, l in ipairs(lines) do out[#out + 1] = l end
  end
  local function plain(text, st, most)
    local rows = {}
    for i, l in ipairs(U.wrap(clean(text), w)) do
      if most and i > most then rows[#rows][1][1] = rows[#rows][1][1] .. " …"; break end
      rows[i] = { { l, st } }
    end
    return rows
  end
  if it.ask then part("It asks", nil, plain(it.ask, S.warn)) end
  if k.recap then part("Recap, by Claude Code", k.recap_at, plain(recap_text(k))) end
  if k.prompt then part("You said last", k.prompt_at, plain(k.prompt, nil, 6)) end
  if k.said then part("Its last message", k.said_at, markdown(k.said, w)) end
  if #out == 0 then add{ "no message yet", S.dim } end
  return out
end

-- ------------------------------------------------------------------ drawing
local pane_name
local function gauge(f, x, y, label, frac, main, more, st)
  local n = math.max(8, math.min(24, f.width - x - width(main) - width(more) - #label - 6))
  frac = math.max(0, math.min(1, frac))
  local full = math.floor(frac * n)
  local half = full < n and (frac * n - full >= 0.5 or full == 0 and frac > 0)      -- anything above nothing shows
  x = f:print(x, y, S.dim(label .. " "))
  x = f:print(x, y, st(("━"):rep(full) .. (half and "╸" or "")))
  x = f:print(x, y, S.faint(("─"):rep(n - full - (half and 1 or 0))))
  x = math.max(f:print(x + 2, y, S.bold(fit(main, f.width - x - 2))), x + 14)
  if f.width - x > 6 then f:print(x, y, S.dim(fit(more, f.width - x - 1))) end
end

local HEAVY = { ["✓"] = "✔", ["✗"] = "✘", ["+"] = "✚" }      -- bold shapes, where there are any
-- What a click does, by place: { x1, y1, x2, y2, what }, noted while drawing, because a frame does not know where in the block
-- it sits. at is that place: { dx, dy, the block's list of spots }. Each keeps what was drawn there, in case rows move meanwhile.
local function spot(at, x1, y1, x2, y2, what, key)     -- key: of the item, for a row of the list
  if at then local l = at[3]; l[#l + 1] = { at[1] + x1, at[2] + y1, at[1] + x2, at[2] + y2, what, key } end
end

local function draw_icon(f, x, y, it, bg)              -- the small symbol of an item, or its emoji; returns where it ends
  local icon = it.emoji or it.icon
  if it.emoji and not VIVID[icon] then return f:print(x, y, on(bg or "")(icon)) end
  local color = it.ask and HEX.warn or VIVID[icon]      -- amber: it finished; red or pink: it cannot go on without you
  if not it.emoji and (it.st == S.dim and icon ~= I.edit or it.st == S.warn) then color = nil end      -- idle, or went well only at the second try
  return f:print(x, y, on(bg or "", color or HEX_OF[it.st] or HEX.text, true)(HEAVY[icon] or icon))
end

local function need_style(it) return it.ask and S.warn or S.danger end
-- What needs you, in order: first what cannot go on without you, then pull requests and questions of agents that are done;
-- the oldest first in each.
local function sooner(a, b)
  local x, y = (a.lost or a.held or a.agent and not a.ask) and 0 or 1, (b.lost or b.held or b.agent and not b.ask) and 0 or 1
  if x ~= y then return x < y end
  if (a.need_at or 0) ~= (b.need_at or 0) then return (a.need_at or 0) < (b.need_at or 0) end
  return a.key < b.key
end

-- The bar: what needs you, then what runs, then the job everything lives in. Always there.
local next_need
local function draw_bar(self, f, at)
  local need, asking, first, fails, reviews, fix = 0, 0, nil, 0, 0, 0
  local agents = { working = 0, all = 0 }
  local prs, stalled = 0, 0
  for _, it in ipairs(self.items) do
    if it.need then need = need + 1; if it.ask then asking = asking + 1 end; if not first or sooner(it, first) then first = it end end
    if it.failed then fails = fails + 1 end
    if it.stalled then stalled = stalled + 1 end
    if it.review then reviews = reviews + 1 end
    if it.pr and it.need then fix = fix + 1 end
    if it.kind == "pr" then prs = prs + 1 end
    if it.agent then agents.all = agents.all + 1; if it.agent.what == "working" then agents.working = agents.working + 1 end end
  end
  local run, wait, cpus, mem, host = 0, 0, 0, 0, nil
  for _, j in ipairs(self.jobs or {}) do
    if j.id == HOST_JOB then host = j end
    if j.state == "RUNNING" then run, cpus, mem = run + 1, cpus + j.cpus, mem + gb(j.mem)
    elseif j.state == "PENDING" then wait = wait + 1 end
  end
  local cages, soonest = 0, nil
  for _, it in ipairs(self.items) do
    if it.cage and it.cage.live then
      cages = cages + 1
      local left = seconds(it.slurm and it.slurm.left or it.cage.LEFT)
      if left > 0 and (not soonest or left < soonest) then soonest = left end
    end
  end

  local late = self.jobs_at and os.time() - self.jobs_at > 60
  local clock = late and "as of " .. os.date("%H:%M", self.jobs_at) or os.date("%H:%M")
  local idle, left, m = agents.all - agents.working, host and seconds(host.left), self.host_mem
  local waiting = need - asking
  -- { emoji, name, the one thing to know, its color, more }
  local tiles = {
    { "🙋", "Needs you", waiting > 0 and waiting .. " waiting" or asking > 0 and asking .. " asking" or "nothing", waiting > 0 and "danger" or asking > 0 and "warn" or "dim",
      (waiting > 0 and asking > 0 and asking .. " asking" .. (fails > 0 and " · " or "") or "") .. (fails > 0 and fails .. " failed" or ""), (fails > 0 or asking > 0) and "warn" },
    { "🚀", "Slurm", run .. " running" .. (stalled > 0 and " · " .. stalled .. " stalled" or ""), stalled > 0 and "warn" or run > 0 and "busy" or "dim", (wait > 0 and wait .. " queued · " or "") .. (run > 0 and ("%d CPU · %s"):format(cpus, gtext(mem)) or "") },
    { "📦", "Corral", cages .. " open", cages > 0 and "busy" or "dim", soonest and "next ends in " .. hm(soonest) or "", soonest and soonest < 3600 and "warn" },
    { "🤖", "Agents", agents.working .. " working", agents.working > 0 and "busy" or "dim", idle .. " not working" },
    { "🔀", "Pull requests", fix > 0 and fix .. " to fix" or reviews .. " to review", fix > 0 and "danger" or reviews > 0 and "busy" or "dim", (fix > 0 and reviews .. " to review · " or "") .. prs .. " open" },
  }
  if host and host.state == "RUNNING" then tiles[#tiles + 1] = { "💻", "Rex job", hm(left) .. " left", left < 3 * 86400 and "warn" or "good", m and ("memory %.0f%%"):format(m * 100) or "", m and m > 0.7 and "warn" } end

  for i, known in pairs{ [2] = self.jobs or false, [3] = self.cages or false, [4] = self.agents or false, [5] = self.prs or #PROJECTS == 0 } do
    if not known then tiles[i][3], tiles[i][4], tiles[i][5], tiles[i][6] = "…", "dim", "", nil end      -- not 0: not known yet
  end

  if self.out then tiles[2][5], tiles[2][6] = "silent since " .. os.date("%H:%M", self.out.since), "warn" end
  local q = self.prio
  if q and q.share then table.insert(tiles, 3, { "🏅", "Priority", q.rank and ("#%d of %d"):format(q.rank, q.users) or "?", share_color(q.share), ("fairshare %.3f"):format(q.share) }) end

  -- Each tile has a fixed place for this width of the pane: a number that gets longer moves nothing.
  local SLOT = { ["Needs you"] = 19, Slurm = 27, Priority = 18, Corral = 20, Agents = 17, ["Pull requests"] = 24, ["Rex job"] = 14 }
  local function color(c) return c and HEX[c] or HEX.text end
  local tall = f.height >= 3
  for y = 1, tall and 3 or 1 do f:print(1, y, on(BAR)((" "):rep(f.width))) end
  if not self.state.emojis then for _, t in ipairs(tiles) do t[1] = QUIET_BAR[t[2]] or "·" end end
  local room = f.width - #clock - 5
  local function tile_width(t) return tall and SLOT[t[2]] or width(t[1]) + 1 + width(t[3]) end
  local function total() local n = 2 * (#tiles - 1); for _, t in ipairs(tiles) do n = n + tile_width(t) end return n end
  if q and q.share and total() > room then table.remove(tiles, 3) end      -- this one goes first, it is in the Queue tab too
  while #tiles > 1 and total() > room do table.remove(tiles) end
  local gap = 2 + math.max(0, math.min(8, math.floor((room - total()) / math.max(1, #tiles - 1))))
  local x = 3
  for _, t in ipairs(tiles) do
    local w = tile_width(t)
    f:print(x, 1, on(BAR, not self.state.emojis and VIVID_BAR[t[2]] or nil, true)(t[1]))
    local at = x + (not self.state.emojis and 2 or 3)
    if tall then
      f:print(at, 1, on(BAR, HEX.dim)(t[2]))
      f:print(at, 2, on(BAR, color(t[4]), true)(fit(t[3], w + gap - 4)))
      f:print(at, 3, on(BAR, t[6] and HEX[t[6]] or nil)(fit(t[5], w + gap - 4)))
    else f:print(at, 1, on(BAR, color(t[4]), true)(t[3])) end
    x = x + w + gap
  end
  f:print(f.width - #clock, 1, on(BAR, late and HEX.warn or nil)(clock))

  -- the last line: what needs you, set apart from the bar where there is room
  if self.note_line then
    local y = f.height
    if first then
      local back, mark = first.ask and MILD or URGENT, first.ask and HEX.warn or HEX.danger
      f:print(1, y, on(back)((" "):rep(f.width)))
      spot(at, 1, y, f.width, y, function() next_need(self) end)
      f:print(1, y, on(back, mark)("▌"))
      local x2 = first.emoji and draw_icon(f, 3, y, first, back) + 1 or 3
      local words, more = f.width >= 60 and " go to it" or "", need > 1 and ("+%d more  "):format(need - 1) or ""
      local x3 = f.width - width(more) - 3 - width(words)
      f:print(x2, y, on(back)(fit(first.need, x3 - x2 - 2)))
      x3 = f:print(x3, y, on(back, mark)(more))
      x3 = f:print(x3, y, on(mark, "#101214", true)(" n "))
      f:print(x3, y, on(back)(words))
    elseif not next(self.errs) then f:print(3, y, S.faint("✔ nothing needs you"))
    else
      local bad = {}
      local o, by_slurm = self.out, { jobs = true, cages = true, priority = true, ended = true, held = true, ["stalled jobs"] = true }
      for k, e in pairs(self.errs) do if not (o and by_slurm[k]) then bad[#bad + 1] = k .. ": " .. e end end
      table.sort(bad)
      if o then
        table.insert(bad, 1, OUT.silent .. " since " .. os.date("%H:%M", o.since) .. (o.why and ": " .. o.why.what or "") .. "; " .. OUT.next_try(self))
      end
      f:print(3, y, S.warn(fit("⚠ " .. table.concat(bad, " · "), f.width - 4)))
    end
  end
end

-- The rows on top, from f; returns the rest and how many rows it took. With room, the line for what needs you is always there,
-- with an empty row above and below, so that nothing moves when it comes and goes.
function OUT.top(self, f, spots)
  local roomy = f.height >= 30
  self.note_line = roomy or next(self.errs) ~= nil
  for _, it in ipairs(self.items) do if it.need then self.note_line = true end end
  local bar, rest = f:cut_top(roomy and 5 or (f.height >= 24 and 3 or 1) + (self.note_line and 1 or 0))
  draw_bar(self, bar, { 0, 0, spots })
  if f.height >= 24 then _, rest = rest:cut_top(1) end
  return rest, f.height - rest.height
end

local select_item, go_to
local function draw_list(self, f, at)
  local head
  if self.typing or self.filter ~= "" or self.only then
    head, f = f:cut_top(1)
    if at then at = { at[1], at[2] + 1, at[3] } end
    head:print(2, 1, S.key(fit((self.only and self.only .. "  " or "") .. ((self.typing or self.filter ~= "") and "/" .. self.filter .. (self.typing and "▏" or "") or ""), head.width - 2)))
  end
  local h, n = f.height, #self.rows
  local top = self.top or 0
  if self.cur - 3 < top then top = self.cur - 3 end      -- keep the heading in view
  if self.cur > top + h then top = self.cur - h end
  self.top = math.max(0, math.min(top, n - h))
  for y = 1, math.min(h, n - self.top) do
    local r = self.rows[self.top + y]
    if r.head then
      local x = f:print(2, y, S.label(fit(r.head, f.width - 6)))
      f:print(x + 2, y, r.err and S.warn("⚠") or S.dim(tostring(r.n)))
    elseif r.sub then
      local x = f:print(3, y, S.dim(fit(r.sub, f.width - 6)))
      f:print(x + 1, y, S.faint("▾"))
      spot(at, 1, y, f.width, y, function() FOLD.set(self, r.key) end)
    elseif r.note then f:print(4, y, (r.style or S.dim)(fit(r.note, f.width - 4)))
    elseif r.it then
      local it, sel = r.like or r.it, self.top + y == self.cur
      local key = r.it.key
      spot(at, 1, y, f.width, y, function() select_item(self, key) end, key)
      local bg = sel and SEL or nil
      if sel then f:print(1, y, on(SEL)((" "):rep(f.width))); f:print(1, y, on(SEL, HEX.key, true)("▌")) end
      local x = 3
      if r.tree then f:print(x, y, on(bg or "", HEX.faint)(r.tree)); x = x + width(r.tree) end
      if it.emoji or it.icon ~= " " then draw_icon(f, it.emoji and self.state.emojis and not r.tree and 2 or x, y, it, bg) end
      x = x + (r.tree and it.emoji and self.state.emojis and 3 or 2)
      if self.by_project then x = f:print(x, y, (bg and on(bg, HEX.dim) or S.dim)(("%-6s "):format(WORD[it.kind]))) end
      local right = fit(r.name and "" or it.right or "", math.floor(f.width * 0.4))
      local state = f.width >= 50 and (r.says or it.state)
      if r.says and not state then right = r.says end
      local note = not r.name and it.note and f.width >= 44 and it.note      -- beside the time left, not in its place
      local room = f.width - x - (state and 18 or width(right) + 1) - (note and width(note) + 2 or 0)
      local mark = r.key and (r.n and "▸ " .. r.n .. ((r.wants or 0) > 0 and " · " .. r.wants .. " for you" or "") or "▾")
      if mark then room = room - width(mark) - 1 end
      local name = fit(r.name or r.short and it.short or it.name, room)
      f:print(x, y, sel and on(SEL, it.need and HEX_OF[need_style(it)] or "#ffffff", true)(name) or it.need and need_style(it)(name) or it.rank >= 4 and not it.failed and S.dim(name) or S.plain(name))
      if mark then
        local mx = x + width(name) + 1
        f:print(mx, y, on(bg or "", (r.wants or 0) > 0 and HEX.warn or r.n and HEX.dim or HEX.faint)(mark))
        if at then table.insert(at[3], #at[3], { at[1] + mx - 1, at[2] + y, at[1] + mx + 1, at[2] + y, function() FOLD.set(self, r.key) end }) end      -- before the spot of the row
      end
      if it.hint and not mark and room - width(name) > 6 then f:print(x + width(name) + 2, y, (bg and on(bg, HEX.dim) or S.dim)(fit(it.hint, room - width(name) - 2))) end
      if state then f:print(f.width - 17, y, on(bg or "", it.need and HEX_OF[need_style(it)] or not sel and HEX.dim or nil)(fit(state, 10))) end
      if note then f:print(f.width - width(right) - width(note) - 2, y, on(bg or "", HEX.warn, true)(note)) end
      f:print(f.width - width(right), y, (it.soon and on(bg or "", HEX.warn, true) or bg and on(bg) or S.dim)(right))
    end
  end
end

local function runs_text(g)
  local parts = {}
  for st, k in pairs(g.bad) do parts[#parts + 1] = k .. " " .. (BAD[st] or st:lower()) end
  table.sort(parts)
  if g.cancelled > 0 then parts[#parts + 1] = g.cancelled .. " cancelled" end
  if g.ok > 0 then parts[#parts + 1] = g.ok .. " finished" end
  return table.concat(parts, ", ")
end

local function many(n, one, more) return n .. " " .. (n == 1 and one or more or one .. "s") end
local function str(v) return type(v) == "string" and v or nil end      -- JSON's null is not nil here
local function obj(v) return type(v) == "table" and v or nil end
local function mem_text(kb) return gtext(kb / 1048576) end

-- For a held job: did its files change since it was submitted, and what did earlier runs need?
local function held_facts(self, it, line)
  local s = slot(self, it, "around")
  local d = s.d
  if not d then return line({ s.err and "what changed since it was submitted is not known: " .. clean(s.err) or "checking what changed since it was submitted...", s.err and S.warn or S.dim }) end
  local files, new, commits = 0, 0, 0
  for _, r in ipairs(d.repos) do files, new, commits = files + r.n_files, new + r.n_new, commits + #r.commits end
  local old = s.err and { "  ·  from " .. C.ago(d.at) .. " ago, now: " .. clean(s.err), S.warn } or { "  ·  checked " .. C.ago(d.at) .. " ago", S.faint }
  if #d.repos == 0 then line({ "what changed since it was submitted is not known: its folder is not a git checkout", S.warn }, old)
  else
    line(files + commits > 0 and { (files > 0 and many(files, "file") or many(commits, "new commit")) .. " changed since it was submitted", S.warn } or { "no file in git changed since it was submitted", S.good },
      { files > 0 and commits > 0 and "  ·  " .. many(commits, "new commit") or "" }, { new > 0 and "  ·  " .. many(new, "new file") or "", S.dim }, old)
  end
  local g = obj(d.good) or obj(d.last)
  if g then
    line({ "last " .. (obj(d.good) and "good run" or "run (" .. (BAD[g.state] or g.state:lower()) .. ")") .. ": " }, { "took " .. hm(seconds(g.ran)) .. (g.peak > 0 and ", used " .. mem_text(g.peak) or "") },
      { " with " .. g.cpus .. " CPU, " .. g.asked .. "  ·  this one asks for " .. it.slurm.cpus .. " CPU, " .. it.slurm.mem .. ", " .. hm(seconds(it.slurm.left)), S.dim })
  else line({ "no earlier run with this name in the last 30 days", S.dim }) end
end

-- The Changes tab of a held job.
local function changed_lines(self, it)
  local out, s = {}, slot(self, it, "around")
  local d = s.d
  local function add(...) out[#out + 1] = { ... } end
  if not d then return { { { s.err and clean(s.err) or "loading...", s.err and S.warn or S.dim } } } end
  for _, p in ipairs(d.missing) do add({ "⚠ " .. clean(p) .. " is not in a git checkout, so changes there are not known", S.warn }); add() end
  for _, r in ipairs(d.repos) do
    add({ clean(r.name), S.label }, { "  on " .. clean(r.branch), S.dim })
    if not str(r.base) then add({ "no commit from before the job, so lines are not counted", S.dim }) end
    for _, c in ipairs(r.commits) do add({ "commit  ", S.dim }, { c[1] .. "  " .. clean(c[2]), S.warn }) end
    if r.n_files == 0 then add({ I.ok .. " ", S.good }, { "no file in git changed" }) end
    for _, x in ipairs(r.files) do
      add({ x.gone and "gone   " or os.date("%H:%M", x.at) .. "  ", S.dim }, { clean(x.path) }, { x.plus ~= "" and "  +" .. x.plus or "", S.good }, { x.minus ~= "" and " −" .. x.minus or "", S.bad })
    end
    if r.n_files > #r.files then add({ "and " .. r.n_files - #r.files .. " more", S.dim }) end
    if r.n_new > 0 then
      add(); add({ "New files, not in git", S.dim })
      for _, x in ipairs(r.new) do add({ os.date("%H:%M", x.at) .. "  " .. clean(x.path), S.dim }) end
      if r.n_new > #r.new then add({ "and " .. r.n_new - #r.new .. " more", S.dim }) end
    end
    add()
  end
  if d.more > 0 then add({ "⚠ the script names " .. many(d.more, "more checkout") .. ", not looked at", S.warn }) end
  add({ "Submitted " .. os.date("%H:%M", d.since) .. ". Lines are counted against the last commit before that.", S.dim })
  add({ "Not looked at: data, and other files git ignores.", S.dim })
  return out
end

local function facts(self, it, f)                  -- a few lines under the title; returns how many
  local y = 2
  local function line(...) y = y + 1; put(f, 2, y - 1, { ... }) end
  local j = it.slurm
  if it.held then line({ "corral held this job: " .. clean(it.held.text), S.danger }); held_facts(self, it, line) end
  if it.cage then
    local n, sent = #(self.panes and self.panes[it.job or ""] or {}), 0
    for _, x in ipairs(self.items) do if x.by and x.by == it.job then sent = sent + 1 end end
    line({ it.cage.live and (it.cage.STATE == "RUNNING" and "open" or it.cage.STATE:lower()) or it.cage.rec and "ended " .. C.ago(it.cage.ended) .. " ago" .. (it.cage.rec.why and ": " .. it.cage.rec.why or "") or "ended", it.st },
      { it.cage.live and "  ·  " .. n .. " shell" .. (n == 1 and "" or "s") .. " in Rex" .. (sent > 0 and "  ·  " .. sent .. " job" .. (sent == 1 and "" or "s") .. " sent" or "") or "" },
      { (it.cage.live and "  ·  runs on job " or "  ·  was job ") .. (it.job or "?") .. (j and j.node ~= "" and " on " .. j.node or ""), S.dim })
  elseif j then
    line({ j.state:lower(), it.st }, { j.node ~= "" and " on " .. j.node or j.why ~= "None" and " (" .. j.why .. ")" or "" }, { "  ·  " .. j.cpus .. " CPU  ·  " .. j.mem .. "  ·  " .. j.part .. "  ·  job " .. j.id, S.dim })
    if it.stalled then
      local s = it.stalled
      line({ "seems stalled for " .. hm(os.time() - s.since), S.warn }, { "  ·  almost no CPU or disk use, " .. (s.wrote and "log silent since " .. os.date("%H:%M", s.wrote) or "and no log to go by") }, { "  ·  c hides this", S.dim })
    end
    local q = it.queue
    if q then
      local at = start_text(q.start)
      line({ "place in " .. q.part .. " " }, rank_part(q), { "  ·  priority " .. q.prio }, { at and "  ·  Slurm expects to start it " .. at or "  ·  no start time yet", S.dim })
    end
    if it.earlier then
      local g = it.earlier
      line({ "earlier runs: " .. runs_text(g) .. "; the last ended " .. C.ago(g["end"]) .. " ago", S.dim })
    end
    if j.state == "RUNNING" then
      local used, left = seconds(j.used), seconds(j.left)
      if left > 0 then gauge(f, 2, y, "time  ", used / (used + left), hm(left) .. " left", hm(used) .. " of " .. hm(used + left), left < 1800 and S.warn or left < (used + left) * 0.1 and S.warn or S.busy); y = y + 1 end
      local peak, ask = self.peak[j.id], gb(j.mem)
      if j.id == HOST_JOB and self.host_mem then
        local m = self.host_mem
        gauge(f, 2, y, "memory", m, ("%.0f%% now"):format(m * 100), "", m > 0.7 and S.warn or S.busy); y = y + 1
      elseif peak and ask > 0 then gauge(f, 2, y, "memory", peak / ask, "peak " .. gtext(peak), "of " .. gtext(ask), peak / ask > 0.75 and S.warn or S.busy); y = y + 1 end
    end
  elseif it.over then
    local o, g = it.over, it.group
    line({ BAD[o.state] or o.state:lower(), it.st }, { "  ·  ran " .. hm(o.secs) .. "  ·  ended " .. C.ago(o["end"]) .. " ago  ·  exit " .. o.code .. "  ·  job " .. o.id, S.dim })
    if it.name:find("×") then line({ "this is one of several runs: " .. runs_text(g), S.dim }) end
    local d = it.failed and slot(self, it, "around").d
    local e = d and obj(d.error)
    if e and e.found then for i = 1, math.min(2, #e.lines) do line({ clean(e.lines[i]), i == 1 and S.warn or S.dim }) end end
  elseif it.agent then
    local a = it.agent
    line({ it.ask and "stopped on a question" or WAITS[a.what] or a.what, it.st }, { " for " .. C.ago(a.since) .. (a.tasks > 0 and (", +%d in the background"):format(a.tasks) or "") }, { "  ·  " .. clean(a.app) .. "  ·  \"" .. clean(a.name) .. "\"", S.dim })
    if it.ask then line({ it.ask, S.warn }) elseif a.text ~= "" then line({ clean(a.text), it.need and S.danger or S.plain }) end
    local k = tab_of(self, it) ~= "about" and know_of(self, a)      -- the About tab has all of it
    local function part(word, text, most)
      if #text > 900 then text = text:sub(1, 900):gsub("[\192-\255][\128-\191]*$", "") end      -- wrapped at every draw; more never fits
      local rows = U.wrap(text, f.width - 13)
      for i = 1, math.min(most, #rows) do line({ i == 1 and ("%-10s"):format(word) or "          ", S.dim }, { rows[i] .. (i == most and rows[most + 1] and " …" or "") }) end
    end
    local low = f.height < 30                        -- a low pane keeps its rows for the screen
    if k and k.prompt then part("you" .. ((k.prompt_at or 0) > 0 and " " .. C.ago(k.prompt_at):gsub("^(%d+h)%d+m$", "%1") or ""), clean(k.prompt), (k.recap or low) and 1 or 2) end
    if k and k.recap and not (low and k.prompt) then part("recap", recap_text(k), 2) end
    k = know_of(self, a)
    if k and k.cwd and not low then
      local pr = pr_of(self, it)
      line({ ("%-10s"):format("in"), S.dim }, { clean(k.cwd):match("[^/]+/?$") or "/" }, { k.branch and k.branch ~= "" and k.branch ~= "HEAD" and "  ·  " .. clean(k.branch) or "", S.dim },
        { pr and "  ·  PR #" .. pr.pr.number or "", pr and pr.need and S.danger or S.busy })
    end
  elseif it.pr then
    local x, d = it.pr, (slot(self, it, "text")).pr
    local rv = x.draft and "draft" or ({ APPROVED = "approved, not merged", CHANGES_REQUESTED = "changes requested", REVIEW_REQUIRED = "needs a review" })[x.review] or "open"
    local ck = ({ SUCCESS = { "checks passed", S.good }, FAILURE = { "checks failed", S.warn }, ERROR = { "checks failed", S.warn }, PENDING = { "checks running", S.dim } })[x.checks] or { "no checks", S.dim }
    line({ rv, it.st }, { "  ·  " }, ck, { d and d.mergeable == "CONFLICTING" and "  ·  conflicts" or "", S.warn }, { "  ·  " .. x.repo, S.dim })
    if it.way then line({ it.way, x.draft and S.warn or S.danger }) end
    line({ x.branch, S.dim }, { d and ("  +%d"):format(d.additions or 0) or "", S.good }, { d and (" −%d"):format(d.deletions or 0) or "", S.bad }, { d and " in " .. (d.changedFiles or 0) .. " files" or "", S.dim })
  end
  return y
end

-- What a pane in a container is called: its agent's title, or its folder when the title is only the command.
pane_name = function(self, b)
  local t = clean(b.title)
  if t == "" or t:match("^corral ") then return "shell in " .. ((b.cwd or ""):match("[^/]*$") or "") end
  return t
end

-- The To fix tab: conflicts, failed checks and threads that wait for an answer.
local function fix_lines(self, it, w)
  local a, out = it.alert, {}
  local function add(...) out[#out + 1] = { ... } end
  if not a then return { { { self.errs.alerts and "GitHub did not answer: " .. clean(self.errs.alerts) or "loading...", S.dim } } } end
  if self.errs.alerts or os.time() - self.alerts.at > 600 then add({ "⚠ from " .. C.ago(self.alerts.at) .. " ago; GitHub did not answer since", S.warn }); add() end
  if a.conflict then add({ I.fail .. " ", S.danger }, { "conflicts with its base branch" }); add() end
  for _, n in ipairs(a.failed) do add({ I.fail .. " ", S.danger }, { clean(n) }, { "  check failed", S.dim }) end
  if #a.failed > 0 then add() end
  for _, t in ipairs(a.threads) do
    add({ clean(t.path) .. (t.line > 0 and ":" .. t.line or ""), S.label }, { "  " .. clean(t.who) .. " · " .. t.at:sub(1, 10), S.dim })
    for _, l in ipairs(U.wrap(clean(t.text), w - 2)) do add({ "  " .. l }) end
    add()
  end
  if #out == 0 then add({ I.ok .. " ", S.good }, { "nothing in the way" }) end
  if a.running > 0 then add({ a.running .. " checks still running", S.dim }) end
  return out
end

-- The Queue tab: your standing, where a new job would land, your queued jobs.
local function queue_lines(self)
  local p, out = self.prio, {}
  local function add(...) out[#out + 1] = { ... } end
  if not p then add{ self.errs.priority or "loading...", S.dim }; return out end
  if p.share then
    add({ "Fairshare        ", S.dim }, { ("%.3f"):format(p.share), S[share_color(p.share)] }, { "   1 = no recent use, 0.5 = exactly your share, 0 = heavy use", S.dim })
    if p.users then add({ "Your rank        ", S.dim }, { ("#%d of %d"):format(p.rank, p.users) }, { " users with jobs in the queue", S.dim }) end
    add({ "Effective usage  ", S.dim }, { p.usage })
    add()
  end
  if #p.proj > 0 then
    add{ "A job submitted now", S.label }
    for _, q in ipairs(p.proj) do
      local place = rank_part(q)
      add({ ("%-18s "):format(q.part) }, { ("%-16s"):format(place[1]), place[2] }, { q.n > 0 and "priority about " .. q.prio or "", S.dim })
    end
    add()
  end
  add{ "Your queued jobs", S.label }
  if #p.jobs == 0 then add{ "none", S.dim } end
  for _, j in ipairs(p.jobs) do
    local place = rank_part(j)
    add({ ("%-18s "):format(fit(j.part, 18)) }, { ("%-16s"):format(place[1]), place[2] }, { clean(j.name) }, { "  " .. j.label .. "  ·  starts " .. (start_text(j.start) or "?"), S.dim })
    add{ ("  priority %d = age %d + fairshare %d + size %d + partition %d + qos %d"):format(j.prio, unpack(j.why)), S.dim }
  end
  add()
  if type(p.weights) == "table" then add{ ("Most each can add: age %d, fairshare %d, size %d, partition %d, qos %d"):format(unpack(p.weights)), S.dim } end
  add{ "Place = by priority among the partition's queued jobs. Smaller jobs can start earlier.", S.dim }
  add{ "Read " .. C.ago(p.at) .. " ago.", S.dim }
  return out
end

function OUT.rule(f, y) f:print(1, y, S.line(("─"):rep(f.width))) end
function OUT.strip(f, y, bg) f:print(1, y, on(bg or BAND)((" "):rep(f.width))) end
function OUT.say(self, foot, w) OUT.strip(foot, 1, BAR); foot:print(2, 1, on(BAR, HEX.warn)(fit(self.msg, w))) end

local function draw_view(self, f, at)
  local it = current(self)
  if not it then f:print(2, 1, S.dim("Nothing selected.")); return end
  local what = { job = "job", cage = "corral session", agent = "agent", pr = "pull request" }
  local tail = what[it.kind] .. (it.project and it.project ~= it.session and "  ·  " .. it.project or "")
  local x = it.emoji and draw_icon(f, 2, 1, it) + 1 or 2
  x = f:print(x, 1, S.title(fit(it.name, f.width - width(tail) - x - 2)))
  f:print(x + 2, 1, S.dim(tail))
  local y = facts(self, it, f)

  local tab = tab_of(self, it)
  local s = slot(self, it, tab)
  x = 2
  OUT.strip(f, y + 1)                                -- strips, not lines: what an agent's terminal shows has lines of its own
  for i, t in ipairs(tabs_of(it)) do
    local open = t[1] == tab
    spot(at, x - 1, y + 1, x + width(t[2]), y + 1, function() self.tabs[it.kind], self.scroll = i, 0 end)
    x = f:print(x - 1, y + 1, (open and on(HEX.key, "#101214", true) or on(BAND, HEX.soft))(" " .. t[2] .. " ")) + 3
  end
  if s.path then f:print(x + 1, y + 1, on(BAND, HEX.dim)(fit(s.path:match("[^/]*$"), f.width - x - 1))) end

  -- what belongs with it, at the bottom, each with a digit to go there; 0 turns it on and off
  local rel = self.state.related and related(self, it) or {}
  self.links = {}
  local above = y + (f.height >= 24 and 2 or 1)
  local _, body = f:cut_top(above)
  local n = math.min(#rel, 9, math.max(0, math.floor(body.height / 3) - 1))
  if n > 0 then
    local foot
    body, foot = body:cut_bottom(n + 1)
    OUT.strip(foot, 1)
    foot:print(2, 1, on(BAND, "#87d7ff", true)("Related"))
    if #rel > n then foot:print(11, 1, on(BAND, HEX.soft)("first " .. n .. " of " .. #rel)) end
    for i = 1, n do
      local r = rel[i]
      self.links[i] = r.it.key
      spot(at, 1, f.height - n + i, f.width, f.height - n + i, function() go_to(self, r.it.key) end)
      local x = foot:print(2, i + 1, S.key(i .. " "))
      draw_icon(foot, x, i + 1, r.it)
      x = foot:print(x + 3, i + 1, S.dim(fit(("%-7s"):format(r.how), 16) .. " "))
      local right = r.it.right or ""
      foot:print(x, i + 1, (r.it.need and need_style(r.it) or S.plain)(fit(r.it.name, foot.width - x - width(right) - 2)))
      foot:print(foot.width - width(right), i + 1, S.dim(right))
    end
  end

  if self.choice and self.choice.key == it.key and self.choice.ask then      -- an agent's question: in full, or no answering from here
    local m, w, all = self.choice, body.width - 3, {}
    for _, l in ipairs(wrap_parts(script_lines(table.concat(m.ask.lead, "\n")), w)) do all[#all + 1] = { l } end
    all[#all + 1] = { {} }
    for i, o in ipairs(m) do
      for j, l in ipairs(U.wrap(o[1] .. (o[2] and "  (" .. o[2] .. ")" or ""), w - 3)) do all[#all + 1] = { { { l } }, i, j == 1 } end
    end
    m.seen = #all <= body.height
    local skip = m.seen and 0 or #all - body.height + 1
    if not m.seen then body:print(2, 1, S.warn(fit("⚠ too long to show in full here: answer it in its pane", w))) end
    for y = m.seen and 1 or 2, math.min(body.height, #all) do
      local l = all[y + skip - (m.seen and 0 or 1)]
      if l[2] then
        local sel = l[2] == m.cur
        spot(at, 1, above + y, f.width, above + y, function() if self.choice == m then m.cur = l[2] end end)      -- a click never answers, enter does
        if sel then body:print(1, y, on(SEL)((" "):rep(body.width))) end
        if l[3] then body:print(2, y, on(sel and SEL or "", HEX.key, true)(tostring(l[2]))) end
        body:print(5, y, on(sel and SEL or "", nil, sel)(l[1][1][1]))
      else put(body, 2, y, l[1], w) end
    end
    return
  end
  if self.choice and self.choice.key == it.key then
    body:print(2, 1, S.label(self.choice.title))
    for i, o in ipairs(self.choice) do
      if i + 2 > body.height then break end
      local sel, m = i == self.choice.cur, self.choice
      spot(at, 1, above + i + 2, f.width, above + i + 2, function() if self.choice == m then m.cur = i end end)
      if sel then body:print(1, i + 2, on(SEL)((" "):rep(body.width))) end
      local at = body:print(2, i + 2, on(sel and SEL or "", HEX.key, true)(i < 10 and i .. " " or "  "))
      local w = body.width - at - 1
      at = body:print(at + 1, i + 2, on(sel and SEL or "", nil, sel)(fit(o[1], w)))
      if o[2] and body.width - at > 6 then body:print(at + 2, i + 2, on(sel and SEL or "", HEX.dim)(fit(o[2], body.width - at - 2))) end
    end
    return
  end
  if tab == "shells" then
    local panes = self.panes and self.panes[it.job or ""] or {}
    if #panes == 0 then
      body:print(2, 1, S.dim(not it.cage.live and "This session has ended." or self.panes and "No Rex pane has a shell in this session." or "loading..."))
    end
    for i, b in ipairs(panes) do
      if i > body.height - 2 then break end
      local a = self.by_key["agent " .. b.id]
      local at = body:print(2, i, a and a.st(a.icon) or S.dim("$")) + 1
      at = body:print(at, i, S.label(fit(b.session, 24))) + 2
      local more = a and a.agent.what or "shell"
      body:print(body.width - width(more), i, S.dim(more))
      body:print(at, i, fit(pane_name(self, b), body.width - at - width(more) - 2))
    end
    if it.cage.rec and not it.cage.live then
      local y2 = 3
      for _, l in ipairs(RE.facts(self, it, PROJECTS)) do
        for i, t in ipairs(U.wrap(clean(l[2]), body.width - 13)) do
          if y2 <= body.height and l[2] ~= "" then put(body, 2, y2, { { ("%-10s"):format(i == 1 and l[1] or ""), S.dim }, { t } }); y2 = y2 + 1 end
        end
      end
      if y2 + 1 <= body.height then put(body, 2, y2 + 1, { { "R", S.key }, { " start it again    ", S.dim }, { "c", S.key }, { " take it off the list", S.dim } }) end
    end
    if it.cage.STATE == "RUNNING" and it.cage.live then
      local y2 = math.max(1, #panes) + 2
      if y2 <= body.height then put(body, 2, y2, { { "enter", S.key }, { #panes > 0 and " go to one of these, or open a new shell    " or " open a new shell    ", S.dim }, { "s", S.key }, { " new shell", S.dim } }) end
    end
    return
  end

  local lines = s.lines
  if it.pr and s.pr and tab ~= "fix" then
    local w = body.width - 3
    local id = tab .. w .. "-" .. (s.v or 0)
    if s.made ~= id then s.made, s.shown = id, pr_lines(s.pr, tab, w) end
    lines = s.shown
  end
  if tab == "queue" then lines = queue_lines(self) end
  if tab == "changed" then lines = changed_lines(self, it) end
  if tab == "about" then lines = about_lines(self, it, body.width - 3) end
  if tab == "fix" then lines = fix_lines(self, it, body.width - 3) end
  if tab == "script" and lines then
    local w = body.width - 3
    local id = w .. "-" .. (s.v or 0)
    if s.made ~= id then s.made, s.shown = id, wrap_parts(lines, w) end
    lines = s.shown
  end
  if not lines or it.pr and not s.pr and tab ~= "fix" then
    body:print(2, 1, s.err and S.warn(fit(s.err, body.width - 2)) or S.dim("loading..."))
    return
  end
  if s.err then body:print(2, 1, S.warn(fit("⚠ " .. s.err .. "; what follows is from " .. C.ago(s.read_at or s.at) .. " ago", body.width - 2))); _, body = body:cut_top(1) end
  -- logs and screens start at their end, the rest at the top; self.scroll counts lines away from there
  local h, last = body.height, tab == "log" or tab == "screen"
  local room = math.max(0, #lines - h)
  self.scroll = math.max(0, math.min(self.scroll, room))
  local top = last and room - self.scroll or self.scroll
  for i = 1, math.min(h, #lines - top) do put(body, 2, i, lines[top + i], body.width - 2) end
  if room > 0 then
    local size = math.max(1, math.floor(h * h / #lines))
    local at = math.floor((h - size) * top / room + 0.5)
    for i = 1, size do body:print(body.width, at + i, S.dim("▐")) end
  end
end

-- U.keys, in the colors of this block.
local function show_keys(f, y, at, ...)               -- at: as for spot, for the keys that a click presses
  local all, x, tail = { ... }, 2, 0
  local bg = at and at.bg
  if bg then OUT.strip(f, y, bg) end
  local function w(k) return width(k[1] .. " " .. k[2]) + 3 end
  for i = math.max(1, #all - 1), #all do tail = tail + w(all[i]) end
  for i, k in ipairs(all) do
    if i > #all - 2 or x + w(k) + tail <= f.width + 3 then
      local from = x
      x = f:print(x, y, (bg and on(bg, HEX.key, true) or S.key)(k[1]))
      x = f:print(x, y, (bg and on(bg, HEX.soft) or S.dim)(" " .. k[2] .. "   "))
      if k[3] and at then spot(at, from, y, x - 4, y, k[3]) end
    end
  end
end

local HELP = {
  "Left: the list", { "j/k", "down, up" }, { "Tab", "next section; shift-Tab the one before" }, { "n", "go to what needs you; again for the next one" }, { "/", "filter; Esc clears it" }, { "space", "or z: fold or open the group you are on, as a click on ▾ does" }, { "Z", "fold or open all groups" },
  { "p", "only one project; again for the next one" }, { "g", "sections by project, or by kind" }, { "c", "clear a finished job, an agent's question or the mark of a stalled job; u brings it back" }, { "C", "hide all finished jobs, except failed ones; again to show them" }, { "a", "all jobs of the last 7 days, also cleared ones, and ended corral sessions" },
  "Right: the details", { "h/l", "previous, next tab" }, { "J/K", "scroll; also PgUp/PgDn" }, { "0", "show or hide what is related" }, { "1-9", "go to a related item, while they show" }, { "b", "back to where you were" }, { "v", "in a narrow pane: list or details" }, { "< >", "move the divider left, right; = puts it back" },
  "Open", { "enter", "choose how to open it. Agent: go to its pane. Held job: approve" }, { "d", "gh dash: on a PR, or in the folder of an agent, a job or a corral session" }, { "t", "its diff in tuicr: a PR, or what changed in that folder" }, { "o", "a PR in your browser" }, { "s", "a new shell in a corral session" }, { "R", "a finished job: its submit command, ready to run again; enter submits it. An ended corral session: start it again, in its panes" }, { "S", "a shell in the project folder" },
  { "x", "end a job, waiting or running, or a corral session; asks first" },
  { "m", "an agent: answer its question, or send it a message" }, { "m", "a failed job or a PR to fix: hand it to an agent" },
  { "o", "an agent: its own window, here while you answer it; ctrl+q closes it, with the shells beside it; the agent goes on" },
  "Mouse", { "click", "a row, a tab or a related item: go there. An answer: marks it, enter sends" }, { "wheel", "moves in the list, scrolls the details" }, { "right", "a right click on a row: what you can do with it" },
  "Other", { "⌘P", "then type dash: back to this dashboard, from anywhere. While you are in it, what these keys do is there too, by name" }, { "⌥⌘[", "back to the pane you were in before" }, { "e", "small symbols, or emojis" }, { "r", "refresh now" }, { "L", "while Slurm is silent on this node: ask a login node, once" }, { "q", "close the block" },
}
for _, l in ipairs{ "Wants attention", { "🙋  !", "waits for your approval" }, { "💬  ?", "asks you a question; amber: it is done, and its last message asks" }, { "🔑  ⚷", "needs a login" }, { "🚧  ↯", "a pull request to fix" }, { "💥  ✗", "failed" }, { "💤  ⚠", "a running job that seems stalled: for half an hour a silent log and almost no CPU use" }, { "🧨  ◷", "less than an hour left" } } do HELP[#HELP + 1] = l end
function OUT.help(self, f)                             -- with what is running: read when this was loaded, so later changes do not count
  U.draw_help(self, f, "Cluster", HELP, "esc or ? closes this; j/k and a click go on in the list; J/K scroll")
  local v = OUT.version
  if v then f:print(18, 1, S.dim(fit(v, f.width - 18))) end
end
function OUT.load_version(self)
  if OUT.version then return end
  start(self, "version", { "sh", C.HOME .. "/.config/rex/ide/version.sh", C.HOME .. "/.config/rex", C.which("rex") }, function(out)
    local l = {}
    for x in (out or ""):gmatch("[^\n]+") do l[#l + 1] = clean(x) end
    if #l < 4 then return end
    OUT.version = ("version %s  ·  commit %s, %s%s  ·  loaded %s%s"):format(l[1], l[2], l[3], tonumber(l[4]) > 0 and " + changes not committed" or "", OUT.loaded, l[5] and "  ·  Rex " .. l[5] or "")
  end)
end
OUT.loaded = os.date("%d %b %H:%M"):gsub("^0", "")
U.legend(HELP, "hold", "ask", "key", "run", "queue", "ok", "fail", "time", "mem", "cancel", "idle", "new", "edit")

-- Columns for the list: where you put the divider (a share of the width, so it survives a resize), else about a third.
local function list_width(self, total)
  local w = self.state.split and math.floor(total * self.state.split + 0.5) or math.max(34, math.min(56, math.floor(total * 0.34)))
  return math.max(24, math.min(w, total - 40))
end

local function above_box(self, f)                    -- the part of the pane that an open message box leaves in view
  local n = self.state.saying and self.state.saying.rows or 0
  if n == 0 or f.height - n < 12 then return f end
  return (f:cut_top(f.height - n))
end

local function draw(self, f)
  self.full_h = f.height
  local spots = {}
  self.spots = spots
  f = above_box(self, f)
  if self.help then return OUT.help(self, f) end
  local rest, top = OUT.top(self, f, spots)
  local body, foot = rest:cut_bottom(1)
  local wide = f.width >= WIDE
  self.hidden = not wide and not self.single
  self.total = wide and f.width or nil
  if wide then
    local w = list_width(self, f.width)
    local left, right = body:cut_left(w)
    draw_list(self, left, { 0, top, spots })
    local line
    line, right = right:cut_left(1)
    for y = 1, line.height do line:print(1, y, S.faint("│")) end
    draw_view(self, right, { w + 1, top, spots })
  elseif self.single then draw_view(self, body, { 0, top, spots }) else draw_list(self, body, { 0, top, spots }) end

  if self.msg then OUT.say(self, foot, f.width - 2); return end
  if self.typing then return show_keys(foot, 1, { bg = BAR }, { "enter", "keep the filter" }, { "Esc", "clear" }) end
  local it = current(self)
  local enter = it and (it.held and "approve or deny" or ({ job = "open...", cage = "go into...", agent = "go to pane", pr = "open in..." })[it.kind]) or "open"
  if self.choice then return show_keys(foot, 1, { bg = BAR }, { "enter", "choose" }, { "j/k", "down, up" }, { "1-9", "choose directly" }, { "Esc", "never mind" }) end
  local keys = { { "enter", enter } }
  FOLD.hint(self, keys)
  if it and it.pr then keys[#keys + 1] = { "d", "gh dash" } elseif it and it.cage then keys[#keys + 1] = it.cage.live and { "s", "new shell" } or { "R", "start again" } elseif it and it.over and not it.ran_cage then keys[#keys + 1] = { "R", "run again" } elseif it and it.agent then keys[#keys + 1] = { "m", it.need and "answer" or "message" }; keys[#keys + 1] = { "o", "its window here" } end
  if OUT.can_end(it) then keys[#keys + 1] = { "x", "end" } end
  if it and (it.failed or it.pr and it.way) then keys[#keys + 1] = { "m", "hand to an agent" } end
  if it and (it.over and not it.past or it.stalled) then keys[#keys + 1] = { "c", it.stalled and "not stalled" or it.cleared and "bring back" or "clear" } end
  if wide or not self.single then OUT.tools(self, keys) end
  if not wide then keys[#keys + 1] = { "v", self.single and "list" or "details" } end
  if it and #tabs_of(it) > 1 then keys[#keys + 1] = { "h/l", "tabs" } end
  for _, k in ipairs{ { "J/K", "scroll" }, OUT.rel_key(self), { "n", "needs you" }, { "p", "project" }, { "g", self.by_project and "by kind" or "by project" }, { "/", "filter" }, { "< >", "divider" }, { "?", "all keys" }, { "q", "close" } } do keys[#keys + 1] = k end
  show_keys(foot, 1, { 0, f.height - 1, spots, bg = BAR }, unpack(keys))
end

-- Two blocks: the list keeps everything it knows and does all the work; the details pane draws from it and hands it its
-- keys. Both run in this plugin, so they simply share the list's table. Without a details pane the list block draws both.
local LISTS = {}                                     -- list blocks by id
local function has_view(self) return self.view ~= nil end

function OUT.rel_key(self) return self.state.related and { "0-9", "related" } or { "0", "related" } end
function OUT.presses(self, k) return function() OUT.key(self, { key = k }) end end
function OUT.item_keys(self, it)                       -- what works on that item, or else on the one the cursor is on
  local keys = {}
  it = it or current(self)
  local function add(k, what) keys[#keys + 1] = { k, what, OUT.presses(self, k) } end
  if not it then return keys end
  if it.agent then add("m", it.need and "answer" or "message"); add("o", "its window") elseif it.failed or it.pr and it.way then add("m", "hand over") end
  if it.cage then if it.cage.live then add("s", "new shell") else add("R", "start again") end elseif it.over and not it.ran_cage then add("R", "run again") end
  if it.pr then add("d", "gh dash"); add("t", "tuicr"); add("o", "browser") elseif #OUT.folders(self, it) > 0 then add("t", "diff"); add("d", "gh dash") end
  if OUT.can_end(it) then add("x", "end") end
  if it.over and not it.past or it.stalled or it.ask or it.cage and it.cage.lately then add("c", it.stalled and "not stalled" or it.cleared and "bring back" or "clear") end
  local group, open = FOLD.at(self)
  if group and self.filter == "" then add("space", open and "fold" or "unfold") end
  if it.project then add("S", "proj. shell") end
  return keys
end
function OUT.list_keys(self)                          -- the most useful first: what does not fit is left out from the end
  local keys = {}
  local function add(k, what) keys[#keys + 1] = { k, what, OUT.presses(self, k) } end
  if self.out then add("L", "ask login") end
  OUT.tools(self, keys, true)
  add("n", "needs you"); add("/", "filter"); add("p", "project"); add("g", self.by_project and "by kind" or "by project"); add("Z", "fold all"); add("tab", "section")
  add("r", "refresh"); add("b", "back"); add("u", "undo clear")
  return keys
end

-- The keys under the list, as a table of at most that many rows: what works on the item, from a new line what is for the whole
-- list, as far as it fits. The columns are always as wide, so nothing moves when another item is selected: no key with its
-- word here may be longer than 13. Returns the rows: { { x, key }, ... }.
function OUT.grid(own, list, w, rows)
  local cols, lines = math.max(1, math.floor((w + 3) / 16)), {}
  local function put(keys, last)
    for i, k in ipairs(keys) do
      if (i - 1) % cols == 0 then if #lines == last then return end; lines[#lines + 1] = {} end
      table.insert(lines[#lines], { 2 + (i - 1) % cols * 16, k })
    end
  end
  put(own, rows - 1)
  put(list, rows)
  return lines
end

local function draw_left(self, f)
  if not has_view(self) then return draw(self, f) end
  self.list_w, self.hidden, self.total = f.width, false, nil
  self.spots = {}
  local free = f.height - #self.rows - 2             -- without a blank line and the line across
  if not self.typing and free >= 3 then              -- only in lines the list leaves empty
    local own = OUT.item_keys(self)
    table.insert(own, 1, { "enter", "open", OUT.presses(self, "enter") })
    local lines = OUT.grid(own, OUT.list_keys(self), f.width - 2, 3)
    local body, more = f:cut_bottom(#lines + 1)
    OUT.rule(more, 1)
    for y, l in ipairs(lines) do
      for _, c in ipairs(l) do
        local x = more:print(c[1], y + 1, S.key(c[2][1]))
        x = more:print(x, y + 1, S.dim(" " .. c[2][2]))
        spot({ 0, body.height, self.spots }, c[1], y + 1, x - 1, y + 1, c[2][3])
      end
    end
    return draw_list(self, body, { 0, 0, self.spots })
  end
  local body, foot = f:cut_bottom(1)
  draw_list(self, body, { 0, 0, self.spots })
  if self.typing then return show_keys(foot, 1, nil, { "enter", "keep the filter" }, { "Esc", "clear" }) end
  local keys = { { "enter", "open", OUT.presses(self, "enter") } }
  OUT.tools(self, keys)
  if f.width >= 70 then for _, k in ipairs{ { "/", "filter" }, { "p", "project" }, { "n", "needs you" } } do keys[#keys + 1] = { k[1], k[2], OUT.presses(self, k[1]) } end end
  show_keys(foot, 1, { 0, f.height - 1, self.spots }, unpack(keys))
end

local function master(view)                          -- the list a details pane belongs to; also after a plugin restart
  local m = LISTS[view.options and view.options.list or ""]
  if m and m.view ~= view then m.view = view end
  return m
end

local function draw_right(view, f)
  local self = master(view)
  if not self then f:print(2, 1, S.dim("The list this belongs to is not there. q closes this pane.")); return end
  view.w, view.h, view.spots = f.width, f.height, {}
  f = above_box(self, f)
  if self.help then return OUT.help(self, f) end
  local rest, top = OUT.top(self, f, view.spots)
  local body, foot = rest:cut_bottom(1)
  draw_view(self, body, { 0, top, view.spots })
  if self.msg then OUT.say(self, foot, f.width - 2); return end
  if self.choice then return show_keys(foot, 1, { bg = BAR }, { "enter", "choose" }, { "j/k", "down, up" }, { "1-9", "choose directly" }, { "Esc", "never mind" }) end
  local it = current(self)
  local keys = { { "j/k", "list" }, { "h/l", "tabs" }, { "J/K", "scroll" }, OUT.rel_key(self) }
  FOLD.hint(self, keys)
  if it and it.pr then keys[#keys + 1] = { "d", "gh dash" } elseif it and it.cage then keys[#keys + 1] = it.cage.live and { "s", "new shell" } or { "R", "start again" } elseif it and it.over and not it.ran_cage then keys[#keys + 1] = { "R", "run again" } elseif it and it.agent then keys[#keys + 1] = { "m", it.need and "answer" or "message" }; keys[#keys + 1] = { "o", "its window here" } end
  if OUT.can_end(it) then keys[#keys + 1] = { "x", "end" } end
  if it and (it.failed or it.pr and it.way) then keys[#keys + 1] = { "m", "hand to an agent" } end
  if it and (it.over and not it.past or it.stalled) then keys[#keys + 1] = { "c", it.stalled and "not stalled" or it.cleared and "bring back" or "clear" } end
  for _, k in ipairs{ { "< >", "divider" }, { "v", "one block" }, { "?", "all keys" }, { "q", "close both" } } do keys[#keys + 1] = k end
  show_keys(foot, 1, { bg = BAR }, unpack(keys))
end

-- ------------------------------------------------------------------ actions
local function float(self, label, options, flavor)
  local sid, err = C.attach(self)
  local ok = sid
  if sid then
    ok, err = rex.call("session.new_layer", { session_id = sid, bounds = { 0.06, 0.05, 0.88, 0.9 }, focus = true,
      layout = { block = { flavor = flavor or "com.superlogical.terminal.shell", label = label, options = options } } })
  end
  if ok then C.hand_over(sid, ok) else self.msg = "could not open a pane: " .. tostring(err) end
end
local function run_in(argv, cwd)
  return { shell = argv and "none" or nil, command = argv, cwd = cwd or C.HOME, env = argv and { PATH = C.PATH, COLORTERM = "truecolor" } or nil }
end
local HOLD = [["$@" || { echo; echo "press enter to close"; read -r _; }]]        -- an error stays on screen
OUT.HOLD = HOLD

select_item = function(self, key)
  for i, r in ipairs(self.rows) do
    if r.it and r.it.key == key then
      if self.sel and self.sel ~= key then self.back[#self.back + 1] = self.sel; if #self.back > 50 then table.remove(self.back, 1) end end
      self.cur, self.sel, self.scroll, self.touched = i, key, 0, true
      return true
    end
  end
  local shut = self.inside and self.inside[key]
  if shut then FOLD.set(self, shut, false); return select_item(self, key) end      -- open the fold it is in
end
-- Fold or open one family; to: true, false, or nil for the other way round.
function FOLD.set(self, key, to)
  local all = self.state.folded or {}
  for k in pairs(all) do if k:match("^job ") and not self.by_key[k] then all[k] = nil end end      -- jobs that are gone
  if to == nil then to = not all[key] end
  all[key] = to or nil
  self.state.folded = all
  rebuild(self)
  self:redraw()
end
function FOLD.here(self)
  if self.filter ~= "" then self.msg = "nothing is folded while you filter; esc clears the filter"; return end
  local key, open, it = FOLD.at(self)
  if not key then self.msg = "nothing to fold here: space folds a session with several agents, a project with several containers, or a job with jobs below it"; return end
  if it then self.sel = it.key end
  FOLD.set(self, key, open)
end
function FOLD.all(self)
  if self.filter ~= "" then self.msg = "nothing is folded while you filter; esc clears the filter"; return end
  local all, open = self.state.folded or {}, false
  for _, k in ipairs(self.folds) do if not all[k] then open = true end end
  if #self.folds == 0 then self.msg = "nothing to fold"; return end
  if open then for _, k in ipairs(self.folds) do all[k] = true end else all = {} end
  self.state.folded = all
  rebuild(self)
end

local function open_log(self, it)
  with_log(self, it, function(path, why)
    if not path then self.msg = why; return end
    local f = io.open(path, "r")
    if not f then self.msg = "the log does not exist yet, or was cleaned up: " .. path; return end
    f:close()
    local lnav = C.which("lnav")
    float(self, "log " .. it.job, run_in(lnav ~= "lnav" and { lnav, path } or { "less", "-R", "+G", path }))
  end)
end

-- A new shell in a container. corral wants the policy file that is identical to the copy it keeps next to the log.
local POLICY = [[
want=$1/etc/microvm-loaded.ncl; [ -r "$want" ] || exit 1
find "$2" -maxdepth 4 -path '*/envs/vm/*.ncl' -not -path '*/.git/*' | while read -r p; do cmp -s "$p" "$want" && { echo "$p"; break; }; done]]
local function new_shell(self, it)
  if it.cage.STATE ~= "RUNNING" or not it.slurm then self.msg = "the session is not running"; return end
  with_log(self, it, function(path, why)
    local dir = (path or ""):match("^(.*)/[^/]*$")
    if not dir then self.msg = why or "its folder is not known"; return end
    local started = start(self, "policy " .. it.job, { "sh", "-c", POLICY, "sh", dir, it.slurm.dir }, function(out)
      local policy = (out or ""):match("[^\n]+")
      if not policy then self.msg = "the policy file changed since this session started; use the corral block (m, then enter)"; return end
      local ok, info = pcall(rex.json.decode, C.slurp(dir .. "/session.json") or "")
      if not ok or type(info) ~= "table" or type(info.project) ~= "string" then self.msg = "corral's record of this session could not be read, so no shell was opened"; return end
      local name = type(info.session) == "string" and info.session or nil
      if (name or "-") ~= it.cage.SESSION then self.msg = "corral's record there is of another session (" .. (name or "the main one") .. "), so no shell was opened"; return end
      local now = self.cage_of[it.job]               -- it may have ended while its policy was looked up
      if not now or now.cage.STATE ~= "RUNNING" then self.msg = "the session has ended"; return end
      local cmd = { CORRAL, "apptainer", "--policy", policy, "--project", info.project }
      if name then cmd[#cmd + 1] = "--session"; cmd[#cmd + 1] = name end
      cmd[#cmd + 1] = "shell"
      if self.out then                               -- through a login node: srun gets no answer here
        local far = RE.on_login(dir)
        table.move(cmd, 1, #cmd, #far + 1, far); cmd = far
      end
      float(self, "cage " .. it.cage.PROJECT, run_in(cmd, info.project))
    end)
    if not started then self.msg = "already opening a shell there" end
  end)
end

local function jump(self, pane)
  self.jumping = true                                -- so that reading its screen does not detach from its session meanwhile
  C.attach(self); C.jump(self, pane)
  self.jumping = nil
end

-- gh dash in a checkout of the pull request's repository, where its "This repo" tab works. A first tab holds just this
-- pull request: added to a copy of your own config. Rex does not have the XDG_DATA_HOME of your shell, where gh keeps its
-- extensions, so look for them next to the folders commands are in.
local DASH = [[
IFS=:; for b in $PATH; do [ -d "${b%/*}/share/gh/extensions/gh-dash" ] && { export XDG_DATA_HOME="${b%/*}/share"; break; }; done; unset IFS
repo=$1 number=$2 opened=$3; shift 3
for d in "$@" $(for p in "$@"; do ls -d "$p"/*/ 2>/dev/null; done); do
  [ -e "$d/.git" ] || continue
  case "$(git -C "$d" remote get-url origin 2>/dev/null)" in *[:/]"$repo"|*[:/]"$repo".git) cd "$d" && break;; esac
done
conf=${XDG_CONFIG_HOME:-$HOME/.config}/gh-dash/config.yml
tmp=$(mktemp -d) || exit
trap 'rm -rf "$tmp"' EXIT
if grep -q '^prSections: *$' "$conf" 2>/dev/null; then
  # GitHub cannot search by number, and two forks can use one branch name. Indented like the first tab that is there.
  awk -v t="#$number" -v f="repo:$repo is:open created:$opened..$opened" '
    {print}
    /^prSections: *$/ && (getline line) > 0 {
      if (match(line, /^ *- /)) {pad = substr(line, 1, RLENGTH - 2); printf "%s- title: \"%s\"\n%s  filters: \"%s\"\n", pad, t, pad, f}
      print line
    }' "$conf" > "$tmp/config.yml"
  gh dash --config "$tmp/config.yml"
else gh dash; fi || { echo; echo "press enter to close"; read -r _; }]]
local function gh_dash(self, it)
  local x, paths = it.pr, {}
  for _, p in ipairs(PROJECTS) do if p.name == it.project then paths = p.paths end end
  local cmd = { "bash", "-c", DASH, "sh", x.repo, tostring(x.number), os.date("!%Y-%m-%dT%H:%M:%SZ", x.created) }
  for _, d in ipairs(paths) do cmd[#cmd + 1] = d end
  float(self, "gh dash #" .. x.number, run_in(cmd))
end
local function tuicr(self, it)
  float(self, "tuicr #" .. it.pr.number, run_in{ "sh", "-c", HOLD, "sh", C.which("tuicr"), "pr", it.pr.repo .. "#" .. it.pr.number })
end
-- The same two for anything else: in the repository it works in. The first folder that is in one counts: where the agent is
-- now (its worktree), where the job was started, then the project's own folders, or the worktree.main in them.
OUT.REPO = [[
IFS=:; for b in $PATH; do [ -d "${b%/*}/share/gh/extensions/gh-dash" ] && { export XDG_DATA_HOME="${b%/*}/share"; break; }; done; unset IFS
tool=$1; shift
for d in "$@"; do
  top=$(git -C "$d" rev-parse --show-toplevel 2>/dev/null || git -C "$d/worktree.main" rev-parse --show-toplevel 2>/dev/null) && cd "$top" && { if [ "$tool" = gh ]; then gh dash; else "$tool" --no-update-check; fi && exit; no=1; break; }
done
[ -n "$no" ] || { echo "none of these folders is in a git repository:"; printf '  %s\n' "$@"; }
echo; echo "press enter to close"; read -r _]]
function OUT.cage_root(cage)                            -- the folder that is /work in a container; corral ls gives only its name
  if not cage then return end
  if cage.cage.rec and cage.cage.rec.project then return cage.cage.rec.project end
  for _, p in ipairs(PROJECTS) do for _, d in ipairs(p.paths or {}) do if d:match("[^/]*$") == cage.cage.PROJECT then return d end end end
  return cage.slurm and cage.slurm.dir
end
function OUT.folders(self, it)
  local out, seen = {}, {}
  local function add(d)
    if type(d) == "string" and d:sub(1, 1) == "/" and not seen[d] then out[#out + 1] = d; seen[d] = true end
  end
  if it.agent then
    local k = know_of(self, it.agent)
    local dir, root = k and k.cwd, OUT.cage_root((container_of(self, it.agent)))
    local rest = type(dir) == "string" and (dir == "/work" and "" or dir:match("^/work(/.*)$"))
    if rest then add(root and root .. rest) else add(dir) end
    add(root)
  end
  if it.cage then add(OUT.cage_root(it)) end
  add(it.slurm and it.slurm.dir); add(it.over and it.over.dir)
  for _, p in ipairs(PROJECTS) do if p.name == it.project then for _, d in ipairs(p.paths or {}) do add(d) end end end
  return out
end
function OUT.in_repo(self, it, what)
  local dirs = OUT.folders(self, it)
  if #dirs == 0 then self.msg = "its folder is not known"; return end
  float(self, (what == "gh" and "gh dash" or "diff") .. "  ·  " .. (it.short or it.name), run_in({ "bash", "-c", OUT.REPO, "bash", what == "gh" and "gh" or C.which("tuicr"), unpack(dirs) }))
end
local function browser(self, it) float(self, "open", run_in{ "sh", "-c", HOLD, "sh", C.which("rex"), "open", it.pr.url }) end

-- ------------------------------------------------------------------ answering agents
-- m on an agent: choose an answer to what it asks, or send it a message, without going to its pane. What to press is read
-- from its screen, and read again right before it is sent: if anything changed in between, nothing is sent. A screen that
-- is not exactly as expected counts as unreadable: better to send you to the pane than to hide a part of a question.
-- Its visible screen; the process that reports its status; since when that waits for an answer ("" if it does not say); and
-- when its status last changed. send(the same four) may return keys to type into it. The status is read before and after the
-- screen, so that the two belong together. What is left is the moment between the last look and the key: Rex has no call that
-- checks and types in one.
local function status_of(a)
  local p = rex.call("com.superlogical.terminal.process", { session_id = a.session_id, block_id = a.id })
  p = p and p.foreground or {}
  local replaced = (p.name or ""):find("^%.nfs")        -- its file was updated while it runs
  local st = rex.call("com.superlogical.terminal.program_status", { session_id = a.session_id, block_id = a.id })
  local who, since, last = nil, "", ""
  for _, x in ipairs(st and st.records or {}) do       -- the agent must be the program in front: Rex keeps the status of one that quit
    if x.owner and x.owner.pid == p.pid and (x.owner.name == p.name or replaced) then
      if (x.effective_app or x.app) == a.app then who = p.pid end
      if x.state == "blocked" and x.updated_at then since = since .. (x.id or "") .. " " .. tostring(x.updated_at) .. "\n" end
      if not x.id then last = tostring(x.updated_at) end
    end
  end
  return who, since, last
end
local function screen_of(self, a, send)
  local mine = rex.block(self.id)
  local ok, err = rex.call("session.attach", { session_id = a.session_id })
  if not ok then return nil, tostring(err) end
  local before, since_before = status_of(a)
  local r, why = rex.call("com.superlogical.terminal.format", { session_id = a.session_id, block_id = a.id,
    args = { format = "vt", trim = true, area = { from = { tag = "active", x = 0, y = 0 } } } })
  local out, who, since, last = r and (r.content or ""), nil, "", ""
  if out then
    who, since, last = status_of(a)
    if not who then out, why = nil, "the agent is not the program in front there"
    elseif who ~= before or since ~= since_before then out, why = nil, "it changed just now, look again" end
  end
  if out and send then
    local parts
    parts, why = send(out, who, since, last)
    out = nil
    if parts then
      out, why = rex.call("com.superlogical.terminal.input", { session_id = a.session_id, block_id = a.id, args = { parts = parts } })
    end
  end
  if mine and mine.session_id ~= a.session_id and not self.jumping then rex.call("session.detach", { session_id = a.session_id }) end
  if out then return out, who, since, last end
  return nil, tostring(why)
end

local function plain_rows(vt)
  local rows, raw = {}, {}
  vt = gaps(vt)
  for l in (vt:gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do
    raw[#raw + 1] = l
    rows[#rows + 1] = l:gsub("\27%][^\7\27]*\7", ""):gsub("\27%][^\7\27]*\27\\", ""):gsub("\27%[[%d;:?]*%a", ""):gsub("\27[()]%w", ""):gsub("\194\160", " "):gsub("%s+$", "")
  end
  return rows, raw
end
local function is_rule(l) return l ~= nil and l:find("^────────────────────") ~= nil end      -- from the first column: what a dialog shows is indented
local function marked(l)                             -- what follows the cursor, and which cursor
  for _, m in ipairs{ "❯", "›" } do
    local rest = l:match("^%s*" .. m .. "(.*)$")
    if rest then return rest, m end
  end
end

-- The question on a screen: { lead = the rows above the options, options = { text, ... }, print = to compare }, or nil, why.
local function question_on(vt, app)
  local rows = plain_rows(vt)
  local cur
  for i = #rows, 1, -1 do if marked(rows[i]) then cur = i; break end end      -- the cursor: on an option, or in the input box
  if not cur or not marked(rows[cur]):match("^%s*%d+%.%s") then return nil, "there is no list of answers on its screen" end
  local function option(l) local n, t = (marked(l) or l):match("^%s*(%d+)%.%s+(.+)$"); return tonumber(n), t end
  local first
  for i = cur, 1, -1 do if option(rows[i]) == 1 then first = i; break end end
  if not first then return nil, "its answers do not all fit on its screen" end

  -- where the question starts: below a line across the pane (Claude), or at its fixed first words (Codex). A command may
  -- contain those words too, so they count only once and only at their usual place.
  local top
  if app:find("codex", 1, true) then
    for i = 1, first - 1 do
      if rows[i]:find("Would you like to ", 1, true) then
        if top then return nil, "it is not clear where the question starts" end
        top = rows[i]:match("^  Would you like to ") and i or 0
      end
    end
    if top == 0 then return nil, "it is not clear where the question starts" end
  else for i = first - 1, 1, -1 do if is_rule(rows[i]) then top = i + 1; break end end end
  if not top then return nil, "the question does not fit on its screen" end
  local q = { lead = {}, options = {} }
  for i = top, first - 1 do if rows[i] ~= "" or #q.lead > 0 then q.lead[#q.lead + 1] = rows[i] end end
  while q.lead[#q.lead] == "" do q.lead[#q.lead] = nil end
  if #q.lead == 0 then return nil, "there is no question above its answers" end

  -- the answers, up to the line with the keys; without that line the last one may go on below the screen
  local open, on_one, ended = true, false, false
  for i = first, #rows do
    local n, t = option(rows[i])
    local keys = rows[i]:lower():find("esc to cancel", 1, true)
    if ended then if rows[i] ~= "" then return nil, "there is something below its question" end
    elseif keys and n == nil then ended = true
    elseif n == #q.options + 1 then q.options[n], open, on_one = t, true, on_one or i == cur
    elseif rows[i] == "" or is_rule(rows[i]) then open = false
    elseif open then q.options[#q.options] = q.options[#q.options] .. " " .. rows[i]:gsub("^%s+", "")
    else return nil, "its answers have parts I cannot place" end
  end
  if not ended then return nil, "its answers may go on below its screen" end
  if not on_one or #q.options < 2 or #q.options > 8 then return nil, "this kind of question needs its own pane" end
  for _, t in ipairs(q.options) do if t:match("^%[.-%]") then return nil, "this question takes several answers" end end
  q.print = table.concat(q.lead, "\n") .. "\n\1" .. table.concat(q.options, "\n")
  return q
end

-- Whether a row with its colors has text you typed; if not, what it suggests. A suggestion is dim, except for its first
-- letter under the cursor.
local function typed_text(raw)
  local dim, rev, pos, faint, under, seen = false, false, 1, 0, 0, {}
  while pos <= #raw do
    local codes, e = raw:match("^\27%[([%d;:]*)m()", pos)
    if codes then
      local list, skip = {}, 0
      for c in (codes == "" and "0" or codes):gmatch("[^;]+") do list[#list + 1] = c end
      for i, c in ipairs(list) do
        if skip > 0 then skip = skip - 1
        elseif c == "38" or c == "48" then skip = list[i + 1] == "5" and 2 or 4      -- a color, not attributes
        elseif c == "0" then dim, rev = false, false
        elseif c == "2" then dim = true
        elseif c == "22" then dim = false
        elseif c == "7" then rev = true
        elseif c == "27" then rev = false end
      end
      pos = e
    else
      local ch, after = raw:match("^([%z\1-\127\194-\244][\128-\191]*)()", pos)
      if not ch or ch == "\27" then return true end
      if ch ~= " " and ch ~= "\194\160" then
        if dim then faint = faint + 1 elseif rev then under = under + 1 else return true end
      end
      seen[#seen + 1] = ch == "\194\160" and " " or ch
      pos = after
    end
  end
  return under > 1 or under == 1 and faint == 0, (table.concat(seen):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

-- Whether a message can be typed: an input box that is there, empty, and the last thing on the screen but for a few
-- rows of status. A shell prompt is not one. Second: the message Claude suggests there, in dim text, if it does.
local NO_IDEA = { '^Try "', "^Press up to edit", "^Message @" }      -- dim too, but not a message to send
local function box_on(vt, app)
  local rows, raw = plain_rows(vt)
  local unsent = "there is unsent text in its input box"
  for i = #rows, 1, -1 do
    local rest, mark = marked(rows[i])
    if rest then
      local claude = is_rule(rows[i - 1])
      if not claude and not (app:find("codex", 1, true) and mark == "›" and rows[i]:sub(1, #mark) == mark) then break end
      if rest:match("^%s*%d+%.%s") and not is_rule(rows[i + 1]) then break end
      local last = i                                 -- a long suggestion goes on in the next rows
      while claude and rows[last + 1] and not is_rule(rows[last + 1]) do last = last + 1 end
      if last == #rows and claude or not claude and (rows[i + 1] or "") ~= "" then return nil, unsent end
      local typed, idea = typed_text(raw[i]:sub(select(2, raw[i]:find(mark, 1, true)) + 1) .. (last > i and " " .. table.concat(raw, " ", i + 1, last) or ""))
      if typed or last > i and idea == "" then return nil, unsent end
      for _, p in ipairs(NO_IDEA) do if idea:find(p) then idea = "" end end
      local below, blocks = 0, 0                     -- rows below the box, and how many groups they form
      for j = last + (claude and 2 or 1), #rows do
        if rows[j] ~= "" then below = below + 1; if j == last + 2 and claude or rows[j - 1] == "" then blocks = blocks + 1 end end
      end
      if not claude and blocks > 1 then return nil, unsent end
      if below > 8 then return nil, "something else is below its input box" end
      return true, claude and clean(idea) or ""      -- Codex only has a fixed text there
    end
  end
  return nil, "its input box is not on its screen"
end

local function answer(self, it, q, n)
  if self.answering then return end
  self.answering = true
  local ok, why = screen_of(self, it.agent, function(vt, who, since)
    local now = who == q.who and since ~= "" and since == q.since and question_on(vt, it.agent.app or "")      -- the time tells two prompts with the same words apart
    if not now or now.print ~= q.print then return nil, "the question changed, look again (m)" end
    return { { text = tostring(n) } }
  end)
  self.answering = nil
  self.msg = ok and ("answered %s: %d. %s"):format(it.name, n, clean(q.options[n])) or "nothing sent: " .. why
end

-- A message is written in a floating box (rex-say) over the bottom of the window; the agent's screen stays in view above
-- it. The box leaves the text in a file, and take_message sends it from here, so every check is made at that moment.
-- rex-say is the same box in OCaml (source: say/; needs dune and notty-community; dune build, then install src/say.exe as
-- rex-say). Without it, on a machine where it is not built, say.py does the job.
local REX_SAY = C.which("rex-say")
local SAY = REX_SAY:find("/", 1, true) and { REX_SAY } or { "/usr/bin/python3", "-I", C.HOME .. "/.config/rex/ide/say.py" }
local BOX = 11                                       -- rows of the box, with its frame
local function box_open(self)
  local b = self.state.saying
  if not b then return false end
  local pid = (C.slurp(b.dir .. "/pid") or ""):match("%d+")
  b.started = b.started or pid ~= nil
  if pid and C.slurp("/proc/" .. pid .. "/stat") or not b.started and os.time() - b.at < 15 then return true end      -- it may still be starting
  self.state.saying = nil
  self:redraw()
  return false
end

local function message(self, it, before, last, draft, idea)
  local sid, err = C.attach(self)
  if not sid then self.msg = tostring(err); return end
  if box_open(self) then
    local b = self.state.saying
    if not (b.block and rex.call("session.focus_block", { session_id = sid, block_id = b.block })) then self.msg = "a message box is already open"
    elseif draft then self.msg = "finish or close the open message first" end
    return
  end
  local a, v = it.agent, self.view
  local rows = v and v.h or self.full_h or 40
  local x = v and self.list_w and v.w and self.list_w / (self.list_w + v.w) or 0.06
  local box = draft and BOX + 5 or BOX
  local h = math.max(0.2, math.min(0.6, box / rows))
  local dir = ("/tmp/rex-cluster-%s/say-%s-%d"):format(C.USER, self.id:match("[^:]*$"), os.time())
  local about = (WAITS[a.what] or a.what) .. " for " .. C.ago(a.since) .. "  ·  \"" .. clean(a.name) .. "\""
  local file = dir:gsub("say%-", "about-", 1)      -- what it shows: anyone on this machine can read a command line
  local f = io.open(file, "w")
  if not f then self.msg = "could not write to /tmp"; return end
  f:write(table.concat({ it.name, about, it.ask or clean(a.text), idea or "", draft or "" }, "\n")); f:close()
  local argv = { unpack(SAY) }
  argv[#argv + 1], argv[#argv + 2] = dir, file
  local made
  made, err = rex.call("session.new_layer", { session_id = sid, bounds = { x + 0.01, 1 - h, 0.98 - x, h }, focus = true,
    layout = { block = { flavor = "com.superlogical.terminal.shell", label = "message", options = run_in(argv) } } })
  if not made then self.msg = "could not open the message box: " .. tostring(err); return end
  C.hand_over(sid, made)
  self.state.saying = { dir = dir, at = os.time(), who = before, last = a.what ~= "working" and last or nil, block = made.block_ids and made.block_ids[1], rows = rows >= 24 and box or 0,
    agent = { id = a.id, session_id = a.session_id, app = a.app, name = it.name } }
  self.scroll = 0
end

local function take_message(self)
  local b = self.state.saying
  if not b or self.taking or not box_open(self) then return end
  if not os.rename(b.dir .. "/send", b.dir .. "/taken") then return end      -- from here on the box waits for the answer
  self.taking = true
  local text = C.slurp(b.dir .. "/taken") or ""
  os.remove(b.dir .. "/taken")
  local ok, why = screen_of(self, b.agent, function(vt, who, _, last)
    if who ~= b.who then return nil, "another agent runs in that pane now" end
    if b.last and last ~= b.last then b.last = last; return nil, "it said more since; look, then enter again" end
    local fine, no = box_on(vt, b.agent.app or "")
    if not fine then return nil, no end
    return { { paste = text }, { key = "enter" } }
  end)
  if not ok and why:find("block not found", 1, true) then why = "its pane is gone" end
  local f = io.open(b.dir .. "/answer", "w")
  if f then f:write(ok and "ok" or why); f:close(); os.rename(b.dir .. "/answer", b.dir .. "/reply") end
  if ok then self.msg = "sent to " .. fit(clean(b.agent.name), 40) end
  self.taking = nil
  local it = current(self)
  if it then load_view(self, it, true) end
end

local function talk(self, it)
  if it.agent.id == self.id then return end
  local vt, who, since, last = screen_of(self, it.agent)
  if not vt then self.msg = "cannot answer here: " .. who; return end
  local q, why = question_on(vt, it.agent.app or "")
  if q and since == "" then self.msg = "Rex does not say that it waits for this answer; enter goes to its pane"; return end
  if q then
    q.who, q.since = who, since
    local m = { key = it.key, cur = 0, ask = q, title = "Answer " .. it.name }
    for i, t in ipairs(q.options) do
      if t:match("^Type something") or t:match("^Chat about") then m[i] = { t, "in its pane", function(it) jump(self, it.agent) end, anyway = true }
      else m[i] = { t, nil, function(it) answer(self, it, q, i) end } end
    end
    m[#m + 1] = { "go to its pane", nil, function(it) jump(self, it.agent) end, anyway = true }
    self.choice, self.single, self.scroll = m, true, 0
    return
  end
  local fine, no = box_on(vt, it.agent.app or "")
  if not fine then self.msg = (WAITS[it.agent.what] and why or no) .. "; enter goes to its pane"; return end
  message(self, it, who, last, nil, no)
end

-- A failed job, or a pull request with something in the way, goes to an agent as a draft in the message box.
local function can_hand(it) return it.failed or it.pr and it.way end
local function draft_of(self, it, boxed)
  local out = {}
  if it.pr then
    local x, a = it.pr, it.alert
    out[1] = ("Pull request #%d in %s (%s) needs work:"):format(x.number, x.repo, clean(x.title))
    if a.conflict then out[#out + 1] = "- it conflicts with its base branch" end
    for _, n in ipairs(a.failed) do out[#out + 1] = "- check failed: " .. clean(n) end
    for _, t in ipairs(a.threads) do out[#out + 1] = ("- open thread by %s at %s"):format(clean(t.who), clean(t.path) .. (t.line > 0 and ":" .. t.line or "")) end      -- not its text: that may be anyone's
    out[#out + 1] = "\nPlease fix this, and show me before you push."
    return table.concat(out, "\n")
  end
  local o, d = it.over, slot(self, it, "around").d or {}
  local r, e = obj(d.run), obj(d.error)
  local how = o.state == "TIMEOUT" and "hit its time limit" .. (r and " of " .. hm(seconds(r.limit)) or "") or o.state == "OUT_OF_MEMORY" and "ran out of memory after " .. hm(o.secs)
    or o.state == "FAILED" and "failed after " .. hm(o.secs) .. " with exit code " .. o.code:gsub(":0$", "") or (BAD[o.state] or o.state:lower()) .. " after " .. hm(o.secs)
  out[1] = ("Job %s (%s) %s."):format(o.id, clean(it.group.name), how)
  if r and o.state == "OUT_OF_MEMORY" then out[#out + 1] = "It asked for " .. r.asked .. (r.peak > 0 and "; the most Slurm saw it use was " .. mem_text(r.peak) or "") .. "." end
  if e and e.found then for i, l in ipairs(e.lines) do out[#out + 1] = (i == 1 and "Error: " or "  ") .. clean(l):gsub("^[Ee][Rr][Rr][Oo][Rr]: ", "") end end
  if d.exists == true then out[#out + 1] = "Log: " .. clean(boxed and str(d.inside) or d.log) end
  out[#out + 1] = "\nPlease find the cause and tell me the fix before you submit it again."
  return table.concat(out, "\n")
end
local function hand(self, it, to, boxed)
  local vt, who, _, last = screen_of(self, to.agent)
  if not vt then self.msg = "cannot write to " .. to.name .. ": " .. who; return end
  if question_on(vt, to.agent.app or "") then self.msg = to.name .. " is asking something; answer that first"; return end
  local fine, no = box_on(vt, to.agent.app or "")
  if not fine then self.msg = to.name .. ": " .. no; return end
  message(self, to, who, last, draft_of(self, it, boxed))
end
local function hand_over(self, it)
  local d = slot(self, it, "around")
  if it.failed and not d.d and not d.err then load_around(self, it); self.msg = "still reading its log; press m again in a moment"; return end
  local boxed, m = {}, { key = it.key, cur = 1, title = "Hand this to" }      -- boxed: agents in a container
  for _, l in pairs(self.panes or {}) do for _, b in ipairs(l) do boxed["agent " .. b.id] = true end end
  local have = {}
  local function add(x, more)
    if not x or have[x.key] or x.agent.id == self.id then return end
    have[x.key] = true
    m[#m + 1] = { x.name, more .. (STATE[x.agent.what] or x.agent.what), function(it) hand(self, it, x, boxed[x.key]) end }
  end
  local job = d.d and str(d.d.session_job) or it.by
  for _, b in ipairs(self.panes and self.panes[job or ""] or {}) do add(self.by_key["agent " .. b.id], "in the session that sent it  ·  ") end
  if it.project then for _, x in ipairs(self.items) do if x.agent and x.project == it.project then add(x, "") end end end
  if #m == 0 then self.msg = "no agent is open for " .. (it.project or "this"); return end
  self.choice, self.single = m, true
end

-- enter: straight there when there is one thing to do, otherwise a choice on the right side: { label, more, what to do }
local function open_item(self, it)
  if it.held then
    if self.errs.held or not self.slurm then self.msg = "the jobs waiting for approval could not be read; try again in a moment"; return end
    if not (C.slurp(it.held.dir .. "/approval") or ""):match("^pending%s") then self.msg = "this job is no longer waiting for approval"; load_held(self); load_jobs(self); return end
    local sid = C.attach(self)
    local list = sid and rex.call("session.list_blocks", { session_id = sid })
    for _, b in ipairs(list and list.blocks or {}) do
      if b.flavor == "com.loulou.cluster.approve" then self.msg = "the approval pane was already open and may show another job: check its number, n goes to the next" end
    end
    return approve.open(self, it.held.job)
  end
  if it.agent then return jump(self, it.agent) end
  local m = { key = it.key, cur = 1 }
  if it.pr then
    m.title = "Open #" .. it.pr.number .. " in"
    m[1] = { "gh dash", "floating pane, on this pull request (d)", function(it) gh_dash(self, it) end }
    m[2] = { "tuicr", "review the diff in a floating pane (t)", function(it) tuicr(self, it) end }
    m[3] = { "browser", "on your own computer (o)", function(it) browser(self, it) end }
  elseif it.cage and it.cage.lately then
    m = RE.menu(self, it, PROJECTS, OUT.node)
    if m then m[#m + 1] = { "log", "in a floating pane", function(it) open_log(self, it) end } end
    return
  elseif it.cage and it.cage.live then
    m.title = "Go into " .. it.name
    for _, b in ipairs(self.panes and self.panes[it.job or ""] or {}) do
      m[#m + 1] = { pane_name(self, b), "in Rex session " .. b.session, function(it) jump(self, b) end }
    end
    m[#m + 1] = { "new shell", "floating pane (s)", function(it) new_shell(self, it) end }
  else
    m.title = "Open"
    local dir = it.slurm and it.slurm.dir
    m[1] = { "log", "in a floating pane", function(it) open_log(self, it) end }
    if dir then m[2] = { "shell in its folder", dir, function(it) float(self, "shell", run_in(nil, dir)) end } end
  end
  self.choice, self.single = m, true
end

local function menu_key(self, k)
  local m = self.choice
  local n = tonumber(k)
  if k == "j" or k == "down" then m.cur = m.cur % #m + 1
  elseif k == "k" or k == "up" then m.cur = m.cur < 2 and #m or m.cur - 1
  elseif k == "enter" and not m[m.cur] then return                  -- an answer has to be picked first
  elseif (k == "enter" or n and m[n]) and m.ask and not m.seen and not m[n or m.cur].anyway then self.msg = "answer this one in its pane: it does not fit here in full"
  elseif k == "enter" or n and m[n] then self.choice = nil; local it = self.by_key[m.key]; if it then m[n or m.cur][3](it) end
  elseif k == "esc" or k == "q" then self.choice = nil end
end

local function move(self, d)
  local step, i, left = d > 0 and 1 or -1, self.cur, math.abs(d)
  while left > 0 do
    local j = i + step
    while self.rows[j] and not self.rows[j].it do j = j + step end
    if not self.rows[j] then break end
    i, left = j, left - 1
  end
  local r = self.rows[i]
  local was = self.rows[self.cur]
  if r and r.it then self.cur, self.sel, self.scroll, self.touched = i, r.it.key, 0, true end
  if was and was.like and was ~= r then rebuild(self) end      -- a folded line you leave shows its most urgent member again
  if step < 0 and i <= 3 then self.top = 0 end
end

local function section(self, d)
  local heads, here = {}, 1
  for i, r in ipairs(self.rows) do
    local nx = self.rows[i + 1]
    if r.head and nx and nx.it then heads[#heads + 1] = i; if i < self.cur then here = #heads end end
  end
  if #heads == 0 then return end
  self.cur = heads[(here - 1 + d) % #heads + 1]
  move(self, 1)
end

next_need = function(self)
  local all, at = {}, 0
  for _, r in ipairs(self.rows) do if r.it and r.it.need then all[#all + 1] = r.it end end
  for key in pairs(self.inside) do local it = self.by_key[key]; if it and it.need then all[#all + 1] = it end end
  table.sort(all, sooner)
  for i, it in ipairs(all) do if it.key == self.sel then at = i end end
  if #all == 0 then self.msg = "nothing is waiting for you" .. ((self.only or self.filter ~= "") and " in this part of the list" or "") else select_item(self, all[at % #all + 1].key) end
end

-- C and a: which finished jobs are listed. The line at the bottom says what each would do now.
function OUT.show(self, k)
  if k == "C" then                                   -- those that failed stay: they want a look
    self.state.hide_done = self.old or not self.state.hide_done
    self.old = false
    rebuild(self)
    self.msg = self.state.hide_done and "finished jobs are hidden, also new ones; failed ones stay. C shows them again" or "finished jobs are shown"
    return
  end
  self.old = not self.old
  if self.old then
    load_scan(self, "week")
    if not self.slurm then self.msg = "older jobs come from Slurm, which does not answer now" end
  end
  rebuild(self)
end

local function clear_job(self, it)
  if it.past then self.msg = "an older job, listed only while a shows them; a hides them again"; return end
  if it.ask then
    local k = know_of(self, it.agent)
    if not k or not k.said_id then return end        -- it is gone since the list was drawn
    local ok = set_cleared("ask " .. it.agent.id, { k.said_at, os.time(), k.said_id })
    rebuild(self)
    self.msg = "this question needs no answer; u brings it back" .. (ok and "" or " (could not be saved: it lasts until Rex restarts)")
    return
  end
  if it.stalled then
    local ok = set_cleared("stalled " .. it.sid, { it.stalled.since, os.time() })
    rebuild(self)
    self.msg = "no longer marked as stalled; u brings it back" .. (ok and "" or " (could not be saved: it lasts until Rex restarts)")
    return
  end
  if it.cage and it.cage.lately then
    local ok = set_cleared("cage " .. it.job, { it.cage.ended, os.time() })
    rebuild(self)
    self.msg = "cleared; u brings it back" .. (ok and "" or " (could not be saved: it lasts until Rex restarts)")
    return
  end
  if not it.over then self.msg = "c clears a finished job, the question of an agent, or the mark of a stalled job; this is none of them"; return end
  local ok = set_cleared(it.clear, not it.cleared and { it.group["end"], os.time() } or nil)
  rebuild(self)
  self.msg = it.cleared and "back in the list" or "cleared " .. clean(it.group.name) .. "; u brings it back"
  if not ok then self.msg = self.msg .. " (could not be saved: it lasts until Rex restarts)" end
end
local function unclear(self)                         -- the one cleared last, of those that would still be listed
  local key, at
  for name, p in pairs(self.ended or {}) do
    for _, g in ipairs(p.ended or {}) do
      local c = clear_list()[name .. "\t" .. g.name]
      if c and g["end"] <= c[1] and (not at or c[2] >= at) then key, at = name .. "\t" .. g.name, c[2] end
    end
  end
  local back
  for _, a in ipairs(self.agents or {}) do
    local c = clear_list()["ask " .. a.id]
    if c and (not at or c[2] >= at) and not asks(self, a) and asks(self, a, true) then key, at, back = "ask " .. a.id, c[2], a end
  end
  for id in pairs(self.recs or {}) do
    local c = clear_list()["cage " .. id]
    if c and (not at or c[2] >= at) then key, at, back = "cage " .. id, c[2], nil end
  end
  local job
  for _, it in ipairs(self.items) do
    local c = it.sid and not it.stalled and it.slurm.state == "RUNNING" and stalled_since(self, it.sid, true) and clear_list()["stalled " .. it.sid]
    if c and (not at or c[2] >= at) then key, at, job = "stalled " .. it.sid, c[2], it end
  end
  if job then
    set_cleared(key, nil); rebuild(self)
    self.msg = "marked as stalled again: " .. clean(job.name)
    return select_item(self, job.key)
  end
  if back then
    set_cleared(key, nil); rebuild(self)
    self.msg = "asks again: " .. (name_agents(self)[back.id] or {}).full
    return select_item(self, "agent " .. back.id)
  end
  if not key then self.msg = "nothing cleared to bring back"; return end
  set_cleared(key, nil)
  rebuild(self)
  self.msg = "back in the list: " .. clean(key:match("\t(.*)"))
  for _, it in ipairs(self.items) do
    if it.clear == key and not select_item(self, it.key) and it.hide then self.msg = "not cleared any more, but C still hides it: " .. clean(it.group.name) end
  end
end

local function next_project(self)
  local at = 0
  for i, p in ipairs(PROJECTS) do if p.name == self.only then at = i end end
  self.only = PROJECTS[at + 1] and PROJECTS[at + 1].name or nil
end

local function touch(self)                           -- read the right side soon, but not for every row passed on the way
  self.want = rex.time.monotonic() + 0.15
end

-- The details pane of a list block: open it beside the list, move the border, close it.
local function open_view(self)
  local sid, err = C.attach(self)
  local ok = sid
  if sid then
    local w = self.total or self.full_w or 200
    ok, err = rex.call("session.new_split", { session_id = sid, anchor_id = self.id, direction = "horizontal", side = "after", ratio = w < WIDE and 0.25 or list_width(self, w) / w, focus = false,      -- 80 columns may just mean: not on screen yet
      layout = { block = { flavor = "com.loulou.ide.details", label = "details", options = { list = self.id } } } })
  end
  if ok then C.hand_over(sid, ok) else self.msg = "could not open the details pane: " .. tostring(err) end      -- or it stays blank
end
local function close_view(self)
  local v = self.view
  self.view = nil
  if v then v:close() end
end
local function move_border(self, k)
  local sid, err = C.attach(self)
  local all = (self.list_w or 0) + (self.view.w or 0)
  if not sid or all < 80 then self.msg = err or "the window is too narrow to move the border"; return end
  local w = k == "=" and math.max(34, math.min(56, math.floor(all * 0.34))) or self.list_w + (k == ">" and 4 or -4)
  w = math.max(24, math.min(w, all - 40))
  local ok, why = rex.call("session.resize_pane", { session_id = sid, direction = "horizontal", before_block_id = self.id, after_block_id = self.view.id, ratio = w / all })
  if not ok then self.msg = "could not move the border: " .. tostring(why) end
end
local function quit(self)
  if self.pair then close_view(self) end
  self:close()
end

local function create(self)
  self.errs, self.items, self.rows, self.by_key, self.by_job, self.cache, self.logs, self.peak, self.tabs, self.back, self.links = {}, {}, {}, {}, {}, {}, {}, {}, {}, {}, {}
  self.know = {}
  self.held, self.filter, self.cur, self.scroll, self.results, self.log_wait = {}, "", 1, 0, {}, {}
  self.by_project = self.state.by_project
  self:set_title("Cluster IDE")
  C.tidy()
  self.host_mem = host_mem()
  OUT.load_version(self)
  self:every(0.2, function()
    if next(self.jobs_running or {}) then C.collect(self) end
    drain(self)
    take_message(self)
    if self.want and rex.time.monotonic() >= self.want then
      self.want = nil
      local it = current(self)
      if it and not self.hidden then load_view(self, it) end
    end
  end)
  self:every(1, function()
    if self.msg ~= self.msg_seen then self.msg_seen, self.msg_at = self.msg, os.time()
    elseif self.msg and os.time() - self.msg_at >= (self.msg == "refreshing..." and 2 or 8) then self.msg, self.msg_seen = nil, nil end
    rebuild(self)
    local it = current(self)
    if it and not self.want and not self.help and not self.hidden and not self.choice then load_view(self, it) end        -- logs and screens stay live
    self:redraw()
  end)
  self:every(5, function() load_agents(self) end)
  self:every(3, function() RE.tick(self) end)
  self:every(30, function() RE.load(self, start, CORRAL) end)
  self:every(10, function() load_jobs(self); load_held(self); load_know(self) end)
  self:every(15, function() load_cages(self); load_panes(self); self.host_mem = host_mem() end)
  self:every(30, function() load_mem(self); load_scan(self, "jobs"); if self.old then load_scan(self, "week") end end)
  self:every(60, function() load_prio(self) end)
  self:every(120, function() load_scan(self, "prs"); load_stalled(self) end)
  self:after(10, function() load_stalled(self) end)
  self:every(600, function() for k, s in pairs(self.cache) do if not s.busy and os.time() - (s.at or 0) > 600 then self.cache[k] = nil end end end)
  self:after(4, function() load_mem(self) end)
  load_all(self)
  rebuild(self)
end

go_to = function(self, key)                       -- a related item, also one that the filter hides
  if not select_item(self, key) then self.only, self.filter = nil, ""; rebuild(self); select_item(self, key) end
end

local function key(self, ev)                          -- true when it used the key
  local k = ev.text or ev.key
  if self.pop and self.pop.view ~= self and self.pop.view ~= self.view then self.pop = nil end      -- its pane was closed
  if self.pop then OUT.ACT.pop_key(self, k); return true end
  if k == "ctrl+c" then quit(self); return true end
  if self.typing then
    if k == "enter" then self.typing = false
    elseif k == "esc" then self.typing, self.filter = false, ""
    elseif k == "backspace" then self.filter = self.filter:gsub("[%z\1-\127\194-\244][\128-\191]*$", "")
    elseif ev.text then self.filter = self.filter .. ev.text end
    rebuild(self); touch(self)
    self:redraw()
    return true
  end
  self.msg = nil
  local on_it = current(self)
  if on_it then self.sel, self.touched = on_it.key, true end        -- from the first key on, the selection stays where it is
  if self.choice then
    local short = on_it and (on_it.pr and k:match("^[dto]$") or on_it.cage and k == "s")
    if not short then menu_key(self, k); self:redraw(); return true end
    self.choice = nil                                -- its shortcuts work with the menu open too
  end
  if self.help then                                  -- the list never waits for this page: what moves in it closes the page
    local by = ({ J = "j", K = "k", pgdn = "pgdn", pgup = "pgup", pagedown = "pagedown", pageup = "pageup" })[k]
    if by and U.MOVE[by] then self.help = self.help + U.MOVE[by]; self:redraw(); return true end
    self.help = nil
    if not ({ j = 1, k = 1, down = 1, up = 1, home = 1, ["end"] = 1, tab = 1, ["shift+tab"] = 1, n = 1 })[k] then self:redraw(); return true end
  elseif U.help_key(self, k) then self:redraw(); return true end
  local it = current(self)
  local half = 10
  local used = true
  if k == "q" then quit(self); return true
  elseif k == "j" or k == "down" then move(self, 1)
  elseif k == "k" or k == "up" then move(self, -1)
  elseif k == "home" then move(self, -1e6)
  elseif k == "end" or k == "G" then move(self, 1e6)
  elseif k == "tab" then section(self, 1)
  elseif k == "shift+tab" or k == "backtab" then section(self, -1)
  elseif k == "J" or k == "K" or k == "pagedown" or k == "pageup" then
    local down = k == "J" or k == "pagedown"
    local t = it and tab_of(self, it)
    if t == "log" or t == "screen" then down = not down end
    self.scroll = math.max(0, self.scroll + (down and 1 or -1) * (#k == 1 and 3 or half * 2))
  elseif (k == "h" or k == "left" or k == "l" or k == "right") and it then
    local n = #tabs_of(it)
    self.tabs[it.kind] = (tab_at(self, it) - 1 + ((k == "l" or k == "right") and 1 or -1)) % n + 1
    self.scroll = 0
  elseif k:match("^[1-9]$") then
    local key = self.links[tonumber(k)]
    if key then go_to(self, key) end
  elseif k == "0" then self.state.related = not self.state.related or nil
  elseif k == "b" or k == "backspace" then
    local key = table.remove(self.back)
    if key and select_item(self, key) then table.remove(self.back) end
  elseif k == "n" then next_need(self)
  elseif k == "v" and self.pair then
    if has_view(self) then close_view(self) else open_view(self) end
  elseif k == "v" then self.single = not self.single
  elseif (k == "<" or k == ">" or k == "=") and has_view(self) then move_border(self, k)
  elseif k == "<" or k == ">" then
    if self.total then
      local w = list_width(self, self.total) + (k == ">" and 4 or -4)
      self.state.split = math.max(24, math.min(w, self.total - 40)) / self.total
    else self.msg = "the pane is too narrow for list and details side by side; v switches between them" end
  elseif k == "=" then self.state.split = nil
  elseif k == "/" then self.typing = true
  elseif k == "esc" then if self.filter ~= "" then self.filter = "" elseif self.single then self.single = false else self.only = nil end; rebuild(self)
  elseif k == "p" then next_project(self); rebuild(self)
  elseif k == "g" then self.by_project = not self.by_project; self.state.by_project = self.by_project; self.top = 0; rebuild(self)
  elseif k == "e" then self.state.emojis = not self.state.emojis; rebuild(self)
  elseif k == "c" and it then clear_job(self, it)
  elseif k == "C" or k == "a" then OUT.show(self, k)
  elseif k == " " or k == "space" or k == "z" then FOLD.here(self)
  elseif k == "Z" then FOLD.all(self)
  elseif k == "L" then OUT.ask_login(self)
  elseif k == "R" and it and it.over and not it.cage then RE.again(self, it, start, float)
  elseif k == "R" and it then RE.menu(self, it, PROJECTS, OUT.node)
  elseif k == "x" and it then OUT.CANCEL.menu(self, it, { host = HOST_JOB, start = start, logins = OUT.logins, refresh = OUT.fresh })
  elseif k == "u" then unclear(self)
  elseif k == "r" then load_all(self, true); if it then load_view(self, it, true) end; self.msg = self.out and "asking Slurm again..." or "refreshing..."
  elseif k == "enter" and it then open_item(self, it)
  elseif k == "o" and it and it.pr then browser(self, it)
  elseif k == "o" and it and it.agent then OUT.look(self, it)
  elseif k == "d" and it and it.pr then gh_dash(self, it)
  elseif k == "t" and it and it.pr then tuicr(self, it)
  elseif (k == "d" or k == "t") and it then OUT.in_repo(self, it, k == "d" and "gh" or "diff")
  elseif k == "s" and it and it.cage then new_shell(self, it)
  elseif k == "m" and it then
    if it.agent then talk(self, it) elseif can_hand(it) then hand_over(self, it) else self.msg = "m writes to an agent: from an agent, a failed job, or a pull request with a problem" end
  elseif k == "S" and it then
    local dir
    for _, p in ipairs(PROJECTS) do if p.name == it.project then dir = p.paths[1] end end
    if dir then float(self, "shell", run_in(nil, dir)) else self.msg = "this belongs to no project" end
  else used = false end                              -- Rex looks for an action with it: one you gave this key, or one that says why not
  settle(self)
  touch(self)
  self:redraw()
  return used
end

OUT.key = key
OUT.ACT = require("ide.actions")
OUT.current = current
OUT.select = select_item
OUT.width = width
OUT.fit = fit
OUT.on = on
OUT.HEX = HEX
OUT.SEL = SEL
OUT.BAR = BAR
function OUT.same(self) return self end
function OUT.list_width(self) return list_width(self, self.total) end
function OUT.press(self, k) key(self, { key = k }) end

-- The mouse: a click moves the cursor in the list or in a menu, opens a tab or goes to a related item; the wheel moves the
-- cursor in the list and scrolls the details. A click on a key in the lines under the list presses that key; no other click
-- opens, sends or answers anything.
local function mouse(self, ev, view)                 -- view: the details pane, when it happened there
  if OUT.ACT.pop_mouse(OUT, self, view or self, ev) then return end
  if self.help then
    if ev.kind == "wheel" then
      if (ev.dy or 0) ~= 0 and (view or not has_view(self)) then return key(self, { key = ev.dy > 0 and "J" or "K" }) end
    elseif ev.kind == "press" and ev.button == "left" then
      self.help = nil
      if view or not has_view(self) then return self:redraw() end        -- the page was what you clicked on
    else return end
  end
  if ev.kind == "wheel" then
    local dy = ev.dy or 0
    if dy == 0 or self.choice then return end
    if self.typing then self.typing = false end      -- the filter stays
    local right = view or not has_view(self) and (self.total and ev.x > list_width(self, self.total) or not self.total and self.single)
    return key(self, { key = right and (dy > 0 and "J" or "K") or dy > 0 and "down" or "up" })
  end
  if ev.kind ~= "press" or ev.button ~= "left" then return end
  for _, s in ipairs((view or self).spots or {}) do
    if ev.x >= s[1] and ev.x <= s[3] and ev.y >= s[2] and ev.y <= s[4] then
      self.msg, self.typing = nil, false
      local it = current(self)
      s[5]()
      if current(self) ~= it then self.choice = nil end                   -- a menu never outlives the item it is about
      settle(self); touch(self)
      return self:redraw()
    end
  end
end

local MAIN = rex.block_type{
  name = "com.loulou.ide.main",
  title = "Cluster IDE (prototype)",
  description = "Slurm jobs, corral sessions, agents and pull requests in one list, with details beside it.",
  create = create,
  key = key,
  methods = OUT.ACT.methods(OUT, OUT.same),
  menu = OUT.ACT.menu(OUT, OUT.same),
  draw = function(self, f) draw(self, f); OUT.ACT.pop_draw(OUT, self, self, f) end,
}
MAIN.on.mouse = function(self, ev) mouse(self, ev) end

local LIST = rex.block_type{
  name = "com.loulou.ide.list",
  title = "Cluster IDE in two panes (prototype)",
  description = "The same, with the details in a pane of their own that it opens beside itself.",
  create = function(self)
    self.pair = true
    LISTS[self.id] = self
    local redraw = self.redraw                       -- what changes the list may change the details
    self.redraw = function(me) redraw(me); if me.view then me.view:redraw() end end
    create(self)
    self:every(0.2, function()
      if self.full_w and not self.state.opened then self.state.opened = true; open_view(self) end
    end)
  end,
  close = function(self) LISTS[self.id] = nil end,
  key = key,
  methods = OUT.ACT.methods(OUT, OUT.same),
  menu = OUT.ACT.menu(OUT, OUT.same),
  draw = function(self, f)
    if not has_view(self) then self.full_w = f.width end
    draw_left(self, f)
    OUT.ACT.pop_draw(OUT, self, self, f)
  end,
}
LIST.on.mouse = function(self, ev) mouse(self, ev) end

local DETAILS = rex.block_type{
  name = "com.loulou.ide.details",
  title = "Cluster IDE: details",
  description = "The details pane of the two-pane version. The list opens it.",
  options = { list = "string?" },
  create = function(self)
    self.options = self.options or {}
    self:set_title("Details")
    master(self)
    self:every(1, function() master(self); self:redraw() end)
  end,
  close = function(self)
    local m = LISTS[self.options.list or ""]
    if m and m.view == self then m.view = nil; m:redraw() end
  end,
  key = function(self, ev)
    local m, k = master(self), ev.text or ev.key
    if not m then if k == "q" or k == "ctrl+c" then self:close(); return true end return end
    return key(m, ev)                                -- every key does the same in both panes
  end,
  methods = OUT.ACT.methods(OUT, master),
  menu = OUT.ACT.menu(OUT, master),
  draw = function(self, f) draw_right(self, f); local m = master(self); if m then OUT.ACT.pop_draw(OUT, m, self, f) end end,
}
DETAILS.on.mouse = function(self, ev)
  local m = master(self)
  if m then mouse(m, ev, self) end
end
