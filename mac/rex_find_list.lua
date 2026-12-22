-- rex_find_list.lua: the lister behind rex-find. Run as
--   REX_FIND_CACHE=dir REX_FIND_WORK=tmpdir REX_FIND_HOST=host \
--     rex do ~/.config/rex/mac/rex_find_list.lua
-- It reads every terminal on host ("local" for this Mac's server, or a label
-- from `rex hosts`) over one connection, writes each pane's text to
-- dir/<block_id>.txt for the preview (via tmpdir, a private dir on the same
-- filesystem, and a rename, so a preview never sees a half-written file and
-- overlapping runs don't clobber each other's writes; without REX_FIND_WORK
-- it writes in place), and prints one entry per line in the
-- shared rex-find row format (11 fields):
--   pane TAB host TAB session TAB block TAB window TAB line TAB - TAB
--   host column TAB session column TAB tab column TAB text
-- The three columns are padded to fixed widths for display.
-- Newest lines first; a line repeated in the same pane (prompts) is kept once.
local cache = assert(os.getenv("REX_FIND_CACHE"), "REX_FIND_CACHE is not set")
local work = os.getenv("REX_FIND_WORK")
local host = os.getenv("REX_FIND_HOST") or "local"
local skip = os.getenv("REX_BLOCK")   -- the picker's own pane
local TERM = "com.superlogical.terminal"
local out = io.stdout

local function lines(s)
  local t = {}
  for l in (s .. "\n"):gmatch("(.-)\n") do t[#t + 1] = l end
  return t
end

-- fit pads or cuts s to w characters (UTF-8 aware), ending a cut with "…".
local function fit(s, w)
  local chars = {}
  for c in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do chars[#chars + 1] = c end
  if #chars > w then
    return table.concat(chars, "", 1, w - 1) .. "…"
  end
  return s .. string.rep(" ", w - #chars)
end

-- title returns a terminal's title, without the status glyphs (✳, spinners)
-- that programs such as Claude Code put in front.
local function title(api, sid, bid)
  local ok, t = pcall(api.block.call, TERM, "title", { session_id = sid, block_id = bid })
  local s = ok and t and t.title or ""
  return (s:gsub("^[\128-\255%s]+", ""))
end

local function list_host(host, api)
  local hcol = fit(host, 7)
  local res = api.call("session.list")
  for _, s in ipairs((res or {}).sessions or {}) do
    local sid = s.session_id
    -- Reading a session's windows and blocks needs the connection attached to it.
    api.call("session.attach", { session_id = sid })
    local scol = fit(s.label or "?", 16)
    -- window_id -> "N name": the tab's label, or for an unnamed tab
    -- ("Window 1a2b3c4d") the title of its focused pane, as the app shows it.
    local tname = {}
    local view = api.call("session.view", { session_id = sid }) or {}
    for n, w in ipairs(view.windows or {}) do
      local l = w.label or ""
      if l == "" or l:match("^Window %x%x%x%x%x%x%x%x$") then
        l = w.focused_block_id and title(api, sid, w.focused_block_id) or ""
      end
      tname[w.window_id] = fit(n .. " " .. l, 24)
    end
    local blocks = api.call("session.list_blocks", { session_id = sid }) or {}
    for _, b in ipairs(blocks.blocks or {}) do
      if b.creator_name == TERM and b.block_id ~= skip and b.window_id then
        local ok, f = pcall(api.block.call, TERM, "format",
          { session_id = sid, block_id = b.block_id, format = "text", trim = true })
        if ok and f and f.content then
          local dest = cache .. "/" .. b.block_id .. ".txt"
          local tmp = work and (work .. "/" .. host .. "." .. b.block_id .. ".txt") or dest
          local fh = io.open(tmp, "w")
          if fh then
            fh:write(f.content); fh:close()
            if tmp ~= dest then os.rename(tmp, dest) end
          end
          local cols = table.concat({ hcol, scol, tname[b.window_id] or fit("?", 24) }, "\t")
          local pre = table.concat({ "pane", host, sid, b.block_id, b.window_id }, "\t") .. "\t"
          local t, last = lines(f.content), {}
          for i, l in ipairs(t) do last[l] = i end
          for i = #t, 1, -1 do
            local l = t[i]
            if l:find("%S") and last[l] == i then
              out:write(pre, i, "\t-\t", cols, "\t", l, "\n")
            end
          end
        end
      end
    end
    api.call("session.detach", { session_id = sid })
  end
end

list_host(host, host == "local" and rex or rex.server(host))
out:flush()
