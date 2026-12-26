-- One config for every machine. This folder is the clone of LouLouLibs/rex; see README.md.
local function exists(path)
  local f = io.open(path, "r")
  if f then f:close() end
  return f ~= nil
end

if exists("/System/Library/CoreServices/SystemVersion.plist") then
  require("mac")                                         -- mac/init.lua: search, rexdiff, plugins
elseif exists("/usr/bin/squeue") then
  rex.plugin{ name = "cluster", module = "cluster" }     -- cluster/init.lua: the blocks for Slurm, agents and corral
  rex.plugin{ name = "ide", module = "ide" }             -- ide/init.lua: prototype, all of it on one screen
  require("cluster.actions")                             -- the same blocks in the command palette
end
