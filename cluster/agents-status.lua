-- Prints the status that programs report (OSC 7501) for every pane of every session, one JSON object per line.
-- Run by agents.lua as "rex do agents-status.lua": a block can only read the panes of its own session.
local list = assert(rex.session.list{})
for _, s in ipairs(list.sessions or {}) do
  rex.session.attach{ session_id = s.session_id }
  local r = rex.session.list_blocks{ session_id = s.session_id }
  for _, b in ipairs(r and r.blocks or {}) do
    local h = b.flavor:find("terminal", 1, true) and rex.block(b.block_id)
    local st = h and h:program_status{}
    if st and st.records and #st.records > 0 then
      local title = h:title{}
      print(rex.json.encode{ session = s.label, session_id = s.session_id, window_id = b.window_id, block_id = b.block_id,
        label = b.label, title = title and title.title or "", records = st.records })
    end
  end
end
