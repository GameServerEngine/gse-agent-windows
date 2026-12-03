# GSE game tester

`gse_game_test.py` installs, starts, tests, stops, restarts and uninstalls a game from its GSE game XML, and writes a report that says what worked, what did not and why. Python 3.8 or newer, standard library only. It does not depend on the panel, Leroy, Claude or Codex.

The same file lives in three places and must stay identical: the panel (`modules/billing/tools/game-tester/`), the Linux agent (`scripts/game-tester/`) and the Windows agent (`scripts/game-tester/`). The panel pushes its copy to an agent for each test, so an agent does not need its own copy installed to be tested from the panel. The agent copy is for running it by hand on the machine ("direct mode").

## What it does for each game
1. Reads the XML (both layouts: settings inside `<linux>`/`<windows>`, or the older ones at the XML root).
2. Picks the game port like the panel does: from `--port-range` (default 28000-28100) in `--port-increment` steps (default 10), skipping `--avoid-ports` and any port that is really in use, and checking every `<reserve_ports>` port derived from it (port + offset, or port - offset for `subtract`).
3. Installs with SteamCMD (the same directives the agent uses), with rsync through the agent's own installation code (see "rsync installs" below), or through `<post_install>` for games with no Steam app id. Runs `<post_install>` and `<pre_start>`.
4. Starts the game the way the agent does (a `screen` session), waits for it to listen, and asks it for status with the query protocols it knows (Source A2S, Quake getstatus, RakNet, Minecraft, plain TCP) to see if it is joinable.
5. Records processes, listening ports (and which process owns each), RAM, CPU, threads, open files, disk used, console output and game logs.
6. Stops it, waits `--stop-wait` seconds (60), and checks no process and no port is left.
7. Starts it again and checks the same ports and processes come back, then stops and uninstalls it.
8. If it failed on a simple blocker, repairs a COPY of the XML and tests again (see Auto-fix).

## Run it by hand (direct mode)
```
python3 gse_game_test.py --xml-dir /path/to/server_configs --os linux --list
python3 gse_game_test.py --xml-dir /path/to/server_configs --game urban_terror_4 --dry-run
python3 gse_game_test.py --xml-dir /path/to/server_configs --game urban_terror_4,cs2 \
    --work-dir ~/gse-gametest/work --report-dir ~/gse-gametest/reports
```
Run it as the user that runs the game servers, not as root (`--allow-root` overrides). It installs real game files under `--work-dir` and removes them afterwards (`--keep` keeps them, `--purge-work` also removes the SteamCMD cache).

Useful options: `--agent-dir`, `--rsync-binary` (rsync installs only), `--ip`, `--port-range 28000-28100`, `--port-increment 10`, `--avoid-ports 28000,28010`, `--assigned-port 28010`, `--no-autofix`, `--autofix-rounds 2`, `--exclude`, `--force` (re-run a game that has a report), `--stop-wait`, `--startup-timeout`, `--settle`, `--progress-file`.

## The XML must name the game's log
Every game XML has to say where the game writes its log, in `<console_log>` (relative to the game folder), or the panel cannot show it. The tester checks this after the first start: a missing or wrong `<console_log>` is a blocker (stage `log_declared`, verdict `FAIL_LOG_DECLARED`, finding `LOG_NOT_DECLARED` or `LOG_DECLARED_MISSING`) and the log files the game did write are listed in the report.

## rsync installs
A game whose active installer is `rsync` is installed from the file server the way the panel installs it, and the tester does not carry its own copy of that logic. `load_plan()` reads `<rsync_source>` and `<rsync_protect>` for the active platform (a platform block overrides the root; an installer that is not rsync ignores an inherited `<rsync_source>`/`<rsync_protect>`, and an rsync platform ignores the Steam fields the root may still carry). The source must be exactly `rsync://files.vpn.isaserver.net/repository/games/<key>/<linux|windows>/` for the OS under test (trailing slash; no user, port, query, fragment, `..`, encoding or shell characters) and each `<rsync_protect>` line a safe relative path; otherwise the game is `SKIPPED_XML_INVALID`. These are the agent's rules, and `test_rsync_install.py` runs one table of cases through both the tester and the agent's Perl so they cannot drift apart.

The install itself is `GSE/Installation.pm` of the agent (`AgentScripts/GSE/Installation.pm` on Windows), the same file the `start_rsync_install_v2` RPC runs: same validation, same rsync flags, same strict sequence (repository check, pre-install, transfer with retries, payload check, post-install, permissions, executable check), same `protected_files` handling and the same status record. The tester starts it through a small Perl entry inside `gse_game_test.py`, in its own isolated state folder under the work dir, and reads the final record. `<post_install>` runs inside that job, only after a good transfer; the tester does not run it a second time. A failed rsync stays a failure (`FAIL_DOWNLOAD`, with the agent's error code): there is no SteamCMD fallback.

The tester finds the agent code with `--agent-dir`, then `GSE_AGENT_DIR`, then the agent folder it sits in, then agent folders under the home directory; with none found the game is `SKIPPED_NO_AGENT_CODE` (the agent must have the installation contract: `agent_version` reports `install_contract`). `perl` and `rsync` must be installed (`SKIPPED_NO_PERL`, `SKIPPED_NO_RSYNC`). `--rsync-binary` replaces the rsync program; the offline tests use it to point at a wrapper that maps the repository to a local folder.

The tester runs as the unprivileged test user, so the agent's ownership, `sudo` and `chattr` hooks (which `agent_core.pl` sets up) are not exercised and `<lock_files>` is not passed; test those on a real home through the panel.

Each rsync test records six milestones apart, in `report.json` (`milestones`) and in a table at the top of `report.md`. A finished download says nothing about the game:

| milestone | what it means | stage |
|---|---|---|
| `download` | rsync finished with exit code 0 | `download` |
| `payload_validation` | files were installed and the expected executable (`<exe_location>/<exe>`) is present | `payload` |
| `post_install` | the XML's script exited 0 (`skip`: none defined, or never reached) | `post_install` |
| `dedicated_server_startup` | the game started and listens on its ports | `start1`, `start2` |
| `query_response` | a query protocol answered (`warn`: listening but no answer) | `joinable1`, `joinable2` |
| `clean_shutdown` | stop left no process and no port | `stop1`, `stop2` |

A milestone that was never reached is `not_run`. Verdicts: `FAIL_DOWNLOAD`, `FAIL_PAYLOAD` (also written when the executable is missing, with the candidates by name for Auto-fix), `FAIL_POST_INSTALL`, `FAIL_PRE_INSTALL`, `FAIL_INSTALL_SETUP`, `FAIL_INSTALL_FINISH`, `FAIL_INSTALL` (the agent refused the request); the start, stop and restart verdicts are the same as for the other installers. The agent's job log and final record are kept as `install_rsync.log` and `install_rsync_status.json`. SteamCMD and copy tests have no `milestones` section and behave as before.

## Reports
Per game, in `<report-dir>/<game>/`: `report.md` (read this), `report.json` (for scripts and AI), `timeline.log`, `console_run1.log`, `console_run2.log`, `game_logs_run1/`, `game_logs_run2/`, `serverStart.sh`, `post_install.log`, `ldd.txt`, and copies of the config files and the XML. Across games: `summary.json`, `summary.csv`, `summary.md`, `INDEX.md`.

The console output of each start (everything the game prints, captured through its `screen` session) is `console_run1.log` and `console_run2.log`. Game logs are copied to `game_logs_run1/` and `game_logs_run2/`; a file over 1 MB is cut to its last 1 MB.

Verdicts: `PASS`, `PASS_AFTER_FIX`, `PASS_WITH_WARNINGS`, `FAIL_<STAGE>`, `SKIPPED_<WHY>` (no OS section, no installer, installer not automated, XML invalid, not enough disk, no agent code or rsync for an rsync install).

## Auto-fix
When a game fails, the tester looks for causes it can name from the logs and repairs a copy of the XML:

| Problem it finds | Repair |
|---|---|
| The executable is not where the XML says, and exactly one file has that name | sets `<exe>` and `<exe_location>` |
| The server stops for a missing EULA (Minecraft style) | adds `echo "eula=true" > eula.txt` to `<post_install>` |
| `Permission denied` running the executable | adds `chmod +x` to `<pre_start>` |
| The game XML has no `<console_log>`, or names a file the game never wrote | sets `<console_log>` when exactly one `.log` file turns up in the game folder; otherwise lists the candidates and leaves the XML alone |
| The game could not bind its port | tests again on another port block |

It then runs the whole test again with the repaired XML; that second run is the proof. The first attempt is kept in `attempts/`, and the repair is written as `game.xml.diff`, `game.original.xml` and `game.fixed.xml`. The tester never changes the real game XML: someone has to read the diff and apply it. Anything else (missing system libraries, a Steam login token, a display, too little RAM) is reported with the log line and a hint, not repaired.

## From the panel
Billing > Hardware > Game tests. Pick games and agents, press Queue tests. For each pair the panel pushes the tester and the XML to the agent, assigns the game port from 28000-28100 like it does for homes (avoiding the ports in its database), runs the tester detached, follows its progress file, stores the report, and deletes the test folder on the agent. The report, console output and game logs are unpacked into `<panel>/logs/game-tests/test<id>/` (not served by the web server) and can be read on the test's page: click a file to read it (logs open at the end), or download it. One test runs at a time on each agent. See `docs/features/game-tester.md` in the panel repository.

## Steam accounts and Steam Guard
Some Steam apps (Arma 3, BrainBread 2, ...) refuse anonymous logins. Give the tester the account like the panel does:

    printf 'steamuser\nsteampassword\n123AB\n' > ~/steam.cred && chmod 600 ~/steam.cred      # line 3 (Steam Guard code) is optional
    python3 gse_game_test.py --xml arma3.xml --steam-cred-file ~/steam.cred --steamcmd /path/to/agent/steamcmd/steamcmd.sh

(or set GSE_STEAM_USER, GSE_STEAM_PASS, GSE_STEAM_GUARD). `--steam-login auto` (default) tries anonymous first and the account only when Steam refuses;
`anonymous` and `account` force one. The panel passes `--delete-steam-cred-file`, so the file disappears as soon as it is read.
The account is removed from every log and report. Steam Guard: the account is tried without the code first (a cached login on that machine works);
the code is sent only if Steam asks, and codes are single use. If you see `FAIL_STEAM_GUARD`, log in once as the agent user
(`steamcmd +login <user>`, enter the emailed code) so the login is cached, then re-run. Other verdicts: `FAIL_STEAM_LOGIN` (wrong password / rate limit,
not retried), `FAIL_STEAM_NOT_OWNED` (no license for the app). Tests: `python3 -I test_steam_login.py`.

## Tests
`python3 -I test_steam_login.py` (Steam login) and `python3 -I test_rsync_install.py` (rsync plan rules, installs through the agent code against a local fixture, a full run with a tiny fake game; needs `perl` and `/usr/bin/rsync`). Neither contacts a real server.

## Limits
- Windows is not tested yet. The panel lists Windows agents as experimental.
- Installers other than steamcmd, copy and rsync (for example smokinguns) are skipped: `SKIPPED_INSTALLER_UNSUPPORTED`.
- rsync installs need the agent's installation code on the machine; the Windows side of that code (Cygwin rsync, junction checks, ACLs) has not been run on Windows.
- Games that need a Steam login token (GSLT) will start but may not be joinable from the internet; the report says so.
- "Joinable" means the game answered a status query on its port from the same machine. It does not test the firewall from outside.
