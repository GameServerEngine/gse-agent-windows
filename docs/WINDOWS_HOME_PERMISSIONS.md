# Permissions on a Windows agent

The agent runs as its own account (`gameserver`), which is an ordinary user: not in Administrators. Every game server
runs as that account too. The few jobs that need administrator rights go through the **GSE-Root** service
(`root-helper/gse-root.pl`, LocalSystem), the Windows counterpart of `gse-root` on Linux. It is installed by
`root-helper/install-root-helper.sh`, which both installers run, and which can be run again at any time
(`bash /root-helper/install-root-helper.sh gameserver GSE-Agent` as an administrator).

## The jobs of GSE-Root

| Job | Used by | What it does |
| --- | --- | --- |
| `lock PATH`, `unlock PATH` | lock lists, start check | lock: owner Administrators, deny write, change permissions and take ownership for `gameserver`; read and run stay allowed. unlock: the file inherits its folder again, owner `gameserver`. |
| `fix-home PATH [isolate]` | `take_ownership` (before every start, after installs) | owner Administrators for the whole server folder, every file inherits it again, full control for SYSTEM, Administrators and `gameserver`; with `windows_home_acl_isolation` on, inheritance and the broad groups are removed from the folder. |
| `reboot` | the panel's reboot | restart in 10 seconds, at most once an hour. |

PATH must be inside a game server folder (`/home/gameserver/<id>`), with no `..` and no link or junction on the way.
Requests come over a local socket that only `gameserver` can open (the socket file's permissions, and the peer account
is checked again). Each request is logged to `/root-helper/run/gse-root.log`. The agent's side is `GSE::RootClient`;
shell scripts use `perl /AgentScripts/gse_root_client.pl JOB ARGS`.

Every job takes ownership of the file or folder first: files the agent writes carry Cygwin's own entries, owned by
`gameserver`, which even SYSTEM may not change without taking ownership (found on game3 on 2026-12-08).

## What else the installer sets

* `gameserver` may start and stop its own service (agent restart and self-update), and nothing else of the service.
* `gameserver` is in Performance Monitor Users (CPU counters).
* The install root (`C:\GSE\Agent`) and Cygwin's system folders (`bin`, `lib`, `usr`, `sbin`, `etc`, `root-helper`)
  belong to Administrators; other accounts may only read and run them. GSE-Root runs Cygwin's perl as SYSTEM, so
  `gameserver` must not be able to change those files.
* `gameserver` may change its own folders: `AgentScripts`, `home/gameserver`, `restic-jobs`, `backups` and `etc/ftp`
  (closed to every other account: agent key, passwords, game files) and `tmp`, `var`, `logs`, `watchdog`, `scripts`,
  `dev`. Every file in them is taken over and reset once, because Cygwin-style entries block a plain grant.

## Locks and the start check

icacls cannot tell a lock from a deny that stops a game from starting: it prints both a lock and a generic write deny
as `(W)`. The start check and `diagnose_home` therefore read the exact rights with PowerShell `Get-Acl`
(`GSE::FileLock`): a deny of the agent's account blocks only when it takes read, execute, read control, synchronize or a
generic right. A locked file can still be renamed or deleted through its folder (Windows has no per-file way to stop
that while the folder stays writable).

## Logging in

Windows OpenSSH gives administrators their keys from `administrators_authorized_keys`, so `gameserver` can no longer log
in that way. Use an administrator account (for example `leroy`) for maintenance.

## Tests

`tests/gse_root_test.pl` (argument checks and the exact icacls runs), `tests/file_lock_test.pl` (Get-Acl output read on
game3), `tests/diagnose_test.pl`. No Windows needed.
