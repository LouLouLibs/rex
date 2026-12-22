-- rex_exec.lua: run a shell script on a Rex host and print what it wrote to
-- stdout, base64-encoded on one line (decode with `base64 -d`). Run as
--   REX_EXEC_HOST=label REX_EXEC_SCRIPT=file [REX_EXEC_TIMEOUT=secs] \
--     rex do ~/.config/rex/mac/rex_exec.lua
-- This is how rex-threads reaches other machines without ssh. Rex (as of
-- 2026-11) has no "run a command there and return its output" call, so the
-- script runs in a detached terminal block on the host (it never shows in a
-- tab) and its output is read back from the block's screen. base64 keeps tabs
-- and long lines intact on the way; markers delimit it from anything the
-- login shell prints first. The block sits in any session already on the
-- host; a host with none gets an empty session labeled rex-exec.
-- Everything goes over one connection (each `rex -S HOST` command opens its
-- own, at ~1.5 s each), in five calls: list, attach, new_block, format
-- (repeated until the output is complete), close. The block is closed however
-- the run ends, and the run gives up after REX_EXEC_TIMEOUT seconds (default
-- 4), so a caller's harder timeout should never have to kill it with a block
-- still open.
-- Exits nonzero (via error) when the host can't be reached, the script fails
-- or time runs out.
local host = assert(os.getenv("REX_EXEC_HOST"), "REX_EXEC_HOST is not set")
local file = assert(os.getenv("REX_EXEC_SCRIPT"), "REX_EXEC_SCRIPT is not set")
local limit = tonumber(os.getenv("REX_EXEC_TIMEOUT") or "") or 4
local TERM = "com.superlogical.terminal"
local LABEL = "rex-exec"

local fh = assert(io.open(file))
local script = fh:read("*a")
fh:close()

local deadline = os.time() + limit
local api = host == "local" and rex or rex.server(host)

local function must(res, err)
  if err ~= nil then error(host .. ": " .. tostring(err), 0) end
  return res
end

local sessions = (must(api.call("session.list")) or {}).sessions or {}
local sid = sessions[1] and sessions[1].session_id
if not sid then
  sid = must(api.call("session.create", { label = LABEL })).session_id
end
must(api.call("session.attach", { session_id = sid }))

-- The wrapper prints  @@B@@<base64 of stdout>@@E@@<exit status>@@Z@@  on its
-- own line; @@Z@@ marks the line as complete.
local wrapper = 't=$(mktemp) || exit; zsh -c "$1" </dev/null >"$t"; rc=$?\n'
  .. 'out=$(base64 <"$t" | tr -d "\\n"); rm -f "$t"\n'
  .. 'printf "\\n@@B@@%s@@E@@%s@@Z@@\\n" "$out" "$rc"'
local bid = must(api.call("session.new_block", {
  session_id = sid, flavor = TERM .. ".shell", label = LABEL,
  options = {
    command = { "sh", "-c", wrapper, LABEL, script },
    size = { columns = 1000, rows = 10 },
    exit = { on_completion = false },
  },
})).block_id

-- Each call is a round trip to the host (~0.3 s to a remote host), so
-- read the screen until the end marker shows rather than also polling
-- `process`, and skip session.detach: the connection closes with the run.
-- The line may wrap at the block's width; drop all whitespace before matching.
local ok, b64, rc = pcall(function()
  while true do
    local f = api.block.call(TERM, "format", { session_id = sid, block_id = bid, format = "text" })
    local b, r = ((f and f.content or ""):gsub("%s", "")):match("@@B@@([%w+/=]*)@@E@@(%d+)@@Z@@")
    if b then return b, r end
    if os.time() > deadline then error(host .. ": timed out", 0) end
  end
end)
pcall(api.call, "block.close", { session_id = sid, block_id = bid })
if not ok then error(b64, 0) end
if rc ~= "0" then error(host .. ": script exited " .. rc, 0) end
io.stdout:write(b64, "\n")
io.stdout:flush()
