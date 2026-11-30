# GSE Game Server Lifecycle Contract

This is the lifecycle contract for game servers run by the GSE agent. It is the same file in the Windows agent
(`gse-agent-windows/docs/`) and the Linux agent (`gse-agent-linux/docs/`): the agents behave the same toward the
panel, and differ only where the operating system forces it. Those differences are marked **Windows:** and
**Linux:**. Where the code does not yet do what this contract asks, it says so under **Open:**; the ordered list of
what is left is in `docs/AGENT_PARITY.md` of the gse-panel repository.

Rewritten 2026-11-29 from the code (the earlier version described the old generated watchdog batch file, which
the Windows agent no longer runs). The rules live in one shared module:

- `GameManager.pm`: the rules (desired state, start, stop, force stop, checks, crashes, the bot, events). The same
  file, byte for byte, in both agents (checked by `tools/agent_parity_check.py` in gse-panel).
- `GameManagerWin.pm` / `GameManagerLinux.pm`: how to see and kill processes, read port owners and launch, per OS.
- `agent_core.pl`: the XML-RPC methods the panel calls (`universal_start`, `stop_server`, `force_stop_server`,
  `restart_server`, `server_status`, `set_desired`) and the scheduler job that runs the checks.

## Scope

In scope: Start, Stop, Force Stop, Restart, the agent's own start, runtime status, the check that keeps a server in
its wanted state, the optional bot, and the events sent to the panel.

Out of scope: automatic migration of existing homes, moving game payload folders, panel business decisions, and
reference material.

## Authoritative Layout

`management_home` is the server-ID directory of one game server (the panel's `home_path`). `game_root` is its
`gamefiles` child:

```text
<management_home>/gamefiles
```

No automatic migration of existing homes is part of this contract; operators rearrange homes by hand.

Lifecycle files live in `management_home`, never under `game_root`. User game files, saves, mods and Workshop
content belong under `game_root`.

The XML `game_key` is validated as one safe path segment (no traversal, slashes, drive prefixes, control
characters or reserved device names) by `validate_game_key_without_decrypt`.

**Windows:** the root of all homes is fixed (`ServerFiles\<home_id>` under the agent install).
**Linux:** the panel can put a home anywhere; the agent keeps an index, `homes/<home_id>`, holding each home's folder
(written by Start, Stop and Force Stop).

**Open:** the Windows Start does not validate `game_key` (Linux refuses an invalid one with -17); see Start.

## Runtime Filenames

In `management_home`:

| File | Purpose |
| --- | --- |
| `status` | The game manager's state file: line 1 `<epoch>,<STATE>`, then `key=value` lines (desired, pid, port, crashes, reason, ...). Written atomically (temp file, then rename). |
| `bot-status` | The same for the optional bot (id `<home_id>-bot`). |
| `status.lock` | Lock file: Start, Stop, Force Stop, Set desired and the check take it, so they never act on one server at the same time. |
| `serverStart.bat` / `serverStart.sh` | The launcher, written before every launch: changes into the run folder and runs the game command. It is not a watchdog; the agent's check restarts the game. |
| `startserver.bat` / `startserver.sh`, `stopserver.bat` / `stopserver.sh` | For an admin on the host: they only record RUNNING or STOPPED (through `gse_ctl.pl`); the agent's check does the work. |
| `last-start.txt` | Start time and exit code of the last game run (written by the launcher). Exit code 0 is a clean exit (a scheduled restart), not a crash. |
| `_alsoRun.cmd` / `_alsoRun.sh` | Optional bot definition (see Optional Bot). |
| `gse_prestart.sh` | **Linux:** environment, launch prefix (taskset, nice, wine) and pre-start commands, written at Start and loaded by `serverStart.sh`. |

In the agent folder (never game payload):

| File | Purpose |
| --- | --- |
| `startups/<ip>-<port>` | Startup flag, written by Start and removed by Stop and Force Stop. The panel checks it (`rfile_exists`), for example to stop a server before its home is deleted. It is not replayed at agent start. |
| `screenlogs/screenlog.SCREEN_HOME_<home_id 9 digits>` | Console log. |
| `events/pending-events.jsonl` | Agent events not yet delivered to the panel. |

Old files from earlier designs (`status.running`, `status.stopped`, `watchdog.pid`, `game.pid`, `bot.pid`,
`game.launch_ts`, `bot.def`, `runtime_status/pid-<id>.kv`, `startups/status-<id>`, `_serverStart.bat`) are no longer
written or read. They can be deleted by hand.

## Screen Naming

The console session name is `SCREEN_HOME_<home_id zero-padded to 9 digits>`, for example `SCREEN_HOME_000000042`
(`create_screen_id`), the same in both agents.

**Linux:** the launcher is `screen` running `serverStart.sh` in that session, as the server's own user (through su,
so the game is in its own login session and survives an agent restart).
**Windows:** games are not run in screen. The launcher is `cmd.exe /c serverStart.bat`, created through WMI
(`Win32_Process Create`), so it is not a child of the agent service and survives an agent restart.

## Desired State

Desired state is intent only: the `desired` field of the state file, `RUNNING` or `STOPPED`. It is never taken as
proof that a process runs.

| Operation | Desired state |
| --- | --- |
| Start | RUNNING (`GameManager::start`) |
| Stop, Force Stop | STOPPED, written before anything is killed (`_stop`) |
| Restart | Stop, then Start, only after the stop succeeded (`restart_server_without_decrypt`) |
| `set_desired` RPC, `startserver`/`stopserver` scripts | Only records the wish; the next check does the work. A wish to run clears FAILED and CRASHED. |

Both agents: the same code.

**Open:** a state file with no `desired` line, or an unknown value, is treated as RUNNING; the old contract said
"treat as stopped". Changing it could stop running servers whose file lacks the line, so it needs the owner's
decision.

## Actual State

The check (`tick`) proves the real state from live evidence, never from the state file alone:

- the saved game PID, if alive and really this server's game (it holds the port, runs from this server's folder,
  or is the expected executable); a reused PID number is not accepted;
- otherwise the owner of the configured port (unless it runs from another server's folder);
- otherwise a copy of the game executable running from this server's folder, or a child of the launcher;
- whether the configured port is listening.

A check that cannot run (process list or port lookup failed) changes nothing and is retried: it never reports
STOPPED, crashes or relaunches on a failed lookup.

Both agents: the same code. **Windows:** process list from PowerShell CIM, port owners from `netstat -ano`.
**Linux:** process list from `/proc` (through `gm_proc_table.pl`), port owners from `ss`.

## Start

`universal_start` -> `GameManager::start`:

1. Take the server's lock (wait up to 60 seconds; otherwise answer "busy").
2. Record desired RUNNING. Refuse when no port is configured (FAILED, "port not configured").
3. Clear the crash history and the attempt counter (a fresh request).
4. If the saved game PID is alive and ours, take it over (RUNNING if its port listens, otherwise STARTING); never
   launch a second copy.
5. Refuse when the executable is missing (FAILED, "executable missing: ...").
6. STARTING. Free the port: kill the launcher tree, the saved game, every port owner that is not another server's
   game, and every copy of the game executable from this server's folder; wait until the port is free.
7. Write the launcher and the admin scripts, launch. A failed launch is counted; after two attempts FAILED.
8. The check then moves STARTING to RUNNING once the game holds its port, or to HUNG after the start timeout
   (default 300 seconds, a server's `start_timeout` overrides it), which kills it and counts an attempt.

Before step 1 each agent prepares the folder:

**Linux:** validates `game_key` (-17), the management home and game root (-10), the run folder under `game_root`
(-12); refuses a home that runs in a container (-18); sets ownership for the server's user; makes the executable
runnable and locks it; replaces the `{...}` tokens in the command, the pre-start commands and the environment; writes
`gse_prestart.sh` (taskset for `cpu`, nice for `nice`, wine for .exe); writes the startup flag.
**Windows:** converts the folder to a Windows path (refuses -10 when cygpath gives nothing); fixes the folder's
permissions (`take_ownership`); writes the startup flag; the command is always `<home>\gamefiles\<exe> <args>` run
from `<home>\gamefiles`.

**Open (owner decision, Windows TODO 49):** the Windows Start ignores `run_dir`, `game_key`, the pre-start
commands, the environment variables, `cpu` and `nice`, and does not replace `{GAME_HOME_DIR}`-style tokens in the
command. The code that did this on Windows was the unreachable old watchdog path (removed 2026-11-29).

## Watchdog

There is no watchdog script. The agent's scheduler runs `gm_monitor_all` every 5 seconds; it calls `tick` for every
server with a state file:

- desired STOPPED: anything still running is stopped; otherwise STOPPED.
- a live game holding its port while RUNNING is wanted is RUNNING, whatever the file says (adopted).
- RUNNING: after 3 failed checks in a row (one failed check is a blip) the game has crashed: everything is killed and
  the state is CRASHED. A game that exited cleanly (exit code 0 in `last-start.txt`) is relaunched without counting a
  crash.
- CRASHED: restarted at once while there were at most 5 crashes in 30 minutes; otherwise FAILED, "restart limit
  reached", until the next Start.
- STOPPED or OFFLINE while RUNNING is wanted (and nothing runs): started.

At agent start nothing is replayed: the first check starts or adopts every server whose wanted state is RUNNING.

Both agents: the same code (`GameManager::tick`, `restart_limit => 5`, `restart_window => 1800`).

## Optional Bot Contract

At most one bot per server: `_alsoRun.cmd` (**Windows**, run through `cmd.exe /c`) or `_alsoRun.sh` (**Linux**, run
through bash) in `management_home`, a normal script that changes into the bot's own folder. `ensure_bot` (shared)
runs after each check:

- the bot runs only while its game is RUNNING; when the game is not RUNNING a running bot is stopped;
- a bot that exits is a crash and is restarted under the same restart limit as the game; a bot that exits because
  its game restarted is relaunched without counting a crash;
- the bot is tracked by PID only (never a port); a live PID that is not the bot is never killed;
- Force Stop stops the bot at once.

## Replacement Tokens

`replace_Env_Vars` replaces, in the startup command, pre-start commands and environment lines:

| Token | Meaning |
| --- | --- |
| `{GAME_HOME_DIR}` | `game_root` |
| `{MANAGEMENT_HOME_DIR}` | `management_home` |
| `{GAME_SHARED_DIR}` | the agent's shared folder for this game type |
| `{STEAM_CMD_DIR}`, `{STEAMCMD_INSTALL_FILE}` | SteamCMD folder and the server's install script |
| `{GSP_...}` | legacy names, mapped to the names above |
| `{GAME_HOME_DIR_WINDOWS}`, `{MANAGEMENT_HOME_DIR_WINDOWS}` | **Windows only:** the same paths in Windows form |

Game paths (configs, mods, saves, Workshop) use the game-root token; the management-home token is only for agent
lifecycle files. **Open:** see Start (the Windows Start does not call it).

## Hard Stop Contract

Stop and Force Stop use the same hard stop (`GameManager::_stop`); Restart is a verified stop followed by a fresh
Start.

1. Take the server's lock.
2. Record desired STOPPED before anything is killed, so the check does not start the game again.
3. Kill the launcher tree, the saved game PID tree, every owner of the configured port that is not another server's
   game, and every copy of the game executable running from this server's folder.
4. Wait up to 30 seconds for the port to be free.
5. Free: STOPPED (Stop answers 0). Still in use: STOPPING with the reason (Stop answers 1).

Force Stop does the same and also stops the bot at once (`GameManager::force_stop`), cleans up server-content hooks,
and removes the startup flag. Its reply is structured (see Error Responses).

Both agents: the same code. **Windows:** a kill is `taskkill /F /T /PID`. **Linux:** a kill is `kill -KILL` of the
process and all its descendants, as root.

## Protected Process Rules

Never killed:

- the agent itself and its parent (**Linux:** `$$` and the parent PID; **Windows:** their Windows PIDs from
  `/proc/<pid>/winpid`);
- PID 0 and 4 (**Windows**), PID 0 and 1 (**Linux**);
- a process running from another server's folder, even when it holds this server's port: that start or stop fails
  instead ("port in use by <exe> <pid>, could not free").

Every other owner of the configured port is killed (it is treated as a stale copy of this server).

**Open:** the old contract also asked to refuse "ambiguous" owners that cannot be attributed to the home at all. The
game manager kills them (the production failure was orphaned game processes on the port). The structured statuses
`protected_port_owner` and `ambiguous_port_owner` are therefore not returned; a refused owner gives `cleanup_failed`
with the reason.

## Port Owner Cleanup

The configured port comes from the panel; the agents never invent ports. Both TCP and UDP owners count. One port
lookup per check is shared by all servers for a few seconds (a cached process table).

## Panel And Linux Handoff

Both agents now follow this contract; what still differs is listed under **Open:** above and in
`docs/AGENT_PARITY.md` (gse-panel). The panel:

1. sends `home_path` as `management_home` and the XML `game_key`;
2. builds game paths relative to `game_root`;
3. keeps lifecycle and content-management files in `management_home` or agent folders;
4. does not request or offer migration tooling.

Install/update RPCs that do not send `game_key` use the supplied path as the payload root and log it (temporary
compatibility).

## KCWin Smoke Test

After a release, on a disposable test home only (never customer data):

1. Start from the panel: `status`, `serverStart.bat` and `last-start.txt` appear in `management_home`, nothing in
   `game_root`; the panel shows RUNNING and the owner gets a "started" notice.
2. Kill the game process by hand: within 15 seconds the panel shows a crash notice (high priority) and the game is
   started again ("running again after a crash").
3. Stop and Force Stop from the panel: the game, its bot and the port owner are gone; desired STOPPED; no restart.
4. Bind the configured port from a process in another server's folder: Start fails with "port in use by ...".
5. Restart the agent service: running games keep their PIDs and are adopted; stopped ones stay stopped.

## Status Contract

`server_status` answers from the state file only (no process checks in the request, so it is quick); the check keeps
the file current. `gm_status_reply`, the same in both agents, gives:

| Field | Meaning |
| --- | --- |
| `status` | what the panel shows: RUNNING, STARTING (also while HUNG), OFFLINE (STOPPED), STOPPING, CRASHED, FAILED, UNKNOWN |
| `state` | the game manager's own state |
| `ready` | RUNNING with the process and the port seen |
| `process_running`, `game_port_listening`, `session_running` | last observed evidence (`session_running` is always 0) |
| `desired_state` / `desired` | the wanted state |
| `updated_at` | when the check last wrote the file (a stale value means the agent is not checking) |
| `reason`, `last_error` | why the state is what it is |
| `pid` | the game PID |

The old Running / Starting / Warning / Failed model is replaced by these states.

## Error Responses

The RPCs keep their names and return conventions:

| RPC | Answer |
| --- | --- |
| `universal_start` | 1 started; -10 folder missing (Windows: or not convertible); -12 run folder missing; -13 executable not runnable; -14 the game manager did not start it (FAILED, busy or already running); -16 (Linux) cannot write `gse_prestart.sh`; -17 (Linux) invalid `game_key`; -18 (Linux) runs in a container |
| `stop_server` | 0 stopped; 1 the port is still in use |
| `restart_server` | 1 restarted; -2 could not stop; -1 could not start |
| `force_stop_server` | structured: `success`, `status` (`STOPPED`, `cleanup_failed` or `invalid_target`), `message`, `home_id`, `ip`, `port`, `process_running`, `port_listening`, `session_running`, `remaining_pids`, `log_hint` |

Every state change is also sent to the panel as an agent event (see `docs/AGENT_ACTIVITY_EVENTS.md`).

**Open:** Start answers a scalar code, not the structured reply the old contract planned (`generation_failed`,
`launch_failed`); the reason is in the state file (`reason`), which the status reply carries.
