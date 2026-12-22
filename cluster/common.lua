-- Shared by slurm.lua and agents.lua: background commands, session access and notifications.

local M = {}

M.HOME = os.getenv("HOME")
M.USER = os.getenv("USER") or os.getenv("LOGNAME")
-- Settings of this machine, not in the repository; see README.md. A mistake in that file is an error, not ignored.
local LOCAL = M.HOME .. "/.config/rex-local/cluster.lua"
M.BIN = {}
do
  local f = io.open(LOCAL, "r")
  if f then f:close(); M.settings = dofile(LOCAL) end
  M.settings = M.settings or {}
  for _, d in ipairs(M.settings.path or {}) do M.BIN[#M.BIN + 1] = d end
end
for _, d in ipairs{ M.HOME .. "/.local/bin", M.HOME .. "/.local/share/cargo/bin", M.HOME .. "/local/spack-view/bin",
  M.HOME .. "/local/bin", "/usr/local/bin", "/usr/bin", "/bin" } do M.BIN[#M.BIN + 1] = d end
M.PATH = table.concat(M.BIN, ":")

-- Full path of a command, because a new pane does not get PATH from here. The bare name if it is not found.
function M.which(name)
  for _, d in ipairs(M.BIN) do
    local f = io.open(d .. "/" .. name, "r")
    if f then f:close(); return d .. "/" .. name end
  end
  return name
end
M.TIMEOUT = 15                             -- seconds before a command is given up
local PATH, TMP = M.PATH, "/tmp/rex-cluster-" .. M.USER

function M.slurp(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a"); f:close()
  return s
end
local slurp = M.slurp

-- ------------------------------------------------------------------ background commands
-- Rex kills a command's process group when rex.exec returns, so the work moves to its own session first;
-- "echo" tells the launcher that this has happened (without -f, setsid stays in the pipeline until the work ends). timeout ends the work even if the block is gone.
local LAUNCH = [[umask 077; mkdir -p "$1"; p=$1/$2; shift 2
setsid -f sh -c 'echo; exec >/dev/null 2>&1 </dev/null; p=$1; t=$2; shift 2
timeout -k 2 "$t" "$@" >"$p.out" 2>"$p.err"; echo $? >"$p.tmp"; mv "$p.tmp" "$p.rc"' sh "$p" "$@" | head -n 1 >/dev/null]]

-- Run argv in the background, then done(stdout, err). A name that is still running is not started again.
-- limit is in seconds. The block needs self:every(0.2, ...) with M.collect.
function M.run(self, name, argv, done, limit)
  self.jobs_running = self.jobs_running or {}
  if self.jobs_running[name] then return false end
  limit = limit or M.TIMEOUT
  self.serial = (self.serial or os.time() % 100000 * 100) + 1
  local id = self.id:match("[^:]*$") .. "-" .. self.serial
  self.jobs_running[name] = { id = id, prog = argv[1], done = done, till = rex.time.monotonic() + limit + 10, limit = limit }
  local cmd = { "sh", "-c", LAUNCH, "sh", TMP, id, tostring(limit) }
  for _, a in ipairs(argv) do cmd[#cmd + 1] = a end
  local r, err = rex.exec(cmd, { timeout = 5, env = { PATH = PATH } })
  if r and not r.ok and not r.timed_out then err = "could not start " .. argv[1] end
  if err then self.jobs_running[name] = nil; done(nil, err) end
  return true
end

function M.collect(self)
  for name, j in pairs(self.jobs_running or {}) do
    local p = TMP .. "/" .. j.id
    local rc = slurp(p .. ".rc")
    if rc or rex.time.monotonic() > j.till then
      self.jobs_running[name] = nil
      local out, err = slurp(p .. ".out"), slurp(p .. ".err") or ""
      for _, x in ipairs{ ".rc", ".out", ".err" } do os.remove(p .. x) end
      rc = tonumber(rc or "124")
      if rc == 0 then j.done(out or "")
      elseif rc == 124 then j.done(nil, j.prog .. " did not answer within " .. j.limit .. "s")
      else j.done(nil, j.prog .. ": " .. (err:match("[^\n]+") or "exit " .. rc)) end
      M.flush(self)
      self:redraw()
    end
  end
end

-- Results nobody collected (the block was closed or the plugin restarted meanwhile). No command runs for an hour.
function M.tidy()
  rex.exec({ "sh", "-c", [[find "$1" -maxdepth 1 -type f -mmin +60 ! -name dashboard -delete 2>/dev/null; :]], "sh", TMP },
    { timeout = 5, env = { PATH = PATH } })
end

-- ------------------------------------------------------------------ sessions and notifications
function M.attach(self)
  local me, err = rex.block(self.id)
  if not me then return nil, err end
  local ok, e = rex.call("session.attach", { session_id = me.session_id })
  return ok and me.session_id or nil, e
end

-- A pane is sized by its owner, which is whoever created it: this plugin, which has no screen. Give it up, so that
-- the app showing it can take it; otherwise it stays blank until a key is pressed in it.
function M.hand_over(sid, made)
  if made and made.block_ids then rex.call("session.disown_block", { session_id = sid, block_ids = made.block_ids }) end
end

-- A block cannot send a notification itself, so a short-lived terminal outside every window does.
-- One that could not be sent is kept, and tried again after the next command.
local function send(self, title, body)
  local sid = M.attach(self)
  if not sid then return false end
  local clean = function(s) return (s:gsub("[%c;]", " ")) end
  return (rex.call("session.new_block", { session_id = sid, flavor = "com.superlogical.terminal.shell", label = "slurm alert",
    options = { shell = "none", command = { "sh", "-c",
      [[printf '\a\033]777;notify;%s;%s\a' "$1" "$2"; sleep 3]], "sh", clean(title), clean(body) } } })) and true or false
end

function M.notify(self, title, body)
  if send(self, title, body) then return end
  self.state.unsent = self.state.unsent or {}
  table.insert(self.state.unsent, { title, body })
  if #self.state.unsent > 20 then table.remove(self.state.unsent, 1) end
end

function M.flush(self)
  local u = self.state.unsent
  while u and u[1] and send(self, u[1][1], u[1][2]) do table.remove(u, 1) end
end

-- True the first time a key is seen. Remembered with the block, so a config reload does not alert again, and
-- shared by all blocks, so two open Slurm blocks do not alert twice.
-- Forgotten after 90 days, longer than any job lives.
local seen = {}
function M.first(self, key)
  if not self.pruned then
    self.pruned, self.state.seen = true, self.state.seen or {}
    local keep = {}
    for k, t in pairs(self.state.seen) do
      if t == true then t = os.time() end
      if os.time() - t < 90 * 86400 then keep[k] = t end
    end
    self.state.seen = keep
  end
  local old = seen[key] or self.state.seen[key]
  if old then return false end
  seen[key], self.state.seen[key] = os.time(), os.time()
  return true
end

return M
