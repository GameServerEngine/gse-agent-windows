#!/usr/bin/perl
# Tests for GSE::LockList: XML entries plus executables per OS, the container case (no token) and path refusals.
# Same file as in the Linux agent repo. Nothing is locked, no Windows or root needed.
use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/../AgentScripts";
use lib "$Bin/..";
use File::Temp qw(tempdir);
use GSE::LockList qw(build_lock_list safe_relative_lock_path EXECUTABLES_TOKEN);

my $failures = 0;
sub check { my ($ok, $name) = @_; print(($ok ? "ok" : "FAIL") . " - $name\n"); $failures++ unless $ok; }
sub touch { my ($path, $mode) = @_; open(my $fh, '>', $path) or die; close($fh); chmod($mode, $path); }

my $home = tempdir(CLEANUP => 1);
mkdir "$home/bin";
touch("$home/server.exe", 0644);
touch("$home/bin/lib.DLL", 0644);
touch("$home/run.bat", 0644);
touch("$home/lib.so", 0644);
touch("$home/lib.so.1", 0644);
touch("$home/start.sh", 0644);
touch("$home/bin/tool", 0755);
touch("$home/readme.txt", 0644);
touch("$home/server.cfg", 0644);
my $outside = tempdir(CLEANUP => 1);
touch("$outside/evil.exe", 0755);
symlink("$outside/evil.exe", "$home/linked.exe");
symlink($outside, "$home/linkdir");

my $token = EXECUTABLES_TOKEN;
sub list { return join(',', build_lock_list(@_)); }

# Windows
check(list($home, "server.cfg\n$token", 'windows') eq 'server.cfg,bin/lib.DLL,run.bat,server.exe',
	'windows: XML file plus .exe/.dll/.bat, not .so, .sh, plain files or links');
# Linux
check(list($home, "server.cfg\n$token", 'linux') eq 'server.cfg,bin/tool,lib.so,lib.so.1,start.sh',
	'linux: XML file plus .so, .sh and files with the execute bit (not .exe without the bit)');
# Container: the Panel leaves the token out
check(list($home, "server.cfg", 'windows') eq 'server.cfg', 'container (no token): only the XML list');
check(list($home, "", 'linux') eq '', 'container (no token) and empty XML list: nothing');
# Doubles
check(list($home, "server.exe\n$home/server.exe\n$token", 'windows') eq 'server.exe,bin/lib.DLL,run.bat', 'a file named twice is listed once');
# Refusals
check(list($home, "../x\n/etc/passwd\nlinkdir/evil.exe\n", 'linux') eq '', 'linux: .., absolute paths and links out of the home are refused');
check(!defined safe_relative_lock_path($home, 'C:\x', 'windows'), 'windows: a drive path is refused');
check(!defined safe_relative_lock_path($home, 'cfg/*.cfg', 'windows'), 'windows: a wildcard is refused');
check(defined safe_relative_lock_path($home, 'cfg/a:b', 'linux'), 'linux: a colon is a normal character');
check(list($home, $token, 'windows') !~ /evil|linked/, 'executable links are never listed');

print $failures ? "$failures FAILED\n" : "all passed\n";
exit($failures ? 1 : 0);
