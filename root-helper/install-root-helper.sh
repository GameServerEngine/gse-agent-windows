#!/usr/bin/env bash
# Installs gse-root on a Windows agent (run in the agent's Cygwin bash as an administrator):
#   bash root-helper/install-root-helper.sh [AGENT_USER] [AGENT_SERVICE]     (defaults: gameserver GSE-Agent)
# Afterwards the agent's account is an ordinary user: not in Administrators, its only administrator jobs
# go through the GSE-Root service (LocalSystem), see gse-root.pl. It also:
#   - makes the Cygwin system folders (bin, lib, usr, sbin, etc, root-helper) and the install root
#     changeable only by Administrators and SYSTEM, because GSE-Root runs Cygwin's perl as SYSTEM;
#     the agent's account keeps write access to its own folders (PRIVATE and SHARED below);
#   - lets the agent's account start and stop its own service (agent restart and self-update);
#   - puts the account in Performance Monitor Users (CPU counters without administrator rights).
set -euo pipefail
AGENT_USER="${1:-gameserver}"
AGENT_SERVICE="${2:-GSE-Agent}"
HERE="$(cd "$(dirname "$0")" && pwd)"
HELPER=/root-helper
ICACLS=/cygdrive/c/Windows/System32/icacls.exe
TAKEOWN=/cygdrive/c/Windows/System32/takeown.exe
SC=/cygdrive/c/Windows/System32/sc.exe
NET=/cygdrive/c/Windows/System32/net.exe
PS=/cygdrive/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
ADMINS='*S-1-5-32-544'; SYSTEM='*S-1-5-18'; USERS='*S-1-5-32-545'
# Folders (relative to the Cygwin root) the agent's account may change. PRIVATE ones (agent key, FTP and backup
# passwords, game files) are closed to other accounts; SHARED ones keep the install root's read access for Users.
PRIVATE=(AgentScripts "home/$AGENT_USER" restic-jobs backups etc/ftp)
SHARED=(tmp var logs watchdog scripts dev)

say() { echo "==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
id -G | tr ' ' '\n' | grep -qx 544 || die "run this as an administrator (elevated)"
[[ "$AGENT_USER" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || die "bad account name"
[[ "$AGENT_SERVICE" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || die "bad service name"
getent passwd "$AGENT_USER" >/dev/null || die "no account $AGENT_USER"
ROOT_WIN="$(cygpath -wa /)"; ROOT_WIN="${ROOT_WIN%\\}"

say "Installing the helper in $HELPER"
mkdir -p "$HELPER/run"
[ "$HERE" -ef "$HELPER" ] || cp -f "$HERE/gse-root.pl" "$HELPER/gse-root.pl"
printf 'agent_user=%s\nhome_root=/home/%s\n' "$AGENT_USER" "$AGENT_USER" > "$HELPER/gse-root.conf"

say "Install root: owned by Administrators, read-only for other accounts"
"$ICACLS" "$ROOT_WIN" /setowner "$ADMINS" /C /Q >/dev/null
# Grant first, then cut inheritance: the other order leaves the folder (and Cygwin's bash) to its old explicit entries only.
"$ICACLS" "$ROOT_WIN" /grant:r "$SYSTEM:(OI)(CI)F" "$ADMINS:(OI)(CI)F" "$USERS:(OI)(CI)RX" /C /Q >/dev/null
"$ICACLS" "$ROOT_WIN" /inheritance:r /C /Q >/dev/null
"$ICACLS" "$ROOT_WIN" /remove:g "$AGENT_USER" /C /Q >/dev/null

say "System folders: owner Administrators, inherit the install root (this can take a few minutes)"
for d in bin lib usr sbin etc root-helper; do
	[ -e "/$d" ] || continue
	w="$(cygpath -wa "/$d")"
	"$TAKEOWN" /F "$w" /R /A /D Y >/dev/null 2>&1 || true
	"$ICACLS" "$w" /reset /T /C /Q >/dev/null 2>&1 || true
done
# Files directly in the install root (start scripts and the like).
find / -maxdepth 1 -type f -print0 | while IFS= read -r -d '' f; do
	w="$(cygpath -wa "$f")"; "$ICACLS" "$w" /setowner "$ADMINS" /C /Q >/dev/null 2>&1 || true; "$ICACLS" "$w" /reset /C /Q >/dev/null 2>&1 || true
done

say "Folders $AGENT_USER may change: ${PRIVATE[*]} ${SHARED[*]} (every file is reset, this can take a while)"
# Every file is taken over and reset to inherit from its folder: files written by Cygwin carry their own entries
# (some only for their owner), which a plain grant cannot change.
take_over() {
	"$TAKEOWN" /F "$1" /R /A /D Y >/dev/null 2>&1 || true
	"$ICACLS" "$1" /reset /T /C /Q >/dev/null 2>&1 || true
}
for d in "${PRIVATE[@]}"; do
	mkdir -p "/$d"; w="$(cygpath -wa "/$d")"
	take_over "$w"
	"$ICACLS" "$w" /grant:r "$SYSTEM:(OI)(CI)F" "$ADMINS:(OI)(CI)F" "$AGENT_USER:(OI)(CI)F" /C /Q >/dev/null
	"$ICACLS" "$w" /inheritance:r /C /Q >/dev/null
done
for d in "${SHARED[@]}"; do
	mkdir -p "/$d"; w="$(cygpath -wa "/$d")"
	take_over "$w"
	"$ICACLS" "$w" /grant "$AGENT_USER:(OI)(CI)F" /C /Q >/dev/null
done
# The socket folder: the agent's account may enter it and read the socket file, nothing more.
"$ICACLS" "$(cygpath -wa "$HELPER/run")" /inheritance:r /grant:r "$SYSTEM:(OI)(CI)F" "$ADMINS:(OI)(CI)F" "$AGENT_USER:RX" /C /Q >/dev/null

say "Service GSE-Root (LocalSystem)"
if cygrunsrv -Q GSE-Root >/dev/null 2>&1; then cygrunsrv -E GSE-Root >/dev/null 2>&1 || true; cygrunsrv -R GSE-Root; fi
cygrunsrv -I GSE-Root -d "GSE root helper" -p /usr/bin/perl -a "$HELPER/gse-root.pl" -f "The only administrator jobs of the GSE agent"
cygrunsrv -S GSE-Root

say "$AGENT_USER may start and stop $AGENT_SERVICE"
SID="$("$PS" -NoProfile -Command "(New-Object System.Security.Principal.NTAccount('$AGENT_USER')).Translate([System.Security.Principal.SecurityIdentifier]).Value" | tr -d '\r')"
[[ "$SID" =~ ^S-1-5-21-[0-9-]+$ ]] || die "could not read the SID of $AGENT_USER"
SDDL="$("$SC" sdshow "$AGENT_SERVICE" | tr -d '\r' | grep -m1 '^D:')"
if [[ "$SDDL" != *";;;$SID)"* ]]; then
	if [[ "$SDDL" == *"S:"* ]]; then NEW="${SDDL/S:/(A;;RPWPLCLOCRRC;;;$SID)S:}"; else NEW="$SDDL(A;;RPWPLCLOCRRC;;;$SID)"; fi
	"$SC" sdset "$AGENT_SERVICE" "$NEW" >/dev/null
fi
editrights -u "$AGENT_USER" -a SeServiceLogonRight
"$NET" localgroup "Performance Monitor Users" "$AGENT_USER" /add >/dev/null 2>&1 || true

say "$AGENT_USER leaves Administrators"
"$NET" localgroup Administrators "$AGENT_USER" /delete >/dev/null 2>&1 || true
"$NET" user "$AGENT_USER" | grep -qi '\*Administrators' && die "$AGENT_USER is still in Administrators"
say "Done. Restart $AGENT_SERVICE so it runs without administrator rights: cygrunsrv -E $AGENT_SERVICE; cygrunsrv -S $AGENT_SERVICE"
