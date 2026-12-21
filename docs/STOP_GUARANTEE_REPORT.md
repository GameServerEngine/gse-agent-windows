# Stop guarantee

When the panel sends Stop or Force Stop for a home, the agent kills every process that belongs to that home's folder and confirms they are gone, whatever state the agent has recorded for it.

## Incident (home 52 on game3, 2026-12-20)
A DayZ server crashed on a mod script error but its processes (cmd.exe launcher, DZSALModServer.exe, DayZServer_x64.exe) never exited. The agent logged "killed launcher / game" at 08:07 although the kill had not worked, and later failed restarts left the status file as FAILED with pid=0 and launcher=0. Stop only killed the recorded PIDs, the port owner and copies of the recorded command's executable, so it found nothing. The panel also hid the Stop button in that state.

## Change
- Stop / Force Stop / start-time cleanup sweep every live process whose ExecutablePath or CommandLine is inside the home folder (GameManagerWin::match_home_procs). The match is on a path boundary, so home 5 never matches home 52. The agent and its ancestors are never killed.
- Kills are verified (GameManagerWin::kill_pid): taskkill /F /T, then each PID alone, then Stop-Process -Force; "killed" is logged only when the process is really gone, otherwise "FAILED to kill pid N".
- Stop works with any recorded state (FAILED, CRASHED, UNKNOWN, pid=0, launcher=0, missing status file). desired is set to STOPPED first. The result is ok only if nothing from the folder remains, the process list was readable and the port is free.
- A start no longer launches on top of old processes that would not die.
- The status file reports stuck processes of a FAILED home (process_running=1, stuck_pids, stuck_reason).
- Tests: AgentScripts/tests/gamemanager_stop_guarantee_test.pl (new), plus extended force-stop and desired-state tests.

## Deploy
Copy AgentScripts/GameManager.pm, GameManagerWin.pm and agent_core.pl to C:\GSE\Agent\AgentScripts and restart the GSE-Agent service. Games are unaffected by an agent restart.
