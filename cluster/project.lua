-- One project on one screen: what happened since you last looked, what needs you, its jobs, agents, branches and
-- newest results. Which project: the one whose session the block is in. In any other session: one line per project.
--
--   rex block new com.loulou.cluster.project
--   rex block new com.loulou.cluster.project '{"project":"NAME"}'    that project, in any session
--
-- The projects are listed in ~/.config/rex-local/cluster.lua; see README.md. project-scan.py collects the data and
-- shares it between all blocks of this kind.

local C = require("cluster.common")
local U = require("cluster.ui")
local I = U.ICON
local approve = require("cluster.approve")
local PROJECTS = C.settings.projects or {}
local SCAN = C.HOME .. "/.config/rex/cluster/project-scan.py"
local EVERY = { jobs = 30, repos = 60, prs = 120, files = 1800 }     -- seconds
local LIMIT = { jobs = 25, repos = 90, prs = 60, files = 900 }       -- seconds before a scan is given up
local SHOW = 5                                                       -- rows of a section until a is pressed

local style = rex.tui.style
local S = {
  title = style{ bold = true, fg = "#ffaf5f" }, dim = style{ fg = "#767676" }, label = style{ bold = true, fg = "#87d7ff" },
  warn = style{ fg = "#ffaf00" }, danger = style{ bold = true, fg = "#ff5f5f" }, good = style{ fg = "#87d787" },
  busy = style{ fg = "#5fafff" }, plain = style{}, bold = style{ bold = true },
}
local WAITS = { permission = "asks for approval", question = "asks a question", auth = "needs a login", blocked = "waits for you" }
local BAD = { OUT_OF_MEMORY = "out of memory", TIMEOUT = "time limit", FAILED = "failed", NODE_FAIL = "node failed",
  PREEMPTED = "preempted", BOOT_FAIL = "node failed", DEADLINE = "deadline" }

-- ------------------------------------------------------------------ data
local function paths_json()
  local list = {}
  for _, p in ipairs(PROJECTS) do
    list[#list + 1] = { name = p.name, paths = p.paths, skip = p.skip and #p.skip > 0 and p.skip or nil }
  end
  return rex.json.encode(list)
end

local function scan(self, kind, force)
  C.run(self, kind, { "nice", "/usr/bin/python3", "-I", SCAN, kind .. (force and "!" or ""), paths_json() }, function(out, err)
    local ok, d = pcall(rex.json.decode, out or "")
    ok = ok and type(d) == "table" and d.projects
    self.errs[kind] = not ok and (err or "unreadable answer") or nil
    if ok then self.data[kind], self.at[kind] = d.projects, d.at end
  end, LIMIT[kind])
end

-- The project of the session this block is in, and the sessions by label.
local function find_project(self)
  local me = rex.block(self.id)
  local list = rex.call("session.list", {})
  self.sessions = {}
  local label
  for _, s in ipairs(list and list.sessions or {}) do
    self.sessions[s.label or ""] = s.session_id
    if me and s.session_id == me.session_id then label = s.label end
  end
  self.mine = nil
  for _, p in ipairs(PROJECTS) do
    if self.options.project and p.name == self.options.project or not self.options.project and label and p.session == label then self.mine = p end
  end
end

local function load_agents(self)
  find_project(self)
  C.agents(self, function(agents, err)
    self.errs.agents = err
    if agents then self.agents = agents end
  end)
end
local function load_held(self) approve.load(self, function() self.errs.held = self.held_err end) end

local function load_all(self, force)
  load_agents(self); load_held(self)
  for _, kind in ipairs{ "jobs", "repos", "prs", "files" } do scan(self, kind, force) end
end

-- ------------------------------------------------------------------ rows
-- A row: { mark, mark style, text, right = dim text at the right edge, what enter opens }
local function inside(p, dir)
  for _, root in ipairs(p.paths or {}) do if dir == root or dir:sub(1, #root + 1) == root .. "/" then return true end end
  return false
end
local function clean(s) return ((s or ""):gsub("%c", " ")) end
local function hm(secs)
  return secs < 60 and secs .. "s" or secs < 3600 and math.floor(secs / 60) .. "m" or ("%dh%02dm"):format(math.floor(secs / 3600), math.floor(secs % 3600 / 60))
end

local function job_row(g)
  local n_bad, why = 0, nil
  for state, n in pairs(g.bad) do n_bad = n_bad + n; why = why and why .. ", " .. (BAD[state] or state:lower()) or BAD[state] or state:lower() end
  local runs = g.ok + g.cancelled + n_bad
  -- A corral session that reached its time limit is no failure. Its log tells it apart: sacct keeps no comment here.
  local cage = (g.last.log or ""):match("/apptainer/.*job%-%d+%.log$")
  local pick = g.failed or g.last
  local text = g.name
  if runs == 1 then text = text .. (n_bad > 0 and " " .. (cage and "session ended: " or "") .. why or g.ok > 0 and " finished" or " was cancelled")
  else
    local parts = {}
    if n_bad > 0 then parts[#parts + 1] = n_bad .. (cage and " ended (" or " failed (") .. why .. ")" end
    if g.ok > 0 then parts[#parts + 1] = g.ok .. " finished" end
    if g.cancelled > 0 then parts[#parts + 1] = g.cancelled .. " cancelled" end
    text = text .. " ×" .. runs .. ": " .. table.concat(parts, ", ")
  end
  -- failed, but the newest run went well: not an alarm any more
  local fixed = n_bad > 0 and g.last.state == "COMPLETED"
  if fixed and runs > 1 then text = text .. "; the last one finished" end
  local mark, st = I.ok, S.good
  if n_bad > 0 and not cage then mark, st = fixed and I.ok or U.job_icon(g.failed.state), fixed and S.warn or S.danger
  elseif g.ok == 0 then mark, st = n_bad > 0 and I.idle or I.cancel, S.dim end
  return { mark, st, text, right = (runs == 1 and g.last.secs > 0 and hm(g.last.secs) .. " · " or "") .. C.ago(g.last["end"]), at = g.last["end"],
    alarm = n_bad > 0 and not cage and not fixed, job = pick.id, log = pick.log }
end

local CHECKS = { SUCCESS = { "checks ✓", S.good }, FAILURE = { "checks ✗", S.danger }, ERROR = { "checks ✗", S.danger }, PENDING = { "checks …", S.dim } }
local function pr_row(p, x, note)
  local many = #((p.prs or {}).repos or {}) > 1
  local c = CHECKS[x.checks]
  return { "#" .. x.number, S.label, (many and x.repo:match("[^/]*$") .. ": " or "") .. clean(x.title), note = note, tag = c and c[1], tag_style = c and c[2],
    right = C.ago(x.updated), pr = x, at = x.updated }
end

-- Everything known about project p, in sections.
local function collect(self, p)
  local jobs, prs = (self.data.jobs or {})[p.name], (self.data.prs or {})[p.name]
  local s = { news = {}, needs = {}, prs = {}, jobs = {}, agents = {}, repos = (self.data.repos or {})[p.name], files = (self.data.files or {})[p.name],
    since = jobs and jobs.since or os.time() - 86400, marked = jobs and jobs.marked, alarms = 0, reviews = 0, waiting = 0, held = 0, live = 0 }
  local ctx = { prs = prs }

  for _, h in ipairs(self.held or {}) do
    if inside(p, type(h.info.project) == "string" and h.info.project or "") then
      s.held = s.held + 1
      s.needs[#s.needs + 1] = { I.hold, S.danger, "approve job " .. h.name .. ": " .. clean(h.text), right = C.ago(h.since), held = h.job }
    end
  end
  for _, a in ipairs(self.agents or {}) do
    if a.where == p.session then
      if WAITS[a.what] then
        s.waiting = s.waiting + 1
        s.needs[#s.needs + 1] = { a.what == "question" and I.ask or a.what == "auth" and I.key or I.hold, S.danger, clean(a.name) .. " " .. WAITS[a.what] .. (a.text ~= "" and ": " .. clean(a.text) or ""), right = C.ago(a.since), pane = a }
      else
        local working = a.what == "working"
        s.agents[#s.agents + 1] = { working and I.run or a.what == "error" and I.fail or a.what == "done" and I.ok or I.idle, working and S.busy or a.what == "error" and S.warn or S.dim,
          clean(a.name) .. (a.tasks > 0 and (" (+%d in the background)"):format(a.tasks) or ""), note = a.what, right = C.ago(a.since), pane = a }
        if (a.what == "done" or a.what == "error") and a.since > s.since then
          s.news[#s.news + 1] = { a.what == "done" and I.ok or I.fail, a.what == "done" and S.good or S.warn, "agent " .. (a.what == "done" and "finished: " or "stopped with an error: ") .. clean(a.name),
            right = C.ago(a.since), at = a.since, pane = a }
        end
      end
    end
  end

  for _, g in ipairs(jobs and jobs.ended or {}) do
    local r = job_row(g)
    s.news[#s.news + 1] = r
    if r.alarm then s.alarms = s.alarms + 1 end
  end
  for _, j in ipairs(jobs and jobs.live or {}) do
    s.live = s.live + 1
    local run = j.state == "RUNNING"
    s.jobs[#s.jobs + 1] = { U.job_icon(j.state, j.why), run and S.busy or S.dim, j.name, note = run and "running " .. j.used .. ", " .. j.left .. " left" or j.state:lower() .. " (" .. j.why .. ")",
      right = j.cpus .. " CPU · " .. j.mem, job = j.id }
  end

  for _, x in ipairs(prs and prs.open or {}) do
    local new = x.created > s.since
    if new then
      local r = pr_row(ctx, x); r[1], r[2], r[3], r.at, r.right = I.new, S.label, "PR #" .. x.number .. " opened: " .. r[3], x.created, C.ago(x.created)
      s.news[#s.news + 1] = r
    end
    if x.draft then s.prs[#s.prs + 1] = pr_row(ctx, x, "draft")
    elseif x.review == "APPROVED" then s.prs[#s.prs + 1] = pr_row(ctx, x, "approved, not merged")
    elseif x.review == "CHANGES_REQUESTED" then s.prs[#s.prs + 1] = pr_row(ctx, x, "you asked for changes")
    elseif x.mine then s.prs[#s.prs + 1] = pr_row(ctx, x, "yours")
    else s.reviews = s.reviews + 1; s.needs[#s.needs + 1] = pr_row(ctx, x) end
  end
  for _, x in ipairs(prs and prs.closed or {}) do
    if x.closed > s.since then
      local r = pr_row(ctx, x)
      r[1], r[2], r[3], r.tag = x.state == "MERGED" and I.merged or I.cancel, x.state == "MERGED" and S.good or S.dim, "PR #" .. x.number .. (x.state == "MERGED" and " merged: " or " closed: ") .. r[3], nil
      r.at, r.right = x.closed, C.ago(x.closed)
      s.news[#s.news + 1] = r
    end
  end
  table.sort(s.news, function(a, b) if (a.alarm or false) ~= (b.alarm or false) then return a.alarm or false end return a.at > b.at end)
  return s
end

local function current(self) return self.view or self.mine end

-- All lines of the screen: { head = text, note = text }, { gap = true } or a row.
local function lines(self)
  local p = current(self)
  local out = {}
  local function section(key, title, note, rows, empty)
    if #out > 0 then out[#out + 1] = { gap = true } end
    out[#out + 1] = { head = title, note = note }
    if self.errs[key] then out[#out + 1] = { "⚠", S.warn, self.errs[key], text_style = S.warn, dead = true } end
    local n = self.all and #rows or #rows <= SHOW + 1 and #rows or SHOW
    for i = 1, n do rows[i].key = key .. " " .. (rows[i].job or rows[i].held or rows[i].pr and rows[i].pr.url or rows[i].file or rows[i].dir or rows[i][3]); out[#out + 1] = rows[i] end
    if n < #rows then out[#out + 1] = { "", S.dim, ("%d more"):format(#rows - n), text_style = S.dim, more = true, key = key .. " more" } end
    if #rows == 0 and not self.errs[key] and empty then out[#out + 1] = { "", S.dim, empty, text_style = S.dim, dead = true } end
  end

  if not p then
    for _, q in ipairs(PROJECTS) do
      local s = collect(self, q)
      local needs = {}
      if s.held > 0 then needs[#needs + 1] = I.hold .. " " .. s.held .. " to approve" end
      if s.waiting > 0 then needs[#needs + 1] = s.waiting .. " agent" .. (s.waiting == 1 and "" or "s") .. " waiting" end
      if s.reviews > 0 then needs[#needs + 1] = s.reviews .. " PR" .. (s.reviews == 1 and "" or "s") .. " to review" end
      local working = 0
      for _, a in ipairs(s.agents) do if a.note == "working" then working = working + 1 end end
      local live = {}
      if s.live > 0 then live[#live + 1] = s.live .. " job" .. (s.live == 1 and "" or "s") end
      if working > 0 then live[#live + 1] = working .. " agent" .. (working == 1 and "" or "s") end
      out[#out + 1] = { project = q, key = "project " .. q.name, needs = table.concat(needs, ", "), urgent = s.held + s.waiting > 0,
        news = #s.news, alarms = s.alarms, live = table.concat(live, ", ") }
    end
    return out
  end

  local s = collect(self, p)
  self.now = s
  section("jobs", s.marked and "Since you last cleared this" or "Last 24 hours", s.marked and "(" .. C.ago(s.since) .. " ago)" or nil, s.news, self.data.jobs and "Nothing new." or "Loading...")
  section("prs", "Needs you", nil, s.needs, self.data.prs and "Nothing." or "Loading...")
  if self.errs.held or self.errs.agents then
    out[#out + 1] = { "⚠", S.warn, self.errs.held and "held jobs: " .. self.errs.held or "agents: " .. self.errs.agents, text_style = S.warn, dead = true }
  end
  if #s.prs > 0 then section("otherprs", "Other pull requests", nil, s.prs) end
  if #s.jobs > 0 then section("live", "Jobs", nil, s.jobs) end
  if #s.agents > 0 then section("agents", "Agents", nil, s.agents) end

  local git = {}
  for _, r in ipairs(s.repos or {}) do
    local notes = {}
    if (r.changed or 0) > 0 then notes[1] = r.changed .. " changed file" .. (r.changed == 1 and "" or "s") end
    if r.sync and r.sync ~= "" then notes[#notes + 1] = r.sync end
    git[#git + 1] = { r.err and "⚠" or (r.changed or 0) > 0 and I.edit or "·", (r.err or (r.changed or 0) > 0) and S.warn or S.dim, r.name .. "  " .. (r.err or r.branch), note = table.concat(notes, ", "), dir = r.dir }
  end
  section("repos", "Git", nil, git, self.data.repos and "No checkout found." or "Loading...")

  local files = {}
  for _, f in ipairs(s.files and s.files.rows or {}) do
    files[#files + 1] = { "·", S.dim, f.name, right = (f.today > 1 and f.today .. " new today · " or "") .. C.ago(f.at), file = f.path, tail = true }
  end
  section("files", "Newest results", s.files and s.files.partial and "(some folders not searched)" or nil, files, self.data.files and "None in the last 30 days." or "Loading (the first search takes a few minutes)...")
  return out
end

-- ------------------------------------------------------------------ drawing
-- Cut text to w cells; from the front when the end matters, as in a path.
local function fit(text, w, front)
  if rex.text.width(text) <= w then return text end
  if w < 2 then return "" end
  local chars = {}
  for ch in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do chars[#chars + 1] = ch end
  local used, n = 1, 0
  local kept = {}
  while n < #chars do
    local ch = chars[front and #chars - n or n + 1]
    local cw = rex.text.width(ch)
    if used + cw > w then break end
    used, n = used + cw, n + 1
    if front then table.insert(kept, 1, ch) else kept[#kept + 1] = ch end
  end
  return front and "…" .. table.concat(kept) or table.concat(kept) .. "…"
end

local function pickable(l) return l.key and not l.dead end

-- Keep the cursor on the same row when the lines change under it; otherwise on the nearest one.
local function place(self)
  local n = #self.lines
  if not self.sel_key then self.cur = 1 end                 -- nothing chosen yet: the first row, also once more arrive
  for i, l in ipairs(self.lines) do if l.key and l.key == self.sel_key then self.cur = i; return end end
  self.cur = math.max(1, math.min(self.cur or 1, math.max(n, 1)))
  for d = 0, n do
    for _, i in ipairs{ self.cur + d, self.cur - d } do
      if self.lines[i] and pickable(self.lines[i]) then self.cur = i; return end
    end
  end
end

local function draw_overview(self, body)
  local name_w = 10
  for _, l in ipairs(self.lines) do name_w = math.max(name_w, rex.text.width(l.project.name)) end
  body:list{ items = self.lines, selected = self.cur, selected_style = style{ bg = "#444444" },
    columns = { { title = " Project", max_width = name_w + 1 }, { title = "Needs you", max_width = math.max(12, body.width - name_w - 37) }, { title = "New", max_width = 17 }, { title = "Running", max_width = 18 } },
    row = function(l)
      return { S.bold(" " .. l.project.name), l.needs ~= "" and (l.urgent and S.danger or S.warn)(l.needs) or S.dim("–"),
        l.alarms > 0 and S.danger(I.fail .. " " .. l.news .. " (" .. l.alarms .. " failed)") or l.news > 0 and tostring(l.news) or S.dim("–"), l.live ~= "" and S.busy(l.live) or S.dim("–") }
    end }
end

local HELP = {
  "Open", { "enter", "the log, pane, approval, file or project; a PR in tuicr" }, { "d", "a PR's description and comments" }, { "o", "a PR or file on your own computer" }, { "S", "a shell in the project folder" },
  { "g", "go to the project's session" },
  "News", { "c", "clear: news starts from now" }, { "u", "undo the last clear" },
  "View", { "a", "all rows, or the first few" }, { "v", "in the overview: show the project here" }, { "r", "refresh now" }, { "Esc", "back to the overview" },
  "Move", { "j/k", "down, up" }, { "PgUp/PgDn", "ten rows" }, { "home/end", "first, last" }, { "q", "close the block" },
}
U.legend(HELP, "hold", "ask", "key", "run", "queue", "ok", "fail", "time", "mem", "cancel", "idle", "new", "merged", "edit")

local function draw(self, f)
  if self.help then return U.draw_help(self, f, "Project", HELP) end
  local p = current(self)
  self.lines = lines(self)
  place(self)
  local x = f:print(2, 1, S.title("◆ " .. (p and p.name or "Projects")))
  if p then
    local s, parts = self.now, {}
    if s.held > 0 then parts[#parts + 1] = s.held .. " to approve" end
    if s.waiting > 0 then parts[#parts + 1] = s.waiting .. " waiting" end
    if s.reviews > 0 then parts[#parts + 1] = s.reviews .. " to review" end
    if s.alarms > 0 then parts[#parts + 1] = s.alarms .. " failed" end
    f:print(x + 2, 1, #parts > 0 and (s.held + s.waiting + s.alarms > 0 and S.danger or S.warn)(table.concat(parts, " · ")) or S.dim("nothing needs you"))
  end
  local _, rest = f:cut_top(2)
  local body, foot = rest:cut_bottom(2)
  if self.msg then foot:print(2, 1, S.warn(fit(self.msg, f.width - 3))) end
  local l = self.lines[self.cur]

  if #PROJECTS == 0 then
    for i, t in ipairs(U.wrap("No projects yet. List them in " .. C.HOME .. "/.config/rex-local/cluster.lua; the README shows how.", f.width - 4)) do body:print(2, i, t) end
    return U.keys(foot, 2, "", { "?", "all keys" }, { "q", "close" })
  end
  if not p then
    local errs = {}
    for k, e in pairs(self.errs) do errs[#errs + 1] = k .. ": " .. e end
    if #errs > 0 and not self.msg then foot:print(2, 1, S.warn(fit("⚠ " .. table.concat(errs, " · "), f.width - 3))) end
    draw_overview(self, body)
    return U.keys(foot, 2, "", { "enter", "go to its session" }, { "v", "show it here" }, { "r", "refresh" }, { "?", "all keys" }, { "q", "close" })
  end

  -- scroll so that the cursor stays in view, with the heading above the first row
  local h, n = body.height, #self.lines
  local top = self.top or 0
  if self.cur <= top + 1 then top = self.cur - 2 end
  if self.cur > top + h then top = self.cur - h end
  self.top = math.max(0, math.min(top, math.max(0, n - h)))
  for i = 1, math.min(h, n - self.top) do
    local r = self.lines[self.top + i]
    if r.head then
      local at = body:print(2, i, S.label(r.head))
      if r.note then body:print(at + 1, i, S.dim(r.note)) end
    elseif not r.gap then
      local on = self.top + i == self.cur
      if on then body:print(1, i, S.title("❯")) end
      local at = 3
      if r[1] ~= "" then at = body:print(3, i, r[2](r[1])) + 1 end
      local right = f.width
      if r.right then right = right - rex.text.width(r.right); if right > at then body:print(right, i, S.dim(r.right)) end; right = right - 2 end
      if r.tag and right - at > 40 then right = right - rex.text.width(r.tag); body:print(right, i, r.tag_style(r.tag)); right = right - 2 end
      local room = math.max(0, right - at)
      local note = r.note and r.note ~= "" and fit("  " .. r.note, math.max(0, room - math.min(rex.text.width(r[3]), math.floor(room * 0.6)))) or ""
      at = body:print(at, i, (on and S.bold or r.text_style or r.alarm and S.danger or S.plain)(fit(clean(r[3]), room - rex.text.width(note), r.tail)))
      if note ~= "" then body:print(at, i, S.dim(note)) end
    end
  end
  if self.top + h < n and not self.msg then foot:print(2, 1, S.dim(("%d more lines below"):format(n - self.top - h))) end
  local enter = l and (l.held and "review job" or l.log and "log" or l.job and "log" or l.pr and "review PR" or l.pane and "go to pane" or l.file and "view" or l.dir and "shell there" or l.more and "show all") or "open"
  local keys = { { "enter", enter } }
  if l and l.pr then keys[#keys + 1] = { "d", "description" } end
  if l and (l.pr or l.file) then keys[#keys + 1] = { "o", l.pr and "browser" or "open on your computer" } end
  keys[#keys + 1] = { "c", "clear news" }
  if self.view then keys[#keys + 1] = { "Esc", "overview" } end
  keys[#keys + 1] = { "?", "all keys" }; keys[#keys + 1] = { "q", "close" }
  U.keys(foot, 2, "", unpack(keys))
end

-- ------------------------------------------------------------------ actions
-- A floating pane over the window of this block; a command's pane closes when it ends.
local function float(self, label, block)
  local sid, err = C.attach(self)
  local ok = sid
  if sid then
    block.label = label
    ok, err = rex.call("session.new_layer", { session_id = sid, bounds = { 0.06, 0.05, 0.88, 0.9 }, focus = true, layout = { block = block } })
  end
  if ok then C.hand_over(sid, ok) else self.msg = "could not open a pane: " .. tostring(err) end
end
local function run_in(argv, cwd)
  return { flavor = "com.superlogical.terminal.shell", options = { shell = argv and "none" or nil, command = argv, cwd = cwd or C.HOME,
    env = argv and { PATH = C.PATH, COLORTERM = "truecolor" } or nil } }
end

local function open_log(self, id, path)
  if not path or path == "" then self.msg = "no log file known for job " .. id; return end
  local f = io.open(path, "r")
  if not f then self.msg = "the log does not exist yet, or was cleaned up: " .. path; return end
  f:close()
  local lnav = C.which("lnav")
  float(self, "log " .. id, run_in(lnav ~= "lnav" and { lnav, path } or { "less", "-R", "+G", path }))
end

local function show(self, p) self.view, self.top, self.sel_key, self.cur = p, 0, nil, 1 end

local PAGER = [[GH_FORCE_TTY=100% "$1" pr view "$2" --repo "$3" --comments 2>&1 | less -R]]
local function read_pr(self, pr)
  float(self, "PR " .. pr.number, run_in{ "sh", "-c", PAGER, "sh", C.which("gh"), tostring(pr.number), pr.repo })
end
-- tuicr fetches the pull request itself, so no checkout is needed or switched. An error stays on screen.
local REVIEW = [["$1" pr "$2" || { echo; echo "press enter to close"; read -r _; }]]
local function review_pr(self, pr)
  local tuicr = C.which("tuicr")
  if tuicr == "tuicr" then return read_pr(self, pr) end
  float(self, "tuicr #" .. pr.number, run_in{ "sh", "-c", REVIEW, "sh", tuicr, pr.repo .. "#" .. pr.number })
end

local function open_row(self, l)
  if not l then return end
  if l.project then
    local sid = l.project.session and self.sessions[l.project.session]
    if sid then C.jump(self, { session_id = sid }) else show(self, l.project) end
  elseif l.held then approve.open(self, l.held)
  elseif l.log then open_log(self, l.job, l.log)
  elseif l.job then
    C.run(self, "log " .. l.job, { "scontrol", "show", "job", l.job }, function(out, err)
      if out then open_log(self, l.job, out:match("StdOut=([^\n]+)")) else self.msg = err end
    end)
  elseif l.pr then review_pr(self, l.pr)
  elseif l.pane then C.jump(self, l.pane)
  elseif l.file then float(self, l.file:match("[^/]*$"), { flavor = "com.superlogical.viewer.file", options = { path = l.file } })
  elseif l.dir then float(self, l.dir:match("[^/]*$"), run_in(nil, l.dir))
  elseif l.more then self.all = true end
end

local function mark(self, p, kind)
  C.run(self, "mark", { "/usr/bin/python3", "-I", SCAN, kind, "[]", p.name }, function(out, err)
    self.msg = err or kind == "seen" and "cleared; u brings it back" or "brought the news back"
    scan(self, "jobs")
  end)
end

local function move(self, d)
  local step, i, left = d > 0 and 1 or -1, self.cur, math.abs(d)
  while left > 0 do
    local j = i + step
    while self.lines[j] and not pickable(self.lines[j]) do j = j + step end
    if not self.lines[j] then break end
    i, left = j, left - 1
  end
  self.cur, self.sel_key = i, self.lines[i] and self.lines[i].key
  if step < 0 and i <= 2 then self.top = 0 end
end

rex.block_type{
  name = "com.loulou.cluster.project",
  title = "Project",
  description = "One project: news, what needs you, jobs, agents, branches and newest results. All projects in a session that is none.",
  options = { project = "string?" },
  create = function(self)
    self.options = self.options or {}
    self.data, self.errs, self.at, self.lines, self.sessions, self.held, self.agents, self.cur = {}, {}, {}, {}, {}, {}, {}, 1
    self:set_title("Project")
    find_project(self)
    self:set_title(self.mine and self.mine.name or "Projects")
    if #PROJECTS == 0 then return end
    self:every(0.2, function() if next(self.jobs_running or {}) then C.collect(self) end end)
    self:every(10, function() load_agents(self); load_held(self) end)
    for kind, secs in pairs(EVERY) do self:every(secs, function() scan(self, kind) end) end
    load_all(self)
  end,
  key = function(self, ev)
    local k = ev.text or ev.key
    if k == "ctrl+c" or k == "q" and not self.help then return self:close() end
    if U.help_key(self, k) then return self:redraw() end
    self.msg = nil
    local l, p = self.lines[self.cur], current(self)
    if l and not pickable(l) then l = nil end
    if U.MOVE[k] then move(self, U.MOVE[k])
    elseif k == "enter" then open_row(self, l)
    elseif k == "v" and l and l.project then show(self, l.project)
    elseif k == "esc" then
      if self.view then self.sel_key = "project " .. self.view.name; self.view, self.top = nil, 0 end
    elseif k == "a" then self.all = not self.all
    elseif k == "r" then self.msg = "refreshing..."; load_all(self, true)
    elseif k == "d" and l and l.pr then read_pr(self, l.pr)
    elseif k == "o" and l and (l.pr or l.file) then
      float(self, "open", run_in{ "sh", "-c", [["$1" open "$2" || { echo; echo "press enter to close"; read -r _; }]], "sh", C.which("rex"), l.pr and l.pr.url or l.file })
    elseif k == "c" and p then mark(self, p, "seen")
    elseif k == "u" and p then mark(self, p, "unseen")
    elseif k == "S" and (p or l and l.project) then float(self, "shell", run_in(nil, (p or l.project).paths[1]))
    elseif k == "g" and (p or l and l.project) then
      local q = p or l.project
      local sid = q.session and self.sessions[q.session]
      if sid then C.jump(self, { session_id = sid }) else self.msg = "no open session belongs to " .. q.name end
    end
    self:redraw()
  end,
  draw = draw,
}
