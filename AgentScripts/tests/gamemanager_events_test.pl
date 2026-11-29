#!/usr/bin/perl
# The game manager tells the panel about state changes through report_event (one hook in GameManager.pm,
# the same file in both agents). This test is the same file in both agents too.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin;
use lib "$FindBin::Bin/..";
require GameManager;

# ---- Which event each state change means ----
sub event_type {
	my ($old, $new, %h) = @_;
	my $event = GameManager::state_change_event($old, $new, { id => '49', %h });
	return $event ? $event->{type} : '';
}
is(event_type('STOPPED', 'STARTING'), '', 'a start being launched is not reported yet');
is(event_type('STARTING', 'RUNNING'), 'server_start_confirmed', 'STARTING to RUNNING is a confirmed start');
is(event_type('FAILED', 'RUNNING'), 'server_start_confirmed', 'an adopted running game is a confirmed start');
is(event_type('RUNNING', 'CRASHED', crashes => '100'), 'server_crash_detected', 'RUNNING to CRASHED is a crash');
is(event_type('CRASHED', 'STARTING', crashes => '100'), 'automatic_restart_started', 'CRASHED to STARTING is an automatic restart');
is(event_type('STARTING', 'RUNNING', crashes => '100'), 'automatic_restart_succeeded', 'running again after a crash');
is(event_type('CRASHED', 'FAILED', crashes => '100,200'), 'automatic_restart_failed', 'the restart limit after crashes');
is(event_type('STARTING', 'FAILED', crashes => '100'), 'automatic_restart_failed', 'a restart after a crash that does not come up');
is(event_type('STARTING', 'FAILED'), 'server_start_failed', 'a fresh start that does not come up');
is(event_type('STOPPED', 'FAILED', crashes => '100'), 'server_start_failed', 'a start refused before launch (no port) is a failed start');
is(event_type('STARTING', 'HUNG'), 'server_unresponsive', 'a hung start');
is(event_type('RUNNING', 'STOPPED'), 'server_stop_confirmed', 'a stop');
is(event_type('RUNNING', 'STOPPING'), 'server_stop_failed', 'a stop that left the port in use');
is(event_type('OFFLINE', 'STOPPED'), '', 'OFFLINE to STOPPED is not reported (nothing was running)');
is(GameManager::state_change_event('RUNNING', 'CRASHED', { id => '49-bot', crashes => '1' }), undef, 'a bot reports nothing');

# ---- The hook in a real run, on a small fake host ----
# Alive PIDs, who listens on which port. Killing a PID frees its port. The clock moves when the test moves it.
my ($now, %up, %listener, $next_pid, @events);
my $root = tempdir(CLEANUP => 1);
make_path("$root/49");
my $gm = GameManager->new(
	state_dir => $root, dir_for => sub { "$root/$_[0]" }, now => sub { $now },
	pid_alive => sub { $up{$_[0]} ? 1 : 0 },
	pid_executable_matches => sub { 1 },
	port_listening => sub { $listener{$_[0]} ? 1 : 0 },
	port_owner_pids => sub { $listener{$_[0]} ? ($listener{$_[0]}) : () },
	kill_pid => sub { delete $up{$_[0]}; for my $p (keys %listener) { delete $listener{$p} if $listener{$p} == $_[0]; } 1 },
	launch => sub { my $pid = ++$next_pid; $up{$pid} = 1; return $pid },
	executable_exists => sub { 1 }, sleep => sub { }, port_free_wait => 0, miss_limit => 1, log => sub { },
	write_script => sub { 1 }, write_admin_script => sub { 1 },
	report_event => sub { my ($type, $severity, $fields) = @_; push @events, [$type, $severity, $fields]; },
);
sub event_types { my @t = map { $_->[0] } @events; @events = (); return join(',', @t); }

$now = 1000; $next_pid = 7000;
$gm->start('49', command => '/games/49/gamefiles/server', workdir => "$root/49", port => 2302);
is(event_types(), '', 'start: nothing reported until the port answers');
$listener{2302} = 7001;
$gm->tick('49');
is($gm->read_state('49')->{state}, 'RUNNING', 'the game runs');
is(event_types(), 'server_start_confirmed', 'start confirmed once the port answers');
$gm->tick('49');
is(event_types(), '', 'a healthy check reports nothing (no repeats)');

# The game dies: crash, then an automatic restart that comes up.
delete $up{7001}; delete $listener{2302};
$now = 1100; $gm->tick('49');
my ($crash) = @events;
is(event_types(), 'server_crash_detected', 'a dead game is reported as a crash');
is($crash->[2]{home_id}, '49', 'the event names the server');
is($crash->[2]{state}, 'CRASHED', 'the event carries the new state');
is($crash->[2]{previous_state}, 'RUNNING', 'the event carries the old state');
is($crash->[2]{status}, 'CRASHED', 'the event carries what the panel shows');
is($crash->[2]{reason}, 'process died', 'the event carries the reason');
is($crash->[2]{game_port}, 2302, 'the event carries the port');
$now = 1105; $gm->tick('49');
is(event_types(), 'automatic_restart_started', 'the automatic restart is reported');
$listener{2302} = 7002;
$gm->tick('49');
is(event_types(), 'automatic_restart_succeeded', 'the game running again after the crash is reported');

# A panel stop.
$gm->stop('49');
is(event_types(), 'server_stop_confirmed', 'a stop is reported');

# A failing report never stops the game manager.
my @log;
my $broken = GameManager->new(
	state_dir => $root, dir_for => sub { "$root/$_[0]" }, now => sub { $now },
	port_listening => sub { 0 }, executable_exists => sub { 0 }, log => sub { push @log, $_[0] },
	write_script => sub { 1 }, write_admin_script => sub { 1 },
	report_event => sub { die "panel unreachable\n" },
);
my $result = $broken->start('49', command => '/games/49/gamefiles/missing', workdir => "$root/49", port => 2302);
is($broken->read_state('49')->{state}, 'FAILED', 'the state is still written when the report fails');
ok(!$result->{ok}, 'start still returns its own result');
ok((grep { /could not report server_start_failed: panel unreachable/ } @log), 'the failed report is logged');

done_testing();
