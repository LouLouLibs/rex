-- The blocks as entries of Rex's command palette (search "block"). Loaded by ../init.lua itself, not by the plugin:
-- an action can only be defined while the configuration loads. Also: rex do block_files
-- Each opens to the right of the pane you are in; the dashboard (../ide) is two panes wide and gets a window of its own.

local function split(ctx, flavor, options)
  if not ctx.block_id then error("no pane to open it beside", 0) end
  local ok, err = rex.call("session.new_split", {
    session_id = ctx.session_id, anchor_id = ctx.block_id, direction = "horizontal", side = "after", focus = true,
    layout = { block = { flavor = flavor, options = options } },
  })
  if not ok then error(tostring(err), 0) end
end

-- The folder the pane last reported; nil if it reported none, or one on another machine (an ssh session).
local function folder(ctx)
  local r = ctx.block_id and rex.call("com.superlogical.terminal.pwd", { session_id = ctx.session_id, block_id = ctx.block_id })
  local pwd = type(r) == "table" and r.pwd or ""
  local host, path = pwd:match("^file://([^/]*)(/.*)$")
  if not host then return pwd:match("^/.*") end
  local f = io.open("/proc/sys/kernel/hostname", "r")
  local me = f and f:read("*l") or ""
  if f then f:close() end
  if host ~= "" and host ~= "localhost" and host:match("^[^.]*") ~= me:match("^[^.]*") then return nil end
  return (path:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

for _, a in ipairs{
  { "files", "Files in This Folder", "Browse the folder this pane is in", "file manager browser directory cwd", "com.superlogical.fs.browser" },
  { "jobs", "Slurm Jobs", "My jobs: logs, priority, efficiency, alerts", "slurm monitor queue" },
  { "corral", "Corral Sessions", "Open a shell in one, follow its log, stop it", "corral containers" },
  { "agents", "Coding Agents", "Agents in every session, and jobs waiting for approval", "claude codex approve" },
  { "project", "Project", "What is new, needs you and runs in this session's project", "news pull requests git" },
} do
  rex.action{
    name = "block_" .. a[1],
    title = "Open Block: " .. a[2],
    description = a[3],
    keywords = "rex block open new " .. a[4],
    run = function(ctx)
      split(ctx, a[5] or "com.loulou.cluster." .. a[1], a[1] == "files" and { working_dir = folder(ctx) } or nil)
    end,
  }
end

local ICON = "🦖 "                -- Rex has no icons for panes or actions of our own, but a name can hold one
local function open_dashboard(ctx)
  if not ctx.session_id then error("no session to open it in", 0) end
  local ok, err = rex.call("session.new_window", { session_id = ctx.session_id, window_label = ICON .. "dashboard", layout = { block = { flavor = "com.loulou.ide.list" } } })
  if not ok then error(tostring(err), 0) end
end

rex.action{
  name = "block_dashboard",
  title = ICON .. "Open Block: Dashboard",
  description = "Jobs, corral, agents and pull requests on one screen, in a new window",
  keywords = "rex block open new ide cluster slurm corral agents pull requests overview",
  run = open_dashboard,
}

-- Back to the dashboard from any session: the one in this session first, else the first one found; none open: a new one here.
rex.action{
  name = "dashboard",
  title = ICON .. "Go to Dashboard",
  description = "Shows the open dashboard, whatever session it is in; opens one if there is none",
  keywords = "home back ide cluster slurm corral agents pull requests overview",
  run = function(ctx)
    local all, err = rex.call("session.list", {})
    if not all then error(tostring(err), 0) end
    local found
    for _, s in ipairs(all.sessions or {}) do
      if not found or s.session_id == ctx.session_id then
        local r = rex.call("session.list_blocks", { session_id = s.session_id })
        for _, b in ipairs(r and r.blocks or {}) do
          if b.flavor == "com.loulou.ide.list" or b.flavor == "com.loulou.ide.main" then found = { s.session_id, b.window_id, b.block_id }; break end
        end
      end
    end
    if not found then return open_dashboard(ctx) end
    local ok, e = rex.call("session.focus_block", { session_id = found[1], block_id = found[3] })
    if not ok then error(tostring(e), 0) end
    if ctx.origin == "key" or ctx.origin == "palette" then      -- the app that asked switches to it
      rex.client.queue("session.select", { session_id = found[1], window_id = found[2] })
    end
  end,
}
rex.bind("shift+cmd+h", "dashboard")
