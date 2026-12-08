#!/usr/bin/perl
# The Windows gse-root helper (root-helper/gse-root.pl): its argument checks and the exact icacls runs of each job.
# Nothing is run on Windows; the checks use a temporary folder as the game server root.
#   perl tests/gse_root_test.pl
use strict;
use warnings;
use FindBin qw($Bin);
use File::Temp qw(tempdir);

require "$Bin/../root-helper/gse-root.pl";

my $failures = 0;
sub check { my ($ok, $name) = @_; print(($ok ? "ok" : "FAIL") . " - $name\n"); $failures++ unless $ok; }
sub refused { my ($why, @args) = @_; my $r = handle_line(join("\t", @args)); check($r =~ /^2\t/, "refused: $why ($r)"); }
sub show { return join(' | ', map { join(' ', @$_) } @_); }

my $root = tempdir(CLEANUP => 1);
mkdir "$root/homes"; mkdir "$root/homes/951"; mkdir "$root/homes/951/gamefiles"; mkdir "$root/homes/GSP";
open(my $f, '>', "$root/homes/951/gamefiles/server.exe") or die; close $f;
symlink('/etc', "$root/homes/951/gamefiles/link");
symlink("$root/homes/951", "$root/homes/952");
%main::CONF = %main::CONF = (agent_user => 'gameserver', home_root => "$root/homes");

refused('no job', '');
refused('unknown job', 'bash', '-c', 'id');
refused('lock without a path', 'lock');
refused('lock outside the game folders', 'lock', '/etc/passwd');
refused('lock the folder that holds the servers', 'lock', "$root/homes");
refused('lock an agent folder', 'lock', "$root/homes/GSP");
refused('lock through a link', 'lock', "$root/homes/951/gamefiles/link/passwd");
refused('lock with ..', 'lock', "$root/homes/951/../GSP");
refused('relative path', 'lock', 'homes/951/gamefiles/server.exe');
refused('lock a folder', 'lock', "$root/homes/951/gamefiles");
refused('two paths', 'lock', "$root/homes/951/gamefiles/server.exe", "$root/homes/951/gamefiles/server.exe");
refused('fix-home below a game folder', 'fix-home', "$root/homes/951/gamefiles");
refused('fix-home of a linked game folder', 'fix-home', "$root/homes/952");
refused('fix-home with an unknown option', 'fix-home', "$root/homes/951", 'everyone');
refused('reboot with arguments', 'reboot', 'now');
refused('a line break inside an argument', "lock\t$root/homes/951/gamefiles/server.exe\nreboot");

check(eval { main::game_path("$root/homes/951/gamefiles/server.exe", 0) } eq "$root/homes/951/gamefiles/server.exe", 'a game file is accepted');
check(eval { main::game_path("$root/homes/951/", 1) } eq "$root/homes/951", 'a game folder is accepted (trailing slash)');

my $w = 'C:\GSE\Agent\home\gameserver\951\gamefiles\server.exe';
check(show(main::lock_commands($w, 'gameserver')) eq "takeown /F $w /A | $w /reset /C /Q | $w /setowner *S-1-5-32-544 /C /Q | $w /deny gameserver:(WD,AD,WEA,WA,WDAC,WO) /C /Q",
	'lock: back to the folder permissions, owner Administrators, deny write, change permissions and take ownership');
check(show(main::unlock_commands($w, 'gameserver')) eq "takeown /F $w /A | $w /reset /C /Q | $w /setowner gameserver /C /Q", 'unlock: folder permissions, owner the agent account');
my $h = 'C:\GSE\Agent\home\gameserver\951';
check(show(main::fix_home_commands($h, 'gameserver', 0)) eq "takeown /F $h /R /A /D Y | $h /reset /T /C /Q | $h /grant:r *S-1-5-18:(OI)(CI)F *S-1-5-32-544:(OI)(CI)F gameserver:(OI)(CI)F /C /Q",
	'fix-home: owner Administrators, reset, full control for SYSTEM, Administrators and the agent account');
check(scalar(main::fix_home_commands($h, 'gameserver', 1)) == 5, 'fix-home isolate also removes inheritance and the broad groups');

print $failures ? "$failures FAILED\n" : "all passed\n";
exit($failures ? 1 : 0);
