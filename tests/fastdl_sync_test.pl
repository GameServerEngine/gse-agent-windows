#!/usr/bin/perl
# Tests for GSE::FastDlSync: which files are served, what they are called, exclude globs, the rsync target check,
# and one staging run (copy, bz2, skip unchanged, prune, symlink refusal). Same file as in the Windows agent repo.
use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/..";
use lib "$Bin/../AgentScripts";
use File::Temp qw(tempdir);
use GSE::FastDlSync qw(fastdl_map_path fastdl_glob_to_regex fastdl_staging_name fastdl_safe_target fastdl_sync);

my $failures = 0;
sub check { my ($ok, $name) = @_; print(($ok ? "ok" : "FAIL") . " - $name\n"); $failures++ unless $ok; }
sub is_name {
	my ($type, $in, $want) = @_;
	my $got = fastdl_map_path($type, $in);
	my $same = (defined $got ? $got : 'undef') eq (defined $want ? $want : 'undef');
	check($same, "$type: $in -> " . (defined $want ? $want : 'skipped'));
}
sub write_file {
	my ($path, $text) = @_;
	open(my $fh, '>', $path) or die "$path: $!";
	print $fh $text;
	close($fh);
}

# Source
is_name('source', 'maps/dm_a.bsp',                 'maps/dm_a.bsp');
is_name('source', 'custom/mypack/materials/a.vmt', 'materials/a.vmt');
is_name('source', 'maps/workshop/1234/a.bsp',      undef);
is_name('source', 'cfg/server.cfg',                undef);
is_name('source', 'maps/dm_a.exe',                 undef);
is_name('source', 'models/../../etc/passwd.txt',   undef);
is_name('source', 'sound/a.WAV',                   'sound/a.WAV');
# GMod (paths are inside garrysmod/)
is_name('gmod', 'addons/cool/models/a.mdl',        'models/a.mdl');
is_name('gmod', 'addons/cool/lua/autorun/a.lua',   'lua/autorun/a.lua');
is_name('gmod', 'lua/a.lua',                       'lua/a.lua');
is_name('gmod', 'data/a.txt',                      undef);
# GoldSrc
is_name('goldsrc', 'halflife.wad',                 'halflife.wad');
is_name('goldsrc', 'sprites/a.spr',                'sprites/a.spr');
is_name('goldsrc', 'maps/a.bsp',                   'maps/a.bsp');
is_name('goldsrc', 'dlls/server.so',               undef);
is_name('goldsrc', 'custom/x/maps/a.bsp',          undef);
is_name('nothing', 'maps/a.bsp',                   undef);

# Staging names
check(fastdl_staging_name('source', 'maps/a.bsp', 10) eq 'maps/a.bsp.bz2', 'source is compressed');
check(fastdl_staging_name('gmod', 'maps/a.bsp', 10) eq 'maps/a.bsp.bz2', 'gmod is compressed');
check(fastdl_staging_name('goldsrc', 'maps/a.bsp', 10) eq 'maps/a.bsp', 'goldsrc is not compressed');
check(fastdl_staging_name('source', 'maps/a.bsp', 150 * 1024 * 1024 + 1) eq 'maps/a.bsp', 'over 150 MB is not compressed');

# Excludes and target
my @ex = fastdl_glob_to_regex('*.vtf maps/test* ;rm');
check(scalar(@ex) == 3, 'three exclude globs kept');
check((grep { 'materials/a.vtf' =~ $_ } @ex) == 1, '*.vtf matches');
check((grep { 'maps/testing.bsp' =~ $_ } @ex) == 1, 'maps/test* matches');
check((grep { 'maps/dm.bsp' =~ $_ } @ex) == 0, 'other files are not excluded');
check(fastdl_safe_target('fastdl@files.example.com:/var/www/fastdl/1/'), 'good target');
check(!fastdl_safe_target('-oProxyCommand=x@h:/p'), 'option as target refused');
check(!fastdl_safe_target('a@b:/p; rm -rf /'), 'shell text refused');
check(!fastdl_safe_target(''), 'empty target is not a target');

# One run on a temporary Source home
my $base = tempdir(CLEANUP => 1);
my $home = "$base/home";
system('mkdir', '-p', "$home/tf/maps/workshop", "$home/tf/cfg", "$base/fastdl");
write_file("$home/tf/gameinfo.txt", 'x');
write_file("$home/tf/maps/a.bsp", 'map data ' x 100);
write_file("$home/tf/maps/b.bsp", 'other');
write_file("$home/tf/maps/workshop/w.bsp", 'skip');
write_file("$home/tf/cfg/server.cfg", 'skip');
write_file("$base/secret.txt", 'secret');
symlink("$base/secret.txt", "$home/tf/maps/link.txt");
my %run = (game_type => 'source', home => $home, stage => "$base/fastdl/7", index_file => "$base/fastdl/7.index.json",
	excludes => '', target => '', key_file => "$base/none");

my $r = fastdl_sync(%run);
check($r->{files} == 2 && $r->{compressed} == 2, 'two files staged and compressed');
check(-f "$base/fastdl/7/maps/a.bsp.bz2" && !-e "$base/fastdl/7/maps/workshop", 'staged names, workshop skipped');
check(!-e "$base/fastdl/7/maps/link.txt.bz2" && !-e "$base/fastdl/7/maps/link.txt", 'symlink was not followed');
check(system("bzip2 -t $base/fastdl/7/maps/a.bsp.bz2") == 0, 'bz2 file is valid');

unlink "$home/tf/maps/b.bsp";
$r = fastdl_sync(%run);
check($r->{pruned} == 1 && !-e "$base/fastdl/7/maps/b.bsp.bz2", 'removed source is pruned');
check($r->{files} == 1, 'one file left');

$r = fastdl_sync(%run, excludes => '*.bsp');
check($r->{files} == 0 && $r->{pruned} == 1, 'exclude removes the file from staging');

$r = fastdl_sync(%run, target => 'u@h.example.com:/x/');
check($r->{pushed} == 0 && $r->{message} =~ /No ssh key/, 'missing key gives a clear error');

print $failures ? "FAILED: $failures\n" : "all passed\n";
exit($failures ? 1 : 0);
