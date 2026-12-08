# Windows file lock fix, failure reasons and diagnose_home (1.14.0)

Owner: Claude. Branch: working. Baseline: 1.13.3. Status: implemented and tested (fixtures only), not deployed, not verified on a host.

## Original request
Part 1: Windows file lock blocks games from starting (proven on game3: deny (W) and (W,D) give exit code 5; deny (WD,AD,WEA,WA) starts). Part 2: read-only RPC `diagnose_home` on both agents.

## Done (2026-12-05, Claude)
- GameManager.pm (same file in both agents): `pre_start_check` hook, reason "FAILED: launcher exit code N (...)" via `launcher_exit_text`. Test: tests/gamemanager_start_failure_test.pl.
- GSE/Diagnose.pm (same file in both agents), GSE/LockList.pm (save_lock_list, load_lock_list; same file), diagnose_home registered in agent_core.pl, tests/diagnose_test.pl.
- VERSION and the version constant set to 1.14.0.
- Windows: GSE/FileLock.pm, start check `start_blocked_reason` in agent_core.pl, GSE/DiagnoseWin.pm, tests/file_lock_test.pl.
- 2026-12-08: locks are done by the GSE-Root service (see docs/WINDOWS_HOME_PERMISSIONS.md); the deny check reads the exact rights with Get-Acl, because icacls prints a lock and a blocking deny the same way.

## Changelog and TODO
Pasted into CHANGELOG.md (1.14.0) and docs/TODO.md on 2026-12-05.
