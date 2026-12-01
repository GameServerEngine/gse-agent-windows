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

# Only the XML list is locked, with or without the old executables line from an older Panel
check(list($home, "server.cfg\n$token", 'windows') eq 'server.cfg', 'windows: the old executables line is ignored, only the XML list is locked');
check(list($home, "server.cfg\n$token", 'linux') eq 'server.cfg', 'linux: the old executables line is ignored, only the XML list is locked');
check(list($home, "server.cfg", 'windows') eq 'server.cfg', 'only the XML list');
check(list($home, "", 'linux') eq '', 'empty XML list: nothing');
check(list($home, $token, 'windows') eq '', 'the old executables line alone: nothing');
# Doubles
check(list($home, "server.exe\n$home/server.exe\n", 'windows') eq 'server.exe', 'a file named twice is listed once');
# Refusals
check(list($home, "../x\n/etc/passwd\nlinkdir/evil.exe\n", 'linux') eq '', 'linux: .., absolute paths and links out of the home are refused');
check(!defined safe_relative_lock_path($home, 'C:\x', 'windows'), 'windows: a drive path is refused');
check(!defined safe_relative_lock_path($home, 'cfg/*.cfg', 'windows'), 'windows: a wildcard is refused');
check(defined safe_relative_lock_path($home, 'cfg/a:b', 'linux'), 'linux: a colon is a normal character');

print $failures ? "$failures FAILED\n" : "all passed\n";
exit($failures ? 1 : 0);
