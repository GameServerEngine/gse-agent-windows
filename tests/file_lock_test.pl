#!/usr/bin/perl
# Tests for GSE::FileLock: the icacls argument lists and the path refusals. Nothing is run, no Windows needed.
use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/../AgentScripts";
use File::Temp qw(tempdir);
use GSE::FileLock qw(safe_relative_lock_path lock_icacls_commands);

my $failures = 0;
sub check { my ($ok, $name) = @_; print(($ok ? "ok" : "FAIL") . " - $name\n"); $failures++ unless $ok; }
sub show { return join(' | ', map { join(' ', @$_) } @_); }

my $file = 'C:\GSE\home\5\server.cfg';
check(show(lock_icacls_commands($file, 'gameserver', 'lock')) eq
	'C:\GSE\home\5\server.cfg /inheritance:d /C /Q | C:\GSE\home\5\server.cfg /deny gameserver:(W) /C /Q',
	'lock: inheritance is copied then removed, then only write is denied (read, execute and delete are not: a delete deny stops Windows from starting the file)');
check(show(lock_icacls_commands($file, 'gameserver', 'unlock')) eq 'C:\GSE\home\5\server.cfg /reset /C /Q',
	'unlock: reset to the inherited permissions');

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
