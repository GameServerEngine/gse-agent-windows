#!/usr/bin/perl
# Tests for GSE::FileLock: the icacls argument lists and the path refusals. Nothing is run, no Windows needed.
use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/../AgentScripts";
use File::Temp qw(tempdir);
use GSE::FileLock qw(safe_relative_lock_path lock_icacls_commands icacls_blocking_denies);

my $failures = 0;
sub check { my ($ok, $name) = @_; print(($ok ? "ok" : "FAIL") . " - $name\n"); $failures++ unless $ok; }
sub show { return join(' | ', map { join(' ', @$_) } @_); }

my $file = 'C:\GSE\home\5\server.cfg';
check(show(lock_icacls_commands($file, 'gameserver', 'lock')) eq
	'C:\GSE\home\5\server.cfg /inheritance:d /C /Q | C:\GSE\home\5\server.cfg /remove:d gameserver /C /Q | C:\GSE\home\5\server.cfg /deny gameserver:(WD,AD,WEA,WA) /C /Q',
	'lock: inheritance is copied then removed, old deny entries are removed, then only the four write rights are denied (a deny with W or D stops Windows from starting the file)');
check(show(lock_icacls_commands($file, 'gameserver', 'unlock')) eq 'C:\GSE\home\5\server.cfg /reset /C /Q',
	'unlock: reset to the inherited permissions');

# The deny check reads captured icacls output.
my $exe = 'C:\GSE\home\5\gamefiles\server.exe';
my $old_lock = "$exe GAME3\\gameserver:(DENY)(W,DC)\n"
	. "                              NT AUTHORITY\\SYSTEM:(I)(F)\n"
	. "                              BUILTIN\\Administrators:(I)(F)\n"
	. "                              NULL SID:(DENY)(Rc,S,DC)\n\n"
	. "Successfully processed 1 files; Failed processing 0 files\n";
my @found = icacls_blocking_denies($old_lock, $exe, 'gameserver');
check(@found == 1 && $found[0] eq 'GAME3\gameserver:(DENY)(W,DC)', 'an old lock (DENY)(W,DC) of the agent account is blocking');
check(!icacls_blocking_denies("$exe NULL SID:(DENY)(Rc,S,DC)\n", $exe, 'gameserver'), 'a NULL SID deny is not the agent account');
check(icacls_blocking_denies("$exe GAME3\\gameserver:(DENY)(W,D)\n", $exe, 'gameserver'), '(DENY)(W,D) is blocking');
check(icacls_blocking_denies("$exe GAME3\\gameserver:(DENY)(Rc,S)\n", $exe, 'GAMESERVER'), 'read control and synchronize denies are blocking (case and domain do not matter)');
check(icacls_blocking_denies("$exe GAME3\\gameserver:(DENY)(X)\n", $exe, 'gameserver'), 'an execute deny is blocking');
check(icacls_blocking_denies("$exe GAME3\\gameserver:(DENY)(GA)\n", $exe, 'gameserver'), 'a generic all deny is blocking');
check(!icacls_blocking_denies("$exe GAME3\\gameserver:(DENY)(WD,AD,WEA,WA)\n   NT AUTHORITY\\SYSTEM:(I)(F)\n", $exe, 'gameserver'), 'the new lock (WD,AD,WEA,WA) is not blocking');
check(!icacls_blocking_denies("$exe GAME3\\other:(DENY)(W)\n", $exe, 'gameserver'), 'a deny of another account is ignored');
check(!icacls_blocking_denies("$exe GAME3\\gameserver:(I)(F)\n", $exe, 'gameserver'), 'an allow entry is ignored');
check(icacls_blocking_denies("C:\\Program Files\\g\\a.exe GAME3\\gameserver:(DENY)(W,DC)\n", 'C:\Program Files\g\a.exe', 'gameserver'), 'a path with spaces is cut off before the entry');
check(icacls_blocking_denies("   GAME3\\gameserver:(DENY)(OI)(CI)(R)\n", '', 'gameserver'), 'inheritance flags are not rights, R is');
check(!icacls_blocking_denies('', $exe, 'gameserver'), 'empty output blocks nothing');

my $home = tempdir(CLEANUP => 1);
mkdir "$home/cfg";
open(my $fh, '>', "$home/cfg/a.cfg") or die; close($fh);
my $outside = tempdir(CLEANUP => 1);
open($fh, '>', "$outside/secret.txt") or die; close($fh);
symlink($outside, "$home/link");

check(safe_relative_lock_path($home, 'cfg/a.cfg') eq 'cfg/a.cfg', 'a relative file is accepted');
check(safe_relative_lock_path($home, "$home/cfg/a.cfg") eq 'cfg/a.cfg', 'a path that starts with the home is made relative');
check(safe_relative_lock_path($home, 'cfg\a.cfg') eq 'cfg/a.cfg', 'backslashes are accepted');
check(!defined safe_relative_lock_path($home, '../x'), '.. is refused');
check(!defined safe_relative_lock_path($home, 'cfg/../../x'), '.. in the middle is refused');
check(!defined safe_relative_lock_path($home, '/etc/passwd'), 'an absolute path is refused');
check(!defined safe_relative_lock_path($home, 'C:\Windows\x'), 'a drive path is refused');
check(!defined safe_relative_lock_path($home, "$outside/secret.txt"), 'an absolute path outside the home is refused');
check(!defined safe_relative_lock_path($home, 'cfg/*.cfg'), 'a wildcard is refused');
check(!defined safe_relative_lock_path($home, ''), 'an empty line is refused');
check(!defined safe_relative_lock_path($home, 'link/secret.txt'), 'a link that points out of the home is refused');

print $failures ? "$failures FAILED\n" : "all passed\n";
exit($failures ? 1 : 0);
