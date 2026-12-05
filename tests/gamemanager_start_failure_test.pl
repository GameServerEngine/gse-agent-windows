#!/usr/bin/perl
# A failed start names the launcher exit code, and a pre-start check can refuse a start. GameManager.pm is the same
# file in both agents, and so is this test.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin;
use lib "$FindBin::Bin/..", "$FindBin::Bin/../AgentScripts";
require GameManager;

is(GameManager::launcher_exit_text(5), 'launcher exit code 5 (access denied)', 'exit code 5 is access denied');
is(GameManager::launcher_exit_text(2), 'launcher exit code 2 (file not found)', 'exit code 2 is file not found');
is(GameManager::launcher_exit_text(3), 'launcher exit code 3 (file not found)', 'exit code 3 is file not found');
is(GameManager::launcher_exit_text(1), 'launcher exit code 1', 'any other code is the plain number');

# A fake host: the launcher starts and ends at once, and the game never appears.
my ($now, %up, $next_pid, $blocked) = (1000, (), 7000, undef);
my $root = tempdir(CLEANUP => 1);
make_path("$root/49");
my $gm = GameManager->new(
	state_dir => $root, dir_for => sub { "$root/$_[0]" }, now => sub { $now },
	pid_alive => sub { $up{$_[0]} ? 1 : 0 }, pid_executable_matches => sub { 1 },
	port_listening => sub { 0 }, port_owner_pids => sub { () },
	kill_pid => sub { delete $up{$_[0]}; 1 },
	launch => sub {
		my $pid = ++$next_pid;
		open(my $fh, '>', "$root/49/last-start.txt") or die;
		print $fh "start\nexit 5\n";
		close($fh);
		return $pid;
	},
	executable_exists => sub { 1 }, sleep => sub { }, port_free_wait => 0, miss_limit => 1, log => sub { },
	write_script => sub { 1 }, write_admin_script => sub { 1 },
	pre_start_check => sub { return $blocked },
);

$gm->start('49', command => '/games/49/gamefiles/server', workdir => "$root/49", port => 2302);
$gm->tick('49') for 1 .. 3;
my $state = $gm->read_state('49');
is($state->{state}, 'FAILED', 'a launcher that ends with an error fails the start');
is($state->{reason}, 'FAILED: launcher exit code 5 (access denied)', 'the reason names the exit code');
is($gm->tick('49'), 'FAILED', 'the failure stays until the next Start');

$blocked = 'start blocked: /games/49/gamefiles/server denies execute for gameserver';
my $result = $gm->start('49', command => '/games/49/gamefiles/server', workdir => "$root/49", port => 2302);
is($result->{ok}, 0, 'the pre-start check refuses the start');
is($gm->read_state('49')->{reason}, $blocked, 'its reason is the failure reason');
is($gm->tick('49'), 'FAILED', 'a start-blocked failure is not retried by the check');
done_testing();
