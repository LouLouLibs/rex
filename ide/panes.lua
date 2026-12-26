-- Prints every terminal pane of every session, one JSON object per line: where it is and what runs in it.
-- Run by init.lua as "rex do panes.lua".
for _, s in ipairs((rex.session.list{} or {}).sessions or {}) do
  rex.session.attach{ session_id = s.session_id }
  local r = rex.session.list_blocks{ session_id = s.session_id }
  for _, b in ipairs(r and r.blocks or {}) do
    if b.flavor:find("terminal", 1, true) then
      local h = rex.block(b.block_id)
      local t = h and h:title{}
      local p = rex.call("com.superlogical.terminal.process", { session_id = s.session_id, block_id = b.block_id })
      print(rex.json.encode{ session = s.label, session_id = s.session_id, window_id = b.window_id, id = b.block_id, title = t and t.title or "",
        pid = p and p.child and p.child.pid, cwd = p and p.foreground and p.foreground.cwd })
    end
  end
end
