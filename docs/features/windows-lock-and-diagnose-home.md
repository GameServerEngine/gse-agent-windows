# Windows file lock fix, failure reasons and diagnose_home (1.14.0)

Owner: Claude. Branch: working. Baseline: 1.13.3. Status: implemented and tested (fixtures only), not deployed, not verified on a host.

## Original request
Part 1: Windows file lock blocks games from starting (proven on game3: deny (W) and (W,D) give exit code 5; deny (WD,AD,WEA,WA) starts). Part 2: read-only RPC `diagnose_home` on both agents.

## Done (2026-12-05, Claude)
- GameManager.pm (same file in both agents): `pre_start_check` hook, reason "FAILED: launcher exit code N (...)" via `launcher_exit_text`. Test: tests/gamemanager_start_failure_test.pl.
- GSE/Diagnose.pm (same file in both agents), GSE/LockList.pm (save_lock_list, load_lock_list; same file), diagnose_home registered in agent_core.pl, tests/diagnose_test.pl.
- VERSION and the version constant set to 1.14.0.
- Windows: GSE/FileLock.pm (lock = /inheritance:d, /remove:d, /deny (WD,AD,WEA,WA); parser icacls_blocking_denies), start check `start_blocked_reason` in agent_core.pl, GSE/DiagnoseWin.pm, tests/file_lock_test.pl.

## NOT DONE: files were read-only for the working user (owner leroy, mode 640)
CHANGELOG.md and docs/TODO.md could not be edited. Paste the text below into them.

### CHANGELOG.md, replace the line "## Unreleased" with "## Unreleased" (empty), then "## 1.14.0 (2026-12-05)" above the older Unreleased entries, and add:
- **A game server could not start because its locked file denied too much (exit code 5, "Access is denied"):** the Windows file lock denied `(W)`, which also carries read-control and synchronize rights, so Windows refused to start a locked program. Tested on game3 with copies of `whoami.exe`: deny `(W)`, `(W,D)` and `(WD,AD,WEA,WA,D)` stop the program, deny `(WD,AD,WEA,WA)` lets it start while append and replace stay denied. The lock now removes old deny entries of the account first (this heals files locked by older agents) and then denies exactly `(WD,AD,WEA,WA)`. Delete still works through the folder (accepted for now).
- **A start was not checked for blocking deny entries:** before launching, the agent reads `icacls` for the game program and every file of the lock list; a deny entry of the agent account that blocks read or execute is logged and removed, the correct lock is applied again, and only if that fails the start stops with "start blocked: <file> denies execute for <account>".
- **A failed start did not say why:** the reason was only "Failed to Start: max restarts reached". Now it is "FAILED: launcher exit code 5 (access denied)" (2 and 3: file not found, other codes: the number).
- **New read-only RPC `diagnose_home(home_id)`:** the panel could not see why a home does not start. The agent now answers with status, logs and stale flags, the last 40 agent log lines of the home (passwords hidden), blocking deny entries, ports and owners, game processes, memory, disk and findings with fix hints (`GSE/Diagnose.pm`, `GSE/DiagnoseWin.pm`, `tests/diagnose_test.pl`).

### docs/TODO.md rows (table columns: ID | Type | Item | Status | Owner | GitLab)
| 64 | issue | Windows file lock denied (W) and stopped games from starting (exit code 5). Fixed in 1.14.0: lock denies (WD,AD,WEA,WA) after removing old deny entries (GSE/FileLock.pm). | done | Claude | |
| 65 | todo | Start check for blocking deny entries, failure reason with launcher exit code (GameManager.pm, shared), start_blocked_reason in agent_core.pl. | done | Claude | |
| 66 | todo | Read-only RPC diagnose_home on both agents (GSE/Diagnose.pm shared, DiagnoseWin.pm, tests/diagnose_test.pl). | done | Claude | |
| 67 | need | Deploy to game3 and start server 52 from the panel; check the deny entries are healed (icacls shows (DENY)(W) only from the new explicit rights) and the game starts | open | | |
