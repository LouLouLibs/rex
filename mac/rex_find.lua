-- rex_find: search the scrollback of every terminal in every session, on
-- this Mac and on every host (Shift-Cmd-V). Opens ~/.config/rex/bin/rex-find (television,
-- channel "rex"); picking a line switches to that session, tab, and pane.
--
-- The picker always runs on this Mac. In a local session it floats over the
-- current tab. A pane runs on its session's server, so in a remote session
-- it opens in a throwaway local session instead, and Esc returns you.
local BIN = os.getenv("HOME") .. "/.config/rex/bin/rex-find"
local REX = os.getenv("HOME") .. "/Library/Application Support/com.superlogical.rex/"
  .. "RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
local TERM = "com.superlogical.terminal.shell"

rex.action{
  name = "rex_find",
  title = "Find in All Sessions…",
  description = "Search the scrollback of every terminal on every host and jump to it",
  keywords = "search find grep global all sessions hosts scrollback television",
  args = { fuzzy = "boolean?" },
  run = function(ctx, args)
    local command = { BIN }
    if args.fuzzy then table.insert(command, "--fuzzy") end
    if ctx.client_id then
      table.insert(command, "--client"); table.insert(command, ctx.client_id)
    end

    -- In a remote session, ctx.server names its host, and rex.call and
    -- rex.session.* go to that host. rex.exec still runs here, so `rex new`
    -- makes the throwaway session on this Mac.
    if ctx.server then
      local argv = { REX, "new", "rex-find", "--window", "rex-find", "--shell", "none", "--",
                     BIN, "--back", ctx.server, ctx.session_id }
      for i = 2, #command do table.insert(argv, command[i]) end
      local r, err = rex.exec(argv)
      if r == nil then error(err, 0) end
      if not r.ok then error("rex new: " .. (r.stderr or ""):gsub("%s+$", ""), 0) end
      return { session = r.stdout }
    end

    local res, err = rex.session.new_layer{
      bounds = { 0.06, 0.06, 0.88, 0.88 },
      focus = true,
      layout = rex.layout.block{ flavor = TERM, label = "rex-find",
                                 options = { command = command } },
    }
    if err ~= nil then error(err, 0) end
    return res
  end,
}

rex.bind("shift+cmd+v", "rex_find")
rex.bind("alt+shift+cmd+v", "rex_find", { fuzzy = true })
