-- Prints every terminal pane of every session, one JSON object per line: where it is and what runs in it.
-- Run by init.lua as "rex do panes.lua".
for sn, s in ipairs((rex.session.list{} or {}).sessions or {}) do
  rex.session.attach{ session_id = s.session_id }
  local tab, at = {}, {}                              -- the tabs by window, as Rex numbers them; where a pane is in its own
  local v = rex.call("session.view", { session_id = s.session_id })
  for n, w in ipairs(v and v.windows or {}) do
    -- Rex calls a tab without a name after its id: that is no name
    local id = (w.label or ""):match("^Window (%x+)$")
    tab[w.window_id] = { n = n, name = not (id and w.window_id:sub(-#id) == id) and w.label or "" }
    local function walk(x)
      if x.block_id then at[x.block_id] = x.rect end
      if x.split then walk(x.split.before); walk(x.split.after) end
    end
    for _, l in ipairs(w.layers or {}) do if l.kind == "tiled" and l.layout then walk(l.layout) end end
  end
  local r = rex.session.list_blocks{ session_id = s.session_id }
  for _, b in ipairs(r and r.blocks or {}) do
    if b.flavor:find("terminal", 1, true) then
      local h = rex.block(b.block_id)
      local t = h and h:title{}
      local p = rex.call("com.superlogical.terminal.process", { session_id = s.session_id, block_id = b.block_id })
      local w, c = tab[b.window_id] or {}, at[b.block_id] or {}
      print(rex.json.encode{ session_n = sn, tab_n = w.n, tab = w.name, x = c[1], y = c[2], session = s.label, session_id = s.session_id, window_id = b.window_id, id = b.block_id, title = t and t.title or "",
        pid = p and p.child and p.child.pid, cwd = p and p.foreground and p.foreground.cwd })
    end
  end
end
