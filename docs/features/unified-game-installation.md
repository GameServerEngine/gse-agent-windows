# Feature: unified game installation, agent side (native rsync install, contract v2)

Original request (2026-12-03, Phase 2 of `docs/plans/unified-game-installation-spec.md` in the panel worktree): implement the versioned RPC `start_rsync_install_v2`, `installation_status` and `installation_cancel`, the shared installation module and strict failure handling in both agents, with the same contract on Windows and Linux.

Scope: this agent repo only (the other agent is a separate commit). The panel, the XML catalog, billing, the game tester and the file server are not touched. No release, no version bump, no deploy, no contact with a game host or the file server.
Acceptance: the spec's agent tests (section 27) pass here; parts that need Windows are marked REQUIRES-WINDOWS and are not claimed as passed.
Owner: Claude. Branch/worktree: `feature/unified-game-installation`, `/home/dev/projects/gse-agent-windows-unified-install`. Baseline commit: `34ad52a` (Linux) / `0c58538` (Windows).
Dependencies: the panel's Phase 3 must call `agent_version` first, then `start_rsync_install_v2`, then poll `installation_status`.

## Contract (identical in the Linux and the Windows agent)

This section is the same text in both agent repos. The shared code is `GSE/Installation.pm` (Linux) and `AgentScripts/GSE/Installation.pm` (Windows), byte for byte the same file. Everything OS specific is in `GSE/InstallationAdapter.pm`, which is a different file in each agent. `tests/installation_test.pl` (same file in both repos) fails when the core differs from `tests/installation_core.sha256` or from the other agent's copy.

### RPC `start_rsync_install_v2`

Arguments, in this order, each encrypted like the other RPCs, then the usual encryption check last:

| # | Name | Meaning |
|---|---|---|
| 1 | `home_id` | digits only |
| 2 | `management_home` | absolute folder that contains `gamefiles` (the agent derives `<management_home>/gamefiles`; never send the gamefiles folder) |
| 3 | `game_key` | required; one safe name (`[A-Za-z0-9][A-Za-z0-9._-]{0,63}`); must equal the key in `rsync_source` |
| 4 | `rsync_source` | exactly `rsync://files.vpn.isaserver.net/repository/games/<game_key>/<linux or windows>/` for this agent's OS, trailing slash |
| 5 | `exec_folder_path` | working folder of the game; relative to gamefiles, or absolute inside it; may be empty |
| 6 | `exec_path` | game executable, same rules; checked after the install; may be empty |
| 7 | `precmd` | pre-install script text (bash); may be empty |
| 8 | `postcmd` | post-install script text (bash); may be empty |
| 9 | `files_to_lock_unlock` | the XML `lock_files` text; only these files are unlocked before and locked after |
| 10 | `protected_files` | one safe relative path per line (see below); may be empty |
| 11 | `install_mode` | `install`, `update` or `repair` (empty means `update`) |

`{NEWLINE_TOKEN}` in `precmd`, `postcmd`, `files_to_lock_unlock` and `protected_files` is turned into a new line, like the other RPCs.

Reply (a plain number, as `start_rsync_install` returns):

- `1` accepted. The installation is **not** finished; read `installation_status`.
- `0` rejected (bad arguments, or another installation is running for the home). The reason is in the agent log and in `installation_status` field `last_rejection` (`error_code`, `error_message`, `at`).
- `-1` the worker process could not be started (the job is recorded as failed, code `worker_start_failed`).
- The text `Bad Encryption Key` when the encryption check fails (as in every RPC).

An argument count other than 11 is rejected with `0`. The panel must treat anything other than `1` as not started, and never fall back to SteamCMD.

Rejection codes: `invalid_home_id`, `invalid_game_key`, `invalid_rsync_source`, `source_key_mismatch`, `invalid_management_home`, `management_home_is_gamefiles`, `gamefiles_escapes_home`, `invalid_exec_folder_path`, `invalid_exec_path`, `invalid_protected_files`, `invalid_install_mode`, `rsync_missing`, `installation_in_progress`.

The legacy `start_rsync_install`, `rsync_progress` (`du -sk`) and `stop_update` are unchanged.

### RPC `installation_status(home_id, [installation_id])`

Both arguments encrypted, then the encryption check. With an empty or missing `installation_id` the latest installation of the home is returned. The reply is a structure of text fields (the same shape as `agent_version`; the panel decodes it like the other component replies):

`success` (`1`/`0`), `status` (`ok`, `not_found` or `bad_encryption`), `message`, and for `ok`:

`installation_id`, `home_id`, `game_key`, `installer` (`rsync`), `state`, `phase`, `progress_percent`, `bytes_transferred`, `started_at`, `updated_at`, `completed_at`, `exit_code`, `error_code`, `error_message`, `attempt`, `install_mode`, `log_tail` (last 4 KB of the job log), `installation_json` (the whole record, including `last_rejection`, as JSON). Empty text means no value. Times are UTC, `YYYY-MM-DDTHH:MM:SSZ`.

A job that has no worker and no final state is reported `interrupted` (error code `worker_missing`), never `completed`. Reading the status also puts the file protection back for such a job.

`progress_percent` comes from rsync's `--info=progress2` with `--no-inc-recursive`, so the file list is complete first and the percentage is reliable. It stays empty until rsync reports one, and is `100` only for a completed job.

### RPC `installation_cancel(home_id, [installation_id])`

Same arguments. Asks that one installation to stop and waits up to 20 seconds for its worker to record the result. Reply fields: `success`, `status` = `cancelled`, `cancelling` (still stopping), `already_finished` or `not_found`, `message`, plus the status fields above. It stops only that job's process group (rsync and script children), never runs post-install, restores file protection, records `cancelled` and releases the home lock. Game server processes are never touched. If the worker is already gone, the cancel itself finishes the record.

### Capability

`agent_version` additionally returns `rsync_install_v2` = `1` and `install_contract` = `1`. The panel must see both before it calls `start_rsync_install_v2`. An older agent answers without them (or with an XML-RPC fault for the new methods).

### States

`pending` → `preparing` → `pre_install` → `downloading` → `verifying` → `post_install` → `finalizing` → `completed`; any state can end in `failed`, `cancelled` or `interrupted`. A state never goes backwards and a final state never changes. `phase` names the step: `accepted`, `prepare_destination`, `repository_check`, `unlock_files`, `pre_install`, `rsync`, `verify_payload`, `post_install`, `permissions`, `verify_runtime`, `restore_protection`, `done`. On failure `phase` is the phase that failed.

Error codes: `prepare_failed`, `connection_failed` (rsync 10), `protocol_error` (12), `partial_transfer` (23), `source_vanished` (24), `transfer_timeout` (30 or the time limit), `connection_timeout` (35), `rsync_failed` (any other), `repository_empty`, `unlock_failed`, `pre_install_failed`, `pre_install_timeout`, `post_install_failed`, `post_install_timeout`, `payload_empty`, `permissions_failed`, `executable_missing`, `worker_terminated`, `worker_missing`, `worker_start_failed`, `internal_error`, `cancelled`.

### Steps (spec section 18)

1. Validate the request (agent side, all of it). 2. Take the per-home lock (a held `flock`; a second job for the same home is rejected, other homes run at the same time; a dead worker releases the lock by itself). 3. Write the status record. 4. Prepare the destination. 5. Check the repository (`rsync --list-only`, must list something). 6. Unlock only the files in `files_to_lock_unlock`. 7. Run the pre-install script. 8. Its exit code must be 0. 9. Run rsync. 10. The exit code must be 0 (transient codes 10, 12, 24, 30, 35, 255 and the time limit are tried up to 3 times, 15 s apart). 11. The gamefiles folder must hold files. 12. Run the post-install script, only after step 10 succeeded. 13. Its exit code must be 0. 14. Apply permissions (adapter). 15. `exec_path`, when given, must exist. 16. Put the file protection back. 17. Record `completed`. 18. Release the lock.

On failure or cancellation steps 12 to 15 are skipped, the failed phase and exit code are recorded, protection is restored, the lock is released, the log is kept, and customer files are not deleted. Partial downloads stay in `.gse-rsync-partial` inside gamefiles so the next run resumes them. An in-place rsync update is **not atomic**: after a failed update the game must not be treated as ready. To repair, run the installation again (`install_mode` `repair` also compares file contents with `--checksum`).

Pre-install and post-install are bash scripts written to the job folder (not gamefiles) and run with the gamefiles folder as working directory, with `GSE_HOME_ID`, `GSE_GAME_KEY`, `GSE_MANAGEMENT_HOME`, `GSE_GAMEFILES` and `GSE_INSTALLATION_ID` in the environment. Only the exit code is checked, so scripts with several commands must stop on their own errors. Time limit 30 minutes each.

### rsync command

An argument list, never a shell. The rsync binary is `/usr/bin/rsync` (Linux package; the Cygwin rsync bundled with the Windows agent), run as the agent's own account, never as root.

```
rsync --archive --no-owner --no-group --safe-links --partial --partial-dir=.gse-rsync-partial
      --contimeout=30 --timeout=600 --no-inc-recursive --info=progress2 --stats
      [--checksum when install_mode is repair]
      [--exclude=/<protected path> ...]
      <rsync_source> <management_home>/gamefiles/
```

Never used: `--delete`, `--delete-excluded`, `--inplace`, `--copy-links`, `--update`, `--compress`, and no option from the XML or the RPC. `--no-inc-recursive` is added to the spec's baseline so progress is reliable. A symlink inside gamefiles that the source replaces with a folder is replaced, not followed.

### Source and path validation

`rsync_source` must be exactly the form above. Refused: other hosts, other schemes, user info, ports, query, fragment, `%` encoding, `..`, shell characters, spaces, backslashes, an empty or reserved key (`logs`, `tmp`, `metadata`, names starting with a dot or underscore, device names), a missing trailing slash, the other OS directory, and any path below the OS directory.

`management_home` must be absolute, free of `..` and control characters, an existing folder at least two levels below the root, not the agent's own folder (or inside it, or containing it), and not itself named `gamefiles`. Its real path is used. `<management_home>/gamefiles` must not be a symlink (Windows: junction or other reparse point) and must resolve to itself. `exec_folder_path` and `exec_path` must stay inside gamefiles.

### `protected_files`

One relative path per line; blank lines ignored; at most 200. A trailing `/` marks a folder, which protects everything below it. Refused: absolute paths, drive letters, `..` or `.` segments, `//`, backslashes, control characters, `*`, `?`, `[`, `]`, `:`, `"`, `<`, `>`, `|`, the name `.gse-rsync-partial`. One bad line rejects the whole request (`invalid_protected_files`). Behaviour: the main transfer excludes every protected path (so an existing protected file or folder is never overwritten), then a second pass with `--ignore-existing` installs the protected paths that are missing. Nothing is ever deleted.

### Storage

`<agent folder>/installations/home_<home_id>/`: `install.lock`, `latest.json`, `last_rejection.json`, and one folder per installation (`status.json` written atomically, `job.json` private data for recovery, `install.log`, the script files, `cancel` flag). The newest 10 are kept. Nothing authoritative is stored in gamefiles. The per-job log replaces the shared `rsync_update_generic.log` for v2.

## Windows adapter (`AgentScripts/GSE/InstallationAdapter.pm`, hooks set in `AgentScripts/agent_core.pl`)

- rsync is the bundled Cygwin `/usr/bin/rsync`, run by the agent's service account. `v2` requires `game_key` and does **not** use `resolve_payload_root_for_current_rpc_without_decrypt`.
- `prepare_destination` uses `check_b4_chdir`. `unlock_files` / `lock_files` use the existing `apply_lock_list` (`GSE::LockList` + `GSE::FileLock`, icacls) with gamefiles as the home, for the listed files only.
- `apply_permissions` gives `.exe .bat .cmd .com` files the execute bit, then runs `take_ownership` on the management home only (`GSE::HomeAcl`; it keeps the service account, execution, FTP and customer file management, and does not turn isolation off).
- `is_link` treats a Cygwin symlink or an NTFS reparse point (junction, native symlink) as a link, using `fsutil reparsepoint query`.
- `terminate_tree` signals the process group, then runs `taskkill /PID <winpid> /T /F` if it is still alive.
- `to_posix_path` converts `C:\...` to a Cygwin path with `cygpath -u`.

## Windows-only items (REQUIRES-WINDOWS: written, **not run** on Windows)

- Junction/reparse-point refusal of `gamefiles` (`fsutil`).
- ACLs after an install (`take_ownership`, icacls) for the service account, FTP and customer file management; lock/unlock through icacls.
- `taskkill /T` of native Windows children of a pre/post script.
- The bundled Cygwin rsync with the flag list (in particular `--no-inc-recursive`, `--partial-dir`, `--safe-links`), Windows symlink support, case-insensitive name clashes and invalid Windows file names in a package.
- `cygpath` conversion of `C:\` paths, `flock` and `fork`/`setsid` of the detached worker under Cygwin, running as the GSE-Agent service account.

## Verified on Linux only (this host, Ubuntu, rsync 3.2.8)

`tests/installation_test.pl` (220 checks, REQUIRES-WINDOWS lines printed, not counted) runs the same core with this Windows adapter against a local fixture; the Windows hooks in `agent_core.pl` are replaced by recording hooks. `AgentScripts/agent_core.pl` was syntax-checked with stub config modules.

## Game tester (tester 1.4.0)

`scripts/game-tester/gse_game_test.py` installs rsync games by running this agent's `GSE/Installation.pm` (`accept_job` and the run loop of `start_rsync_install_v2`) in a small perl entry, so it does not carry its own rsync logic. `load_plan()` reads `rsync_source` and `rsync_protect` only when the platform's active installer is `rsync`; the source is checked with the spec 17.1 rules. Reports list six milestones (download, payload validation, post-install, dedicated server startup, query response, clean shutdown); a milestone never reached is `not_run`. Tests: `scripts/game-tester/test_rsync_install.py` (32 tests, local rsync fixture, no network). Linux and Windows copies of the tester are byte-identical. Not verified: the Windows adapter on Windows, the hooks (sudo, chattr, ownership) that run only inside the agent, and any install from the real file server.

## Checkpoints (append only)

### 2026-12-03 07:55 UTC, Claude, Windows agent: implementation finished, not committed yet

- Read: both AGENTS.md, both TODO/WORK_STATUS, the spec (sections 9, 10, 14 to 20, 27, 29), the agents' `start_rsync_install`, `stop_update`, `agent_version`, lock-list and ownership code.
- Implemented: shared core, Windows adapter, three RPCs and the capability fields. Decisions: scalar replies for the start RPC (1/0/-1), structured replies for status and cancel (the existing base64 struct shape); the job id is made by the agent and read with `installation_status`; a rejection is stored as `last_rejection` so the reason is readable; the home lock is a `flock` held by the detached worker; `exec_path` is checked after post-install (it may be created by it); `install_mode` values are `install`, `update`, `repair`.
- Files changed:
- `AgentScripts/GSE/Installation.pm` (new, shared core), `AgentScripts/GSE/InstallationAdapter.pm` (new, Windows adapter)
- `AgentScripts/agent_core.pl`: `use` lines, 3 dispatch entries, `start_rsync_install_v2`, `installation_status`, `installation_cancel`, adapter `configure(...)`, capability fields in `agent_version`
- `tests/installation_test.pl`, `tests/installation_core.sha256` (new)
- `CHANGELOG.md`, `docs/TODO.md`, `docs/WORK_STATUS.md`, `docs/features/unified-game-installation.md`
- Commands: `perl tests/installation_test.pl`; every `tests/*_test.pl`, `tests/validate_*.pl|sh` (Windows also `AgentScripts/tests/*_test.pl`); `perl -I<stubs> -c agent_core.pl`; `tools/agent_parity_check.py` from the panel worktree (read only).
- Results: `perl tests/installation_test.pl`: 220 passed, 0 failed (2 REQUIRES-WINDOWS items not counted). All other Perl tests and shell validators pass except the three baseline failures `validate_agent_scripts_layout.sh`, `validate_offline_installer_contract.sh`, `validate_release_update_contract.sh` (unchanged); `validate_default_archive_payload.sh` SKIPs (no network). Parity checker: counters unchanged from the baseline (171 differences, 73 different, 61 only Linux, 37 only Windows; RPC methods 78 to 81 in both); it still reports DRIFT against the baseline limit 165, which was already the case before this work.
- Not done: Windows run of the REQUIRES-WINDOWS items; a real transfer from the file server; panel integration (Phase 3).
- Next action: commit this phase (`Phase 2: native rsync install RPC (v2)`), then Phase 3 in the panel; then run the Windows items on a Windows test host before any Phase 4 pilot.
- 08:10 UTC: found that the agent's Frontier forking server sets SIGCHLD to IGNORE, which breaks waitpid in the detached worker; the core now restores DEFAULT in start_job and in the worker, and the test runs the detached cases with SIGCHLD ignored (it fails 7 checks without the fix). Core hash file updated in both repos.

### 2026-12-03 10:10 UTC, Claude, game tester 1.4.0

Tester work finished and committed after the CLI session stopped on the usage limit. Tests run here: test_rsync_install.py 32 OK, installation_test.pl 220 passed 0 failed, the other suites at baseline.
