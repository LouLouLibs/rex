-- x: end a Slurm job, waiting or running, or a running corral session, which is a job too. Asks first, with "keep it" chosen.
-- Never the job this Rex server runs in: that would close every pane.
local C = require("cluster.common")
local M = {}
local ON_LOGIN = C.HOME .. "/.config/rex/ide/cancel-on-login.sh"

local function clean(s) return ((type(s) == "string" and s or ""):gsub("%c", " ")) end
local function job_of(self, it)                        -- as squeue last showed it
  for _, j in ipairs(self.jobs or {}) do if j.id == it.job or it.cage and j.raw == it.job then return j end end
end
-- What scancel gets. The waiting rest of an array is one line, 123_[4-9%2], which scancel does not take back in that form.
local function args_of(id)
  if id:match("^%d+$") or id:match("^%d+_%d+$") then return { id } end
  local array = id:match("^(%d+)_%[")
  return array and { "--state=PENDING", array } or nil, array
end

-- ctx: host, the job of this Rex server; start, runs a command; refresh; logins, the login nodes; node, this one
function M.menu(self, it, ctx)
  if not (it.slurm or it.cage) then self.msg = "x ends a job or a running corral session; this is neither"; return end
  if it.cage and not it.cage.live then self.msg = "this session has ended already"; return end
  if not it.job then self.msg = "no Slurm job is known for it"; return end
  local j, args, array = job_of(self, it), args_of(it.job)
  if not args then self.msg = "x cannot end " .. clean(it.job) .. "; use scancel in a shell"; return end
  if ctx.host and (it.job:match("^%d+") == ctx.host or j and j.raw == ctx.host) then
    self.msg = "Rex runs in this job: ending it closes every pane. If you mean it, from a login node: scancel " .. ctx.host
    return
  end
  local state = j and j.state or "RUNNING"
  local waits, name = state == "PENDING", clean(j and j.name or it.name)
  local shells = it.cage and #(self.panes and self.panes[it.job] or {}) or 0
  local what = it.cage and "the container closes" .. (shells > 0 and ", with " .. shells .. (shells == 1 and " shell" or " shells") .. " and what runs there" or "")
    or waits and (array and "only its tasks that still wait" or "it has not started, so no work is lost")
    or "it " .. (state == "RUNNING" and "runs" or "is " .. state:lower()) .. (j and j.used ~= "" and " since " .. j.used or "") .. "; what it has not saved is lost"
  local m = { key = it.key, cur = 1, title = "End " .. (it.cage and "corral session " or "job ") .. it.job .. "  " .. name .. (self.out and "  · through a login node" or "") }
  m[1] = { "no, keep it", "" }
  m[1][3] = function() end
  m[2] = { "yes, end it", what, function(now)
    local k = job_of(self, now)
    if (k and k.state or "RUNNING") ~= state then      -- it started, or ended, while you were looking
      M.menu(self, now, ctx)
      self.msg = "it changed while you were looking (" .. (k and k.state:lower() or "gone") .. "): choose again"
      return
    end
    local argv = { "scancel" }
    if self.out then argv = { "sh", ON_LOGIN, table.concat(ctx.logins, " ") } end
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local label = it.job .. " " .. name
    local ok = ctx.start(self, "end " .. it.job, argv, function(out, err)
      self.msg = out and "ended " .. label or "not ended: " .. (clean(err or "no answer"):gsub("^sh: ", ""))
      if out then ctx.refresh(self) end
    end, 70)
    self.msg = ok == false and "it is being ended already" or "ending " .. label .. "..."
  end }
  self.choice, self.single, self.scroll = m, true, 0
end
return M
