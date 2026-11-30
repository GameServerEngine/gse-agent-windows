# Feature: stale agent tests

Original request (2026-11-29, from gse-panel docs/AGENT_PARITY.md item 8): fix the stale tests in the Windows and Linux agent repos; run each suite once and report pass/fail.

Scope: tests only, plus small code fixes where a test found real broken code. Branch `working` only. No push, no network, no VERSION change.
Acceptance: every Perl test in this repo passes, or the failure is recorded as remaining work in gse-panel docs/AGENT_PARITY.md.
Owner: Claude. Branch: working. Baseline commit: see git log at the time of the commit.
Dependencies: none.

## Log

- 2026-11-29 (UTC, Claude): ran each Perl test once with `perl -I. -IAgentScripts`. Failing: `AgentScripts/tests/gamemanager_bot_test.pl` (2 of 12 checks, scenario 5). Cause: the test expected a 30 s crash backoff and CRASHED on the first failed check; GameManager.pm now uses no backoff and confirms a dead game after miss_limit (3) failed checks. Rewrote scenario 5 to the current rule. Result: 12 of 12 pass.
- Other Windows Perl tests pass: gamemanager_desired_state 54, gamemanager_events 32, gamemanager_force_stop 13, inventory_windows, home_acl, ftp_accounts, status_telemetry_windows (all "passed").
- Shell validators run once: pass: container_runtime_foundation, container_rpc_boundary, offline_installer (no: see below), requirements, bundled_perl_env, log_read_safety, startup_acl_contract, screen_cmd_path_guard, game_key_payload_boundary, steamcmd_bootstrap, windows_installer_ftp, update_helper_service_start (SKIP: a real agent is running here). Fail: agent_scripts_layout (doc names the old folder), offline_installer_contract (`is_managed_script_path()` missing), release_update_contract (archive URL message missing). Default_archive_payload tried the network (timed out, then SKIP); not repeated. test_watchdog_linux: 1 pass, 8 fail. windows_run_suite_hidden: needs Windows (`/cygdrive/c/gse-test/wd`). port_validation_smoke: not run (needs approval). These are recorded in gse-panel docs/AGENT_PARITY.md item 8.
- Not committed yet at the time of this entry: CHANGELOG.md, docs/TODO.md (T-row), this record and docs/WORK_STATUS.md.

## Remaining steps

1. Commit on `working` with the attribution lines.
2. The shell validator failures listed above are open work (AGENT_PARITY.md item 8), not fixed here.

Next safe action: check `git status --short` and commit only the files listed here.
