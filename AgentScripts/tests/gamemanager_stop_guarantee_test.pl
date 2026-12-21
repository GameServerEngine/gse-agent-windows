#!/usr/bin/perl
# Stop guarantee: Stop and Force Stop kill every process from the home folder, whatever the status
# file says, never touch another home, and report failure when a kill does not take effect or the
# process list cannot be read. Mock process tables only: no real processes.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin;
use lib "$FindBin::Bin/..";
require GameManager;
require GameManagerWin;

my $G = 'C:\\GSE\\Agent\\home\\gameserver';
my $root = tempdir(CLEANUP => 1);
# The status files live in a temp folder; the process paths use the Windows home layout.
make_path("$root/$_") for (5, 52);
my (@table, @killed, $unreadable, %immortal, @log);
sub row { my ($pid, $ppid, $name, $path, $cmd) = @_; return { ProcessId => $pid, ParentProcessId => $ppid, Name => $name, ExecutablePath => $path, CommandLine => $cmd }; }
sub alive { my ($pid) = @_; return scalar grep { $_->{ProcessId} == $pid } @table; }
sub kill_tree { my ($pid) = @_; my @gone = ($pid); my $more = 1;
	while ($more) { $more = 0; for my $r (@table) { if (grep({ $_ == $r->{ParentProcessId} } @gone) && !grep({ $_ == $r->{ProcessId} } @gone)) { push @gone, $r->{ProcessId}; $more = 1; } } }
	@table = grep { my $p = $_->{ProcessId}; $immortal{$p} || !grep { $_ == $p } @gone } @table; }
sub manager {
	return GameManager->new(
		state_dir => $root, dir_for => sub { "$root/$_[0]" }, now => sub { 1000 },
		pid_alive => sub { alive($_[0]) ? 1 : 0 },
		pid_executable_matches => sub { 1 },
		port_listening => sub { 0 }, port_owner_pids => sub { () },
		# The real matcher runs over the mock table; the home folder is the Windows path of the id.
		home_procs => sub { my ($dir) = @_; return undef if $unreadable; my ($id) = $dir =~ m{/(\d+)$};
			return GameManagerWin::match_home_procs(\@table, "$G\\$id", 4242); },
		protected_pids => sub { (4242) },
		kill_pid => sub { my ($pid) = @_; push @killed, $pid; kill_tree($pid); 1 },
		sleep => sub { }, port_free_wait => 0, log => sub { push @log, $_[0] },
	);
}
sub set_status { my ($gm, $id, %f) = @_; my $h = $gm->read_state($id); $h->{$_} = $f{$_} for keys %f; $gm->write_state($h); }
sub reset_table {
	@killed = (); @log = (); %immortal = (); $unreadable = 0;
	@table = (
		row(100, 4, 'System', '', ''),
		row(4242, 900, 'perl.exe', 'C:\\GSE\\Agent\\bin\\perl.exe', 'perl agent_core.pl'),
		# home 52: DZSALModServer wrapper gone, orphaned launcher cmd.exe and game
		row(10540, 1, 'cmd.exe', 'C:\\Windows\\System32\\cmd.exe', "cmd.exe /c $G\\52\\serverStart.bat"),
		row(11360, 10540, 'DayZServer_x64.exe', "$G\\52\\gamefiles\\DayZServer_x64.exe", "\"$G\\52\\gamefiles\\DayZServer_x64.exe\" -port=2300"),
		row(11400, 11360, 'conhost.exe', 'C:\\Windows\\System32\\conhost.exe', '\\??\\C:\\Windows\\system32\\conhost.exe 0x4'),
		row(12000, 1, 'bec.exe', 'D:\\tools\\bec.exe', "bec.exe -f $G\\52\\bot\\Config.cfg"),
		# home 5 (must never match 52, and 52 never 5)
		row(500, 1, 'cmd.exe', 'C:\\Windows\\System32\\cmd.exe', "cmd.exe /c \"$G\\5\\serverStart.bat\""),
		row(501, 500, 'game.exe', "$G\\5\\gamefiles\\game.exe", "$G\\5\\gamefiles\\game.exe"),
		# lookalikes
		row(600, 1, 'game.exe', "$G\\5.old\\gamefiles\\game.exe", "$G\\5.old\\gamefiles\\game.exe"),
		row(601, 1, 'notepad.exe', 'C:\\Windows\\notepad.exe', 'notepad.exe C:\\notes\\52\\a.txt'),
	);
}

my $gm = manager();

# ---- matcher ----
reset_table();
my $m52 = GameManagerWin::match_home_procs(\@table, "$G\\52", 4242);
is_deeply([ map { $_->{pid} } @$m52 ], [ 10540, 11360, 12000 ], 'home 52: cmd line launcher, game exe and bot found by path or command line');
my $m5 = GameManagerWin::match_home_procs(\@table, "$G\\5", 4242);
is_deeply([ map { $_->{pid} } @$m5 ], [ 500, 501 ], 'home 5 does not match 52 or 5.old');
is_deeply([ map { $_->{pid} } @{ GameManagerWin::match_home_procs(\@table, "$G\\52", 10540) } ], [ 11360, 12000 ], 'protected PIDs are never returned');
is_deeply([ GameManagerWin::protected_from_table(\@table, 11400) ], [ 1, 10540, 11360, 11400 ], 'ancestors of the agent are protected');

# ---- orphans with pid=0 / launcher=0 / FAILED are killed by Stop ----
reset_table();
set_status($gm, 52, state => 'FAILED', pid => 0, launcher => 0, desired => 'RUNNING', port => 2300, process_running => 1,
	command => "$G\\52\\gamefiles\\DZSALModServer.exe", reason => 'FAILED: launcher exit code 1');
my $r = $gm->stop(52);
ok($r->{ok}, 'stop succeeds with pid=0, launcher=0, state FAILED');
ok(!alive(10540) && !alive(11360) && !alive(12000), 'orphan launcher, game and bot are gone');
ok(alive(500) && alive(501) && alive(600) && alive(601) && alive(4242), 'home 5, lookalikes and the agent are untouched');
ok(!(grep { $_ == 500 || $_ == 501 || $_ == 4242 } @killed), 'no kill call for another home or the agent');
my $s = $gm->read_state(52);
is($s->{state}, 'STOPPED', 'state STOPPED'); is($s->{desired}, 'STOPPED', 'desired STOPPED'); is($s->{stuck_pids}, '', 'no stuck pids');
ok((grep { /killed .*pid 11360/ } @log), 'killed is logged for a verified kill');

# ---- other direction: stopping home 5 leaves 52 alone ----
reset_table();
$r = $gm->stop(5);
ok($r->{ok} && !alive(500) && !alive(501), 'stop 5 kills home 5');
ok(alive(10540) && alive(11360) && alive(12000) && alive(600), 'stop 5 leaves home 52 and 5.old alone');

# ---- state independence: UNKNOWN, missing and corrupt status file ----
for my $case ('missing', 'corrupt', 'UNKNOWN', 'CRASHED', 'STOPPED') {
	reset_table();
	unlink "$root/52/status";
	if ($case eq 'corrupt') { open(my $fh, '>', "$root/52/status"); print $fh "\0\0garbage\nnot a status\n"; close $fh; }
	elsif ($case =~ /^[A-Z]+$/) { set_status($gm, 52, state => $case, pid => 0, launcher => 0); }
	$r = $gm->force_stop(52);
	ok($r->{ok} && !alive(11360) && !alive(10540), "force stop works with a $case status file");
}

# ---- a kill that does not take effect is a failure ----
reset_table();
$immortal{11360} = 1;
set_status($gm, 52, state => 'FAILED', pid => 0, launcher => 0, desired => 'RUNNING');
$r = $gm->stop(52);
ok(!$r->{ok}, 'stop is not ok when a process survives the kill');
like($r->{reason}, qr/FAILED to kill pid 11360/, 'the reason names the pid');
ok((grep { /FAILED to kill .*pid 11360/ } @log), 'logged as FAILED to kill');
ok(!(grep { /\bkilled .*pid 11360/ } @log), 'never logged as killed');
$s = $gm->read_state(52);
is($s->{state}, 'STOPPING', 'state is not claimed STOPPED'); is($s->{desired}, 'STOPPED', 'desired still STOPPED');
like($s->{stuck_pids}, qr/11360/, 'stuck_pids lists it'); is($s->{process_running}, 1, 'process_running=1');
ok((grep { $_ == 11360 } @killed) > 1 || scalar(grep { $_ == 11360 } @killed) == 2, 'the kill was retried');

# ---- unreadable process list never reports success ----
reset_table();
$unreadable = 1;
$r = $gm->stop(52);
ok(!$r->{ok} && $r->{unknown}, 'unreadable process table: stop is not ok');
like($r->{reason}, qr/unreadable/, 'reason says the list was unreadable');
isnt($gm->read_state(52)->{state}, 'STOPPED', 'not recorded STOPPED');
is($gm->read_state(52)->{desired}, 'STOPPED', 'desired STOPPED is still written first');

# ---- tick with desired STOPPED and orphans does not go STOPPED early ----
reset_table();
set_status($gm, 52, state => 'FAILED', pid => 0, launcher => 0, desired => 'STOPPED', port => 2300);
my $state = $gm->tick(52);
is($state, 'STOPPED', 'watchdog tick with desired STOPPED sweeps the orphans');
ok(!alive(11360), 'orphan game killed by the tick');

# ---- status truthfulness: FAILED with live processes ----
reset_table();
set_status($gm, 52, state => 'FAILED', pid => 0, launcher => 0, desired => 'RUNNING', port => 2300, process_running => 0,
	reason => 'FAILED: launcher exit code 1');
$state = $gm->tick(52);
is($state, 'FAILED', 'state stays FAILED');
$s = $gm->read_state(52);
is($s->{process_running}, 1, 'process_running=1 while orphans live');
is($s->{stuck_pids}, '10540,11360,12000', 'stuck_pids lists them');
like($s->{stuck_reason}, qr/not listening/, 'a reason is given');
is($s->{reason}, 'FAILED: launcher exit code 1', 'the original reason is kept');
is($s->{status}, 'FAILED', 'status line unchanged');

# ---- start sweeps first; survivors fail the start ----
reset_table();
set_status($gm, 52, state => 'STOPPED', pid => 0, launcher => 0, desired => 'RUNNING', port => 2300);
my $launched = 0;
my $sgm = GameManager->new(state_dir => $root, dir_for => sub { "$root/$_[0]" }, now => sub { 1000 },
	pid_alive => sub { alive($_[0]) ? 1 : 0 }, port_listening => sub { 0 }, port_owner_pids => sub { () },
	home_procs => sub { my ($dir) = @_; my ($id) = $dir =~ m{/(\d+)$}; return GameManagerWin::match_home_procs(\@table, "$G\\$id", 4242); },
	kill_pid => sub { push @killed, $_[0]; kill_tree($_[0]); 1 },
	launch => sub { $launched++; return (777, '') }, sleep => sub { }, port_free_wait => 0, log => sub { push @log, $_[0] });
my $res = $sgm->start(52, command => "$G\\52\\gamefiles\\DayZServer_x64.exe", workdir => "$G\\52", port => 2300);
ok(!alive(11360) && !alive(10540), 'start sweeps the old tree before launching');
is($launched, 1, 'and then launches');
reset_table(); $immortal{11360} = 1; $launched = 0;
set_status($sgm, 52, state => 'STOPPED', pid => 0, launcher => 0, attempts => 0);
$res = $sgm->start(52, command => "$G\\52\\gamefiles\\DayZServer_x64.exe", workdir => "$G\\52", port => 2300);
is($launched, 0, 'a start never launches on top of a process that will not die');
ok(!$res->{ok}, 'and fails');

done_testing();
