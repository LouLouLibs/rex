-- Corral sessions that ended lately: listed for three days, and started again with your own last command (ended.py), in the
-- panes where they were. While a session runs, remember() writes down which Rex panes have a shell in it and which Claude
-- conversation each holds; that file outlives the session, this block and Rex.
--
-- A restart types into panes, so every step first looks at what runs there: a command only goes to a shell at its prompt,
-- and "claude --resume" only to a pane that is inside the new container.
local C = require("cluster.common")
local M = {}
local FILE = C.HOME .. "/.local/state/rex-cluster/cage-places.json"
local SHELLS = { zsh = true, bash = true, fish = true, sh = true }
local LONGEST = 6 * 3600                               -- a new job may wait in the queue
local TERM = "com.superlogical.terminal."

local function clean(s) return ((type(s) == "string" and s or ""):gsub("%c", " ")) end
local function slug(s) return (s:gsub("[^%w]", "-")) end

-- ------------------------------------------------------------------ what ran where
local places
local function saved()
  if not places then
    local ok, t = pcall(rex.json.decode, C.slurp(FILE) or "{}")
    places = ok and type(t) == "table" and t or {}
  end
  return places
end
-- The folder in which the conversation was started, which "claude --resume" wants; it may have moved on since.
local function started_in(k)
  local want, dir = (k.path or ""):match("/projects/([^/]+)/[^/]+$"), k.cwd
  while want and type(dir) == "string" and dir ~= "" do
    if slug(dir) == want then return dir end
    dir = dir:match("^(.*)/[^/]*$")
  end
end
function M.remember(self, know_of)
  local agent, all, changed = {}, saved(), false
  for _, a in ipairs(self.agents or {}) do agent[a.id] = a end
  for job, panes in pairs(self.panes or {}) do
    local was, now, sign = {}, { at = os.time(), panes = {} }, {}
    for _, p in ipairs(all[job] and all[job].panes or {}) do was[p.id] = p end
    for _, p in ipairs(panes) do
      local o, k = was[p.id] or {}, agent[p.id] and know_of(self, agent[p.id])
      local id = k and (k.path or ""):match("([%x-]+)%.jsonl$")
      local dir = id and started_in(k)
      local x = { id = p.id, session = p.session, session_id = p.session_id, tab = p.tab, claude = dir and id or o.claude, dir = dir or o.dir }
      now.panes[#now.panes + 1] = x
      sign[#sign + 1] = table.concat({ x.id, x.session or "", x.tab or "", x.claude or "", x.dir or "" }, "|")
    end
    now.sign = table.concat(sign, "\n")
    if not all[job] or all[job].sign ~= now.sign then all[job] = now; changed = true end
  end
  if not changed then return end
  for job, x in pairs(all) do if type(x) ~= "table" or os.time() - (tonumber(x.at) or 0) > 30 * 86400 then all[job] = nil end end
  local f = io.open(FILE .. ".new", "w")
  if not f then return end
  f:write(rex.json.encode(all)); f:close()
  os.rename(FILE .. ".new", FILE)
end

-- ------------------------------------------------------------------ the list
function M.load(self, start, corral)
  start(self, "ended sessions", { "nice", "/usr/bin/python3", "-I", C.HOME .. "/.config/rex/ide/ended.py", corral:match("^(.*)/bin/[^/]*$") .. "/share/atuin/history.db" }, function(out)
    local ok, d = pcall(rex.json.decode, out or "")
    if ok and type(d) == "table" then self.recs = d end
  end, 40)
end
-- The rows of corral ls, with what is known about those that ended; and those of which only the record is left, or known
-- while Slurm is silent. A session that runs again is not listed as ended.
function M.rows(self, cleared)
  local out, seen, live = {}, {}, {}
  local recs = self.recs or {}
  local function ended(r, rec)
    local c = cleared["cage " .. r.job]
    r.live, r.rec, r.ended = false, rec, tonumber(rec.ended) or tonumber(rec.touched)
    r.lately = rec.cmd and not c and true or nil
    r.cleared = c and true or nil
  end
  for _, r in ipairs(self.cages or {}) do
    local rec = r.job and recs[r.job]
    local x = {}
    for k, v in pairs(r) do x[k] = v end
    if rec and (rec.ended or not r.live) then ended(x, rec) end
    if x.live then live[x.PROJECT .. "\t" .. x.SESSION] = true end
    if r.job then seen[r.job] = true end
    out[#out + 1] = x
  end
  for job, rec in pairs(recs) do
    if not seen[job] and rec.ended then
      local x = { PROJECT = rec.project:match("[^/]*$"), SESSION = rec.session or "-", STATE = "ENDED", LEFT = "-", ELAPSED = "-", CPUS = "-", MEM = "-", job = job }
      ended(x, rec)
      out[#out + 1] = x
    end
  end
  for _, x in ipairs(out) do if x.lately and live[x.PROJECT .. "\t" .. x.SESSION] then x.lately = nil end end
  return out
end
function M.right(self, r)
  if self.restarts and self.restarts[r.job] then return "restarting" end
  return (r.rec.why or "ended") .. " " .. C.ago(r.ended)
end

-- ------------------------------------------------------------------ panes
local function with(self, sid, use)                    -- use the panes of a session, attached to it for as long as that takes
  local mine = rex.block(self.id)
  local ok, err = rex.call("session.attach", { session_id = sid })
  if not ok then return nil, err end
  local a, b = use()
  if mine and mine.session_id ~= sid and not self.jumping then rex.call("session.detach", { session_id = sid }) end
  return a, b
end
-- The job of the container that this command is a shell in: srun here, or ssh to a login node (on-login.sh). Second: corral's
-- folder of the session, for the latter; its job may not have started yet.
function M.job_of(args)
  local dir = args:match("^%S*ssh .*: corral%-state=(/[%w_./-]+) ;")
  if dir then return (C.slurp(dir .. "/job.id") or ""):match("^%s*(%d+)%s*$"), dir end
  return (args:match("^%S*srun .*%-%-jobid[ =](%d+) .*apptainer exec"))
end
local ON_LOGIN = C.HOME .. "/.config/rex/ide/on-login.sh"
function M.on_login(dir) return { "/bin/sh", ON_LOGIN, dir } end
-- How many shells the job of a session has had: each notes its folder in a file when it is at its prompt.
local SHELLS_IN = [[h=${1%/sessions/*}; s=${1#"$h"}; s=${s#/sessions/}; find "$h/home/.corral/shells${s:+-$s}" -type f -newer "$1/job.sh" | wc -l]]
local function shells_in(dir)
  local r = rex.exec({ "sh", "-c", SHELLS_IN, "sh", dir }, { timeout = 5 })
  return r and tonumber((r.stdout or ""):match("%d+")) or 0
end
-- "prompt": a shell waits for a command; the job number: inside a container; "busy": anything else; nil: the pane is gone.
local function state_of(sid, id)
  local p = rex.call(TERM .. "process", { session_id = sid, block_id = id })
  local f = p and p.foreground
  if not p then return nil end
  if not f or not p.child then return "busy" end
  if f.pid == p.child.pid and SHELLS[f.name or ""] then return "prompt", f.cwd end
  local args = (C.slurp(("/proc/%d/cmdline"):format(f.pid)) or ""):gsub("%z", " ")
  local job, dir = M.job_of(args)
  if dir then return "busy", nil, { job = job, dir = dir } end
  return job or "busy"
end
local function type_in(sid, id, text)
  return rex.call(TERM .. "input", { session_id = sid, block_id = id, args = { parts = { { key = "ctrl+u" }, { paste = text }, { key = "enter" } } } })
end
local function quote(s) return s:match("^[%w_./+-]+$") and s or "'" .. s:gsub("'", "'\\''") .. "'" end

-- The panes to bring back, the one that starts the session first: { id, session_id, session, tab, claude, dir }.
local function targets(self, it, projects)
  local rec, list, by_label = it.cage.rec, {}, {}
  for _, p in pairs(self.places or {}) do by_label[p.session] = p.session_id end
  local home
  for _, p in ipairs(projects) do if p.name == it.project and p.session then home = p.session end end
  local old = saved()[it.job]
  for _, p in ipairs(old and old.panes or {}) do list[#list + 1] = { id = p.id, session = p.session, session_id = p.session_id, tab = p.tab, claude = p.claude, dir = p.dir } end
  local exact, used = false, {}
  for _, t in ipairs(list) do if t.claude then exact = true; used[t.claude] = true end end
  -- a pane of which the conversation was not certain: the one in the folder that its tab is named after
  for _, t in ipairs(list) do
    for _, a in ipairs(rec.agents or {}) do
      if not t.claude and not used[a.id] and (t.tab or "") ~= "" and (a.cwd:match("worktree%.([^/]+)") or a.cwd:match("[^/]*$")):lower() == t.tab:lower() then
        t.claude, t.dir, exact = a.id, a.cwd, true
        used[a.id] = true
      end
    end
  end
  if not exact then                                  -- nothing written down: the folders that corral noted, one tab each
    for i, a in ipairs(rec.agents or {}) do
      local t = list[i] or { tab = a.cwd:match("worktree%.([^/]+)") or a.cwd:match("[^/]*$") }
      t.claude, t.dir = a.id, a.cwd
      list[i] = t
    end
  end
  if #list == 0 then list[1] = {} end
  if not list[1].id and type(rec.home) == "table" then list[1].id, list[1].session_id = rec.home[1], rec.home[2] end
  for _, t in ipairs(list) do
    local p = t.id and self.places and self.places[t.id]
    if p then t.session, t.session_id, t.tab = p.session, p.session_id, p.tab
    else                                             -- Rex was restarted or the pane closed: the tab of that name, else a new one
      t.id = nil
      t.session = by_label[t.session or ""] and t.session or home and by_label[home] and home or by_label[it.project or ""] and it.project or nil
      t.session_id = t.session and by_label[t.session]
      for _, q in pairs(self.places or {}) do if t.session_id and t.tab and t.tab ~= "" and q.session_id == t.session_id and q.tab == t.tab and not t.id then t.id = q.id end end
    end
  end
  return list
end
local function where(t) return (t.session or "this session") .. " › " .. (t.id and (t.tab ~= "" and t.tab or "its tab") or "new tab" .. ((t.tab or "") ~= "" and " " .. t.tab or "")) end

local function begin(self, it, list, resume, login)
  local rec = it.cage.rec
  self.restarts = self.restarts or {}
  if self.restarts[it.job] then self.msg = "it is being started already"; return end
  local job = { name = it.name, old = it.job, cmd = (login or "") .. rec.cmd, shell = rec.shell and (login or "") .. rec.shell, login = login and true, came = 0, cwd = rec.cwd, at = os.time(), panes = {} }
  local mine = rex.block(self.id)
  for i, t in ipairs(list) do
    if i == 1 or resume then
      job.panes[#job.panes + 1] = { id = t.id, session_id = t.session_id or mine and mine.session_id, tab = t.tab, claude = resume and t.claude or nil, dir = t.dir, step = "open" }
    end
  end
  self.restarts[it.job] = job
  self.msg = "starting " .. it.name .. (login and " through a login node" or "") .. " in " .. where(list[1])
end

-- One step for every pane of every restart. Called every few seconds; does nothing when none is going on.
function M.tick(self)
  if not self.restarts or not next(self.restarts) or self.ticking then return end
  self.ticking = true
  for key, job in pairs(self.restarts) do
    local stop, left = nil, 0
    if os.time() - job.at > LONGEST then stop = "gave up waiting for " .. job.name end
    for i, p in ipairs(job.panes) do
      if stop then break end
      local first = i == 1
      if p.step ~= "done" then left = left + 1 end
      -- through a login node one after the other: a new shell in there is only known by their number
      if p.step ~= "done" and (first or job.inside and (not job.login or job.panes[i - 1].step == "done")) then
        local _, err = with(self, p.session_id, function()
          local state, cwd, far
          if p.id then state, cwd, far = state_of(p.session_id, p.id) end
          if far and far.job and far.job ~= job.old then
            local n = p.step == "wait" and shells_in(far.dir)
            if not n or n > job.came then state, job.came = far.job, n or job.came end
          end
          if p.step == "open" then
            if state ~= "prompt" then                  -- gone, or you use it for something else: leave it alone
              local made, why = rex.call("session.new_window", { session_id = p.session_id, window_label = (p.tab or "") ~= "" and p.tab or nil, focus = false,
                layout = { block = { flavor = TERM .. "shell", label = "shell", options = { cwd = job.cwd } } } })
              if not made then return nil, why end
              C.hand_over(p.session_id, made)
              p.id = made.block_ids[1]
            end
            p.step, p.since = "prompt", os.time()
          elseif not state then p.step = "done"; if first and not job.inside then stop = "the pane that started " .. job.name .. " is gone" end
          elseif p.step == "prompt" then
            if state == "prompt" and os.time() - p.since >= 2 then
              local text = first and job.cmd or job.shell
              if cwd ~= job.cwd then text = "cd " .. quote(job.cwd) .. " && " .. text end
              local ok, why = type_in(p.session_id, p.id, text)
              if not ok then return nil, why end
              p.step, p.since = "wait", os.time()
            elseif os.time() - p.since > 60 then stop = "the pane for " .. job.name .. " has no prompt" end
          elseif p.step == "wait" then
            if tonumber(state) and state ~= job.old then
              if first then job.inside = state end
              p.step, p.since = "inside", os.time()
            elseif state == "prompt" and os.time() - p.since > 20 then
              p.step = "done"
              if first then stop = job.name .. " did not start; see its pane" end
            end
          elseif p.step == "inside" then
            if not p.claude then p.step = "done"
            elseif state == job.inside and os.time() - p.since >= 6 then      -- its shell needs a moment
              local ok, why = type_in(p.session_id, p.id, "cd " .. quote(p.dir) .. " && claude --resume " .. p.claude)
              if not ok then return nil, why end
              p.step = "done"
            elseif state ~= job.inside then p.step = "done" end
          end
          return true
        end)
        if err then stop = "could not restart " .. job.name .. ": " .. clean(tostring(err)) end
      end
    end
    if stop then self.msg = stop; self.restarts[key] = nil
    elseif left == 0 then
      self.restarts[key] = nil
      if job.login and self.out and self.ask_login then self.ask_login(self) end      -- its line in the list; Slurm here cannot tell
      self.msg = job.name .. " runs again as job " .. (job.inside or "?")
    end
  end
  self.ticking = nil
end

-- ------------------------------------------------------------------ a Slurm job, once more
-- The command as Slurm recorded it, in the folder it was given in, ready to be edited; only your enter submits it. Slurm
-- records it without its quotes, so one that would need them is not offered: "--wrap=a && b" would run b here.
local AGAIN = [[
printf '%s\n' "$2"
trap 'exit 130' INT
IFS= read -r -e -i "$1" -p '$ ' line && [ -n "$line" ] || exit 0
trap - INT
eval "$line"
printf '\npress enter to close\n'; IFS= read -r _]]
local LOOK = [[
cd "$1" 2>/dev/null || { echo folder; exit; }
[ -f "$2" ] || { echo script; exit; }
[ "$(stat -Lc %Y "$2")" -gt "$(date -d "$3" +%s)" ] && echo changed || echo same]]
local ALONE = {}                                       -- options without a value; after any other the next word is one
for w in ("parsable hold exclusive requeue no-requeue wait test-only quiet verbose overcommit oversubscribe contiguous spread-job"):gmatch("%S+") do ALONE["--" .. w] = true end
for w in ("H Q v W s O"):gmatch("%S") do ALONE["-" .. w] = true end
local function script_of(line)                         -- and whether another folder was asked for
  local value, moved = false, false
  for w in line:gsub("^%S+", "", 1):gmatch("%S+") do
    if value then value = false
    elseif w:sub(1, 1) ~= "-" then return w, moved
    elseif w ~= "-" then
      moved = moved or w:match("^%-D") ~= nil or w:match("^%-%-chdir") ~= nil
      value = not (ALONE[w] or w:find("=", 1, true) or w:match("^%-[^-]."))
    end
  end
end
local function short(m) return m and (m:gsub("^(%d+)%.?%d*([KMGT]).*$", "%1%2")) or "?" end
function M.again(self, it, start, float)
  local id = tostring(it.job):match("^%d+")
  if self.out then self.msg = "Slurm is silent here, so nothing can be submitted now"; return end
  if it.ran_cage then self.msg = "this ran a corral session: R starts it again from the Corral section"; return end
  local FORMAT = "--format=JobID,State,ReqCPUS,ReqMem,Timelimit,Submit,WorkDir,SubmitLine"
  local begun = start(self, "again " .. id, { "sacct", "-j", id, "-X", "-n", "-P", FORMAT }, function(out, err)
    local n, cpus, f = 0, 0, nil
    for l in (out or ""):gmatch("[^\n]+") do
      local x = { l:match("^([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|(.*)$") }
      if x[1] then n = n + 1; cpus = cpus + (tonumber(x[3]) or 0); f = f or x end
    end
    if not f then self.msg = "Slurm has no record of job " .. id .. (err and ": " .. clean(err) or ""); return end
    local dir, line = f[7], f[8]
    if line:find("/apptainer/", 1, true) and line:find("/microvm/", 1, true) then
      self.msg = line:find("--hold", 1, true) and "an agent submitted this through corral, for you to approve: ask an agent to do it again" .. (it.failed and " (m)" or "") or "this ran a corral session: R starts it again from the Corral section"
      return
    end
    if not line:match("^%S*sbatch%s") then self.msg = "Slurm did not record how job " .. id .. " was submitted"; return end
    local script, moved = script_of(line)
    if line:find("--wrap", 1, true) or not line:match("^[%w%s_./,:=@%%+%[%]~-]+$") or line:find("%c") then self.msg = "Slurm recorded its command without the quotes it needs, so it cannot be repeated safely from here"; return end
    if not script then self.msg = "its script was not a file, so there is nothing to submit again"; return end
    if moved and script:sub(1, 1) ~= "/" then self.msg = "where it was submitted from is not recorded, and its script is only named " .. script; return end
    start(self, "again look " .. id, { "sh", "-c", LOOK, "sh", dir, script, f[6] }, function(saw)
      saw = (saw or ""):match("%a+")
      if saw == "folder" then self.msg = "its folder is gone: " .. dir; return end
      if saw == "script" then self.msg = "its script is gone: " .. script; return end
      local t = { "Run again: " .. clean(it.name:gsub(" ×%d+$", "")) .. "  (job " .. id .. ", " .. f[2]:lower() .. ")",
        n > 1 and ("%d tasks, %d CPU in all, %s and %s each"):format(n, cpus, short(f[4]), f[5]) or ("%d CPU, %s, %s"):format(cpus, short(f[4]), f[5]) }
      if saw ~= "same" then t[#t + 1] = saw == "changed" and "! the script was changed after that job was submitted" or "! could not tell whether its script changed" end
      if line:find("%s%-d") or line:find("--dependency", 1, true) then t[#t + 1] = "! it waits for earlier jobs, which are over by now" end
      for _, j in ipairs(self.jobs or {}) do
        if j.name and j.name == (it.over and it.over.name or it.group and it.group.name) then t[#t + 1] = "! a job of this name is in the queue already"; break end
      end
      t[#t + 1] = ""; t[#t + 1] = "enter submits it, ctrl+c does not; you can edit it first"; t[#t + 1] = ""
      float(self, "run again " .. id, { shell = "none", command = { "bash", "-lic", AGAIN, "bash", line, table.concat(t, "\n") }, cwd = dir })
    end, 10)
  end, 20)
  self.msg = begun and "looking up how job " .. id .. " was submitted..." or "already looking that up"
end

-- ------------------------------------------------------------------ the choice
function M.menu(self, it, projects, node)
  local rec = it.cage and it.cage.rec
  if not it.cage then self.msg = "R is for a finished job or an ended corral session"; return end
  if it.cage.live then self.msg = "this session is still running; enter goes into it"; return end
  if not rec or not rec.cmd then self.msg = "how it was started is not known: no such command in your history, and its policy file changed since"; return end
  for _, o in ipairs(self.cages or {}) do
    if o.live and o.job ~= it.job and o.PROJECT == it.cage.PROJECT and o.SESSION == it.cage.SESSION then self.msg = "it runs again already, as job " .. (o.job or "?"); return end
  end
  if self.restarts and self.restarts[it.job] then self.msg = "it is being started already"; return end
  if not self.places then self.msg = "the Rex panes are still being read; try again in a moment"; return end
  local list = targets(self, it, projects)
  local n = 0
  for _, t in ipairs(list) do if t.claude and t.dir then n = n + 1 end end
  local size = rec.size or {}
  local mem = tonumber((size[2] or ""):match("^(%d+)M$"))
  local m = { key = it.key, cur = 1 }
  m.title = "Start again: " .. table.concat({ (size[1] or "?") .. " CPU", mem and math.floor(mem / 1000 + 0.5) .. "G" or size[2] or "?", size[3] or "?" }, " · ") .. (rec.unfenced and " · no network fence" or "")
  local login = self.out and rec.dir and quote(ON_LOGIN) .. " " .. quote(rec.dir) .. " " or nil      -- Slurm is silent here, not there
  local put = { "only write the command", "at the prompt in " .. where(list[1]) .. "; you press enter", function()
    local t = list[1]
    if not t.id then self.msg = "there is no pane for it; the command is in the details"; return end
    local ok, err = with(self, t.session_id, function()
      local state, cwd = state_of(t.session_id, t.id)
      if state ~= "prompt" then return nil, "something runs in that pane" end
      return rex.call(TERM .. "input", { session_id = t.session_id, block_id = t.id, args = { parts = { { key = "ctrl+u" }, { paste = (cwd ~= rec.cwd and "cd " .. quote(rec.cwd) .. " && " or "") .. (login or "") .. rec.cmd } } } })
    end)
    if ok then C.jump(self, { session_id = t.session_id, id = t.id }) else self.msg = "not written: " .. clean(tostring(err)) end
  end }
  if self.out and not login then m.title = "Slurm is silent on " .. node .. ", so nothing starts from here now"
  else
    if login then m.title = m.title .. " · through a login node" end
    if n > 0 then m[1] = { "start, and resume " .. (n == 1 and "its agent" or n .. " agents"), "in " .. where(list[1]) .. (n > 1 and " and " .. n - 1 .. " more" or ""), function() begin(self, it, list, true, login) end } end
    m[#m + 1] = { "start only", "in " .. where(list[1]), function() begin(self, it, list, false, login) end }
  end
  m[#m + 1] = put
  self.choice, self.single = m, true
  return m
end
-- What the details say about it.
function M.facts(self, it, projects)
  local rec = it.cage.rec
  local out = { { "ended", rec.why or "" }, { "command", rec.cmd or "not known" }, { "", rec.from == "history" and "your last one, from the history" or rec.from == "record" and "made from corral's record; your history has none" or "" } }
  for i, t in ipairs(targets(self, it, projects)) do out[#out + 1] = { i == 1 and "panes" or "", where(t) .. (t.claude and "  ·  resumes " .. t.claude:sub(1, 8) .. " in " .. clean(t.dir) or "") } end
  return out
end
return M
