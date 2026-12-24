-- Slurm jobs that a corral session wants approved: the list of them, and the floating pane that decides.
-- Opened with b in the corral block, or enter/n in the agents block. It never opens by itself, because it would take
-- the keyboard from whatever you were typing, and a stray y would approve a job.

local C = require("cluster.common")
local U = require("cluster.ui")
local M = {}
local NAME = "com.loulou.cluster.approve"
local CORRAL = C.which("corral")
local CAGES = C.HOME .. "/.local/state/microvm/cages"
local EVERY = 5

local style = rex.tui.style
local S = { dim = style{ fg = "#767676" }, label = style{ bold = true, fg = "#87d7ff" }, warn = style{ fg = "#ffaf00" },
  danger = style{ bold = true, fg = "#ff5f5f" }, good = style{ bold = true, fg = "#87d787" } }

-- ------------------------------------------------------------------ the list
-- corral writes jobs/<n>/approval with "pending" and the reason. squeue is only asked when there is one, to drop
-- jobs that were cancelled meanwhile; if it does not answer, the last list stays, but nothing can be decided from it.
local HELD = [[
ids=
for c in "$1"/*; do
  [ -f "$c" ] || continue
  s=$(head -n 1 "$c")
  for f in "$s"/slurm/jobs/*/approval; do
    [ -f "$f" ] || continue
    { read -r w; read -r why; } < "$f"
    [ "$w" = pending ] || continue
    d=${f%/approval}; id=$(cat "$d/job.id")
    printf 'H\t%s\t%s\t%s\t%s\t%s\n' "$id" "$(stat -c %Y "$f")" "$s" "$d" "$why"
    ids=$ids,$id
  done
done
[ -z "$ids" ] || squeue --me -h -t PD -o 'Q	%A	%C	%m	%l	%j'
]]
-- Fill self.held and self.held_err, then call after().
function M.load(self, after)
  C.run(self, "held", { "sh", "-c", HELD, "sh", CAGES }, function(out, err)
    self.held_err = err
    if out then
      local queue, held = {}, {}
      for line in out:gmatch("[^\n]+") do
        local id, cpus, mem, time, name = line:match("^Q\t(%d+)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t(.*)$")
        if id then queue[id] = { size = cpus .. " CPUs, " .. mem .. ", up to " .. time, name = name } end
      end
      for line in out:gmatch("[^\n]+") do
        local id, t, s, dir, why = line:match("^H\t(%d+)\t(%d+)\t([^\t]*)\t([^\t]*)\t(.*)$")
        if id and queue[id] then
          local ok, info = pcall(rex.json.decode, C.slurp(s .. "/session.json") or "")
          info = ok and type(info) == "table" and info or {}
          held[#held + 1] = { id = "job " .. id, job = id, what = "held", since = tonumber(t), state_dir = s, dir = dir, info = info, tasks = 0,
            by = (C.slurp(s .. "/job.id") or ""):match("%d+"),          -- the job of the session that asks
            where = type(info.session) == "string" and info.session or (info.project or s):match("[^/]*$"),
            name = queue[id].name .. " (" .. id .. ")", text = why, size = queue[id].size }
        end
      end
      table.sort(held, function(a, b) if a.since ~= b.since then return a.since < b.since end return a.job < b.job end)
      self.held = held
    end
    after()
  end)
end

-- Open the floating pane over the window of this block, on this job (or the one that has waited longest).
-- There is only ever one: if it is already open in this session, go to it.
function M.open(self, job)
  local sid, err = C.attach(self)
  if not sid then self.msg = tostring(err); return end
  local window
  local list = rex.call("session.list_blocks", { session_id = sid })
  for _, b in ipairs(list and list.blocks or {}) do
    if b.flavor == NAME and rex.call("session.focus_block", { session_id = sid, block_id = b.block_id }) then return end
    if b.block_id == self.id then window = b.window_id end
  end
  local ok
  ok, err = rex.call("session.new_layer", { session_id = sid, window_id = window, bounds = { 0.1, 0.08, 0.8, 0.84 }, focus = true,
    layout = { block = { flavor = NAME, label = "approve", options = { job = job } } } })
  if ok then C.hand_over(sid, ok) else self.msg = "could not open the approval pane: " .. tostring(err) end
end

-- ------------------------------------------------------------------ deciding
local function show(self, r)
  local script = C.slurp(r.dir .. "/script")
  local all = {}
  for l in ((script or ""):gsub("\n+$", "") .. "\n"):gmatch("([^\n]*)\n") do all[#all + 1] = (l:gsub("\t", "    "):gsub("%c", "?")) end
  self.ask, self.result = { job = r.job, row = r, script = script, lines = all, top = 0 }, nil
end

-- Is this still the request that is on screen?
local function changed(self, a)
  if self.held_err then return "the queue could not be read (" .. self.held_err .. "); try again in a moment" end
  local d = a.row.dir
  if not (C.slurp(d .. "/approval") or ""):match("^pending%s") then return "job " .. a.job .. " is no longer waiting" end
  if (C.slurp(d .. "/job.id") or ""):match("%d+") ~= a.job then return "this request now belongs to another job; open it again" end
  if C.slurp(d .. "/script") ~= a.script then return "the script changed since you opened it; open it again" end
end

-- corral wants a policy file. The project's own may have been edited since the session started, so use the policy
-- the session was started with: it keeps that as JSON, with every import resolved.
local DECIDE = [[
corral=$1 verb=$2 id=$3 state=$4 project=$5 session=$6
json=$state/etc/microvm-loaded.json
[ -r "$json" ] || { echo "the session kept no copy of its policy; use: corral ls, then b" >&2; exit 1; }
cd "$project" || exit
tmp=$(mktemp -d) || exit
trap 'rm -rf "$tmp"' EXIT
printf 'import "%s"\n' "$json" > "$tmp/policy.ncl"
if [ -n "$session" ]; then "$corral" apptainer --policy "$tmp/policy.ncl" --project "$project" --session "$session" slurm "$verb" "$id"
else "$corral" apptainer --policy "$tmp/policy.ncl" --project "$project" slurm "$verb" "$id"; fi
]]

local loaded
local function decide(self, verb)
  local a, r = self.ask, self.ask.row
  local why = changed(self, a)
  self.ask = nil                               -- never straight on to the next job: a second y would decide that one too
  if why then self.result = { bad = true, text = "Not done: " .. why }; return end
  self.result = { busy = true, text = (verb == "approve" and "Approving" or "Denying") .. " job " .. a.job .. "..." }
  C.run(self, "decide", { "sh", "-c", DECIDE, "sh", CORRAL, verb, a.job, r.state_dir, r.info.project or "/nowhere",
    type(r.info.session) == "string" and r.info.session or "" }, function(out, err)
    self.result = out and { text = (verb == "approve" and "Approved" or "Denied and cancelled") .. " job " .. r.name }
      or { bad = true, text = "Not done: " .. err }
    self.decided = out ~= nil
    M.load(self, function() loaded(self) end)
  end, 40)
end

local function next_job(self)
  self.decided = false
  if #self.held == 0 then self.ask = nil; return end
  local at = 0
  for i, r in ipairs(self.held) do if r.job == self.last then at = i end end
  local r = self.held[at % #self.held + 1]
  self.last = r.job
  show(self, r)
end

loaded = function(self)
  if self.decided and not self.ask and #self.held == 0 and not self.held_err then     -- that was the last one
    self.decided = false
    self:after(2, function() if not self.ask then self:close() end end)
  end
  if self.ask then
    local still = false
    for _, r in ipairs(self.held) do if r.job == self.ask.job then still = true end end
    if not still then self.result, self.ask = { bad = true, text = "Job " .. self.ask.job .. " is no longer waiting" }, nil end
  elseif not self.first_done and not self.held_err then
    self.first_done = true
    for _, r in ipairs(self.held) do if r.job == self.options.job then self.last = r.job; show(self, r) end end
    if not self.ask then next_job(self) end
  end
end

-- ------------------------------------------------------------------ drawing
local function draw(self, f)
  local _, rest = f:cut_top(5)
  local body, foot = rest:cut_bottom(2)
  local a = self.ask
  if not a then
    local r = self.result
    f:print(2, 1, S.label("Jobs waiting for approval"))
    if r then
      for i, l in ipairs(U.wrap(r.text, f.width - 4)) do f:print(2, 2 + i, (r.bad and S.danger or r.busy and S.dim or S.good)(l)) end
    else f:print(2, 3, S.dim(self.held_err or self.first_done and "No job is waiting for approval." or "Loading...")) end
    if r and r.busy then return end
    if #self.held > 0 then U.keys(foot, 2, "", { "n", "next job (" .. #self.held .. " waiting)" }, { "q", "close" }) else U.keys(foot, 2, "", { "q", "close" }) end
    return
  end
  local r = a.row
  local x = f:print(2, 1, S.danger("Approve job " .. r.job .. "?"))
  if #self.held > 1 then
    local at = 1
    for i, h in ipairs(self.held) do if h.job == r.job then at = i end end
    f:print(x + 2, 1, S.dim(at .. " of " .. #self.held))
  end
  f:print(2, 2, S.label(r.name))
  f:print(2, 3, S.dim("from corral session " .. r.where .. "  ·  " .. r.size))
  if self.held_err then f:print(2, 4, S.danger("the queue cannot be read now: " .. self.held_err)) end
  local width = f.width - 4
  if a.width ~= width then                      -- wrap, so nothing hides past the right edge
    a.width, a.shown = width, {}
    for _, l in ipairs(U.wrap((r.text:gsub("%c", " ")), width)) do a.shown[#a.shown + 1] = { l, S.warn } end
    a.shown[#a.shown + 1] = { "" }
    if not a.script then a.shown[#a.shown + 1] = { "corral kept no copy of the script, so you cannot see what it would run", S.danger } end
    for _, l in ipairs(a.script and a.lines or {}) do
      local w = U.wrap(l, width - 2)
      if #w == 0 then w = { "" } end
      for i, s in ipairs(w) do a.shown[#a.shown + 1] = { (i > 1 and "↪ " or "") .. s } end
    end
  end
  a.top = math.max(0, math.min(a.top, #a.shown - body.height))
  for i = 1, math.min(body.height, #a.shown - a.top) do
    local l = a.shown[a.top + i]
    body:print(2, i, l[2] and l[2](l[1]) or l[1])
  end
  if a.top + body.height < #a.shown then foot:print(2, 1, S.warn(("%d more lines below (j)"):format(#a.shown - a.top - body.height))) end
  local keys = { { "y", "approve" }, { "D", "deny (cancels it)" }, { "j/k", "scroll" } }
  if #self.held > 1 then keys[#keys + 1] = { "n", "next" } end
  keys[#keys + 1] = { "Esc/q", "decide later" }
  U.keys(foot, 2, "", unpack(keys))
end

rex.block_type{
  name = NAME,
  title = "Approve jobs",
  description = "Slurm jobs that a corral session wants approved.",
  options = { job = "string?" },
  create = function(self)
    self.options, self.held = self.options or {}, {}
    self:set_title("Approve jobs")
    self:every(0.2, function() if next(self.jobs_running or {}) then C.collect(self) end end)
    self:every(EVERY, function() M.load(self, function() loaded(self) end) end)
    M.load(self, function() loaded(self) end)
  end,
  key = function(self, ev)
    local k = ev.text or ev.key
    if k == "q" or k == "esc" or k == "ctrl+c" then return self:close() end
    if self.result and self.result.busy then return end
    if k == "n" then next_job(self)
    elseif self.ask and U.MOVE[k] then self.ask.top = self.ask.top + U.MOVE[k]
    elseif self.ask and k == "y" then decide(self, "approve")
    elseif self.ask and k == "D" then decide(self, "deny") end
    self:redraw()
  end,
  draw = draw,
}

return M
