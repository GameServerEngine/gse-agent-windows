#!/usr/bin/perl
# Tests for GSE::FileLock: reading access entries, blocking denies and the path refusals. Nothing is run, no Windows needed.
use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/../AgentScripts";
use File::Temp qw(tempdir);
use GSE::FileLock qw(safe_relative_lock_path acl_script parse_acl_lines blocking_denies);

my $failures = 0;
sub check { my ($ok, $name) = @_; print(($ok ? "ok" : "FAIL") . " - $name\n"); $failures++ unless $ok; }

# Get-Acl output read on game3 on 2026-12-08 (icacls prints the first two as the same "(W)").
my $d = 'C:\GSE\Agent\home\gameserver\5\gamefiles';
my $text = join("\n",
	"$d\\a.exe\tNULL SID\tDeny\t131192",
	"$d\\a.exe\tGAME3\\gameserver\tDeny\t1048854",      # icacls /deny (W): generic write with SYNCHRONIZE
	"$d\\b.exe\tGAME3\\gameserver\tDeny\t278",          # the old lock (WD,AD,WEA,WA)
	"$d\\c.exe\tGAME3\\gameserver\tDeny\t786710",       # the gse-root lock (WD,AD,WEA,WA,WDAC,WO)
	"$d\\d.exe\tGAME3\\gameserver\tDeny\t1179926",      # (WD,AD,WEA,WA,RC,S)
	"$d\\e.exe\tGAME3\\gameserver\tDeny\t-1610612736",  # generic read + execute (negative as printed for high bits)
	"$d\\f.exe\tGAME3\\other\tDeny\t1179817",
	"$d\\g.exe\tGAME3\\gameserver\tAllow\t2032127",
	"garbage line",
) . "\n";
my $acl = parse_acl_lines($text);
check(scalar(keys %$acl) == 7, 'one entry list per path, the line without a number is skipped');
check(blocking_denies($acl->{"$d\\a.exe"}, 'gameserver') == 1, 'a generic write deny (with synchronize) blocks; NULL SID is ignored');
check(!blocking_denies($acl->{"$d\\b.exe"}, 'gameserver'), 'the old lock does not block');
check(!blocking_denies($acl->{"$d\\c.exe"}, 'GAMESERVER'), 'the gse-root lock does not block (account name case does not matter)');
check(blocking_denies($acl->{"$d\\d.exe"}, 'gameserver'), 'a read control deny blocks');
check(blocking_denies($acl->{"$d\\e.exe"}, 'gameserver'), 'generic rights block (high bits read back from a negative number)');
check(!blocking_denies($acl->{"$d\\f.exe"}, 'gameserver'), 'a deny of another account is ignored');
check(!blocking_denies($acl->{"$d\\g.exe"}, 'gameserver'), 'an allow entry is ignored');
check(!blocking_denies(undef, 'gameserver'), 'no entries block nothing');
my @shown = blocking_denies($acl->{"$d\\a.exe"}, 'gameserver');
check($shown[0] eq 'GAME3\\gameserver:(DENY)(0x00100116)', 'the blocking entry is shown with its rights');
my $script = acl_script("C:\\a b\\it's.exe");
check(index($script, "'C:\\a b\\it''s.exe'") >= 0 && $script =~ /Get-Acl -LiteralPath/, 'acl_script quotes paths for PowerShell');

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
