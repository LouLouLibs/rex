# rex

A Rex setup for a Mac and a Slurm cluster (MSI, University of Minnesota). The repository is
`~/.config/rex` itself on both, and `init.lua` loads the part that belongs to the machine.

    init.lua     picks mac/ or cluster/
    cluster/     blocks for the cluster
    mac/         actions and plugins for the Mac app
    bin/         commands

## cluster/

| Block | File | What it shows |
| --- | --- | --- |
| `com.loulou.cluster.jobs` | `slurm.lua` | Slurm jobs: logs, priority, cancel, watches, time and memory warnings, storage |
| `com.loulou.cluster.agents` | `agents.lua` | Coding agents in every session, and what waits for you |
| `com.loulou.cluster.corral` | `init.lua` | Corral sessions: shell, log, stop |
| `com.loulou.cluster.project` | `project.lua` | The project of this session: what is new since you looked, what needs you, jobs, agents, pull requests, git, newest results. In any other session, one line per project |
| `com.loulou.cluster.approve` | `approve.lua` | Floating pane that approves or denies jobs a corral session submitted |

To open one beside the pane you are in, search "block" in Rex's command palette (`actions.lua`); the list also has
Rex's own file browser, started in the pane's folder.

Press `?` in a block for its keys. `dashboard.lua` opens all but the last in a `cluster` window when the server starts.
`common.lua` (background commands, notifications) and `ui.lua` (keys, help) are shared. `agents-status.lua`,
`shared-folders.py`, `project-scan.py` and `scratch-scan.sh` are run by the blocks and only read.

Written for Rex 1.1.0-preview.2, whose block API is experimental and undocumented. After an edit,
`rex config reload` only notices changes to `cluster/init.lua`; for the other files:

    rex api call server.plugin_restart '{"name":"cluster"}'

## mac/

| File | What it does |
| --- | --- |
| `rex_find.lua` | Shift-Cmd-V: search the scrollback of every pane on every host, and the agent threads |
| `rexdiff.lua` | Settings of rexdiff; `rexdiff install` writes the `rexdiff_toggle.lua` it needs |
| `rex_find_list.lua`, `rex_exec.lua` | Used by `rex-find` and `rex-threads` |

The plugins `rex-image-paste` and `rex-plugins` are cloned by hand; the commands are in `mac/init.lua`.

## bin/

| Command | Runs on | What it does |
| --- | --- | --- |
| `rex-find`, `rex-threads`, `rex-threads-procs` | Mac | The picker behind Shift-Cmd-V |
| `rex-recover` | cluster | Saves, upgrades, restarts and recovers the Rex server; `rex-recover --help` |

## Install

    git clone https://github.com/LouLouLibs/rex.git ~/.config/rex

or let [chezmoi](https://www.chezmoi.io) keep the clone, with this in `.chezmoiexternal.toml`:

    [".config/rex"]
        type = "git-repo"
        url = "https://github.com/LouLouLibs/rex.git"
        [".config/rex".pull]
            args = ["--ff-only"]

`chezmoi apply -R` then pulls. chezmoi cannot manage other files inside that folder, so what belongs to one machine is in
`~/.config/rex-local`.

## Settings of one machine: `~/.config/rex-local`

Both files are optional.

- `cluster.lua`: `path`, folders to search for commands (`corral`, `lnav`, ...) before the usual ones, and `projects`, for
  the project block. `session` is the label of the Rex session where you work on it. Repositories are found from the git
  checkouts in `paths` (the folder itself, or those directly in it); pull requests need `gh`, logged in. `skip` names
  folders not to search for results.

      return {
        path = { "/projects/standard/GROUP/USER/.local/bin" },
        projects = {
          { name = "Paper", session = "Paper", paths = { "/projects/standard/GROUP/USER/paper" }, skip = { "archive" } },
        },
      }

- `threads_hosts.tsv`, for `rex-threads`: one machine per line, its atuin host id, a tab, and its Rex label
  (`local` for the Mac itself).

The storage screen assumes MSI: `/scratch.global/USER`, deleted after 30 days, and the commands `userquota` and
`groupquota`.
