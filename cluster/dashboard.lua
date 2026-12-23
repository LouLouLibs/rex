-- Opens a "cluster" window with the Slurm, project, agents and corral blocks when the Rex server starts.
-- Rex itself brings windows back after a restart, so this only acts when a block is in no session: on a
-- fresh server, or when it was closed. It acts once per server start, so a window you close stays closed
-- until the next one (rex config reload does not reopen it). Loaded by cluster.lua.

local JOBS, AGENTS, CORRAL = "com.loulou.cluster.jobs", "com.loulou.cluster.agents", "com.loulou.cluster.corral"
local PROJECT = "com.loulou.cluster.project"
local SESSION = "cluster"        -- created only when the server has no session at all
local WAIT = 5                   -- seconds for Rex to finish restoring its sessions

local function read(path)
  local f = io.open(path, "r")
  if not f then return "" end
  local s = f:read("*a") or ""; f:close()
  return s
end

-- The server's pid and start time, so a reused pid does not count as the same server.
local function server_id()
  local pid = read("/proc/self/stat"):match("^%d+ %b() %S (%d+)")
  if not pid then return nil end
  local n, start = 0, "0"
  for v in (read("/proc/" .. pid .. "/stat"):match("^%d+ %b() (.*)$") or ""):gmatch("%S+") do
    n = n + 1
    if n == 20 then start = v; break end
  end
  return pid .. "-" .. start
end

local function open()
  local id = server_id()
  local mark = "/tmp/rex-cluster-" .. (os.getenv("USER") or "") .. "/dashboard"
  if not id or read(mark) == id then return end

  local list, err = rex.call("session.list", {})
  if not list then return rex.log("dashboard: " .. tostring(err)) end
  local have = {}
  for _, s in ipairs(list.sessions or {}) do
    local at = { session_id = s.session_id }
    local r, e = rex.call("session.attach", at)          -- listing blocks needs this
    if r then r, e = rex.call("session.list_blocks", at) end
    if not r then return rex.log("dashboard: " .. tostring(e)) end
    for _, b in ipairs(r.blocks or {}) do have[b.flavor or ""] = true end
  end

  -- jobs on top, the projects under them, agents and corral side by side at the bottom; whichever are missing.
  if #(require("cluster.common").settings.projects or {}) == 0 then have[PROJECT] = true end
  local function node(flavor, label) return not have[flavor] and { block = { flavor = flavor, label = label } } or nil end
  local function join(direction, ratio, a, b)
    return a and b and { split = { direction = direction, ratio = ratio, before = a, after = b } } or a or b
  end
  local layout = join("vertical", 0.66, join("vertical", 0.74, node(JOBS, "jobs"), node(PROJECT, "projects")),
    join("horizontal", 0.55, node(AGENTS, "agents"), node(CORRAL, "corral")))
  local ok = true
  if layout then
    local first = (list.sessions or {})[1]
    if first then
      ok, err = rex.call("session.new_window",
        { session_id = first.session_id, window_label = "cluster", focus = false, layout = layout })
    else
      ok, err = rex.call("session.create",
        { label = SESSION, initial_windows = { { window_label = "cluster", layout = layout } } })
    end
  end
  for _, s in ipairs(list.sessions or {}) do rex.call("session.detach", { session_id = s.session_id }) end
  if not ok then return rex.log("dashboard: " .. tostring(err)) end
  rex.exec({ "sh", "-c", 'umask 077; mkdir -p "${1%/*}" && printf %s "$2" > "$1"', "sh", mark, id }, { timeout = 5 })
end

rex.after(WAIT, open)
