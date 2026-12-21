#!/usr/bin/perl
# Force Stop in the shared game manager: the same hard stop as Stop, plus the bot at once.
# This test is the same file in both agents.
use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use FindBin;
use lib "$FindBin::Bin/..";
require GameManager;

# A small fake host: alive PIDs, each PID's executable, who listens on which port.
my (%up, %exe, %listener, @killed, @events);
my $root = tempdir(CLEANUP => 1);
make_path("$root/49");
sub manager {
	return GameManager->new(
		state_dir => $root, dir_for => sub { "$root/$_[0]" }, now => sub { 1000 },
		pid_alive => sub { $up{$_[0]} ? 1 : 0 },
		pid_executable_matches => sub { my ($pid, $want) = @_; return (($exe{$pid} // '') eq ($want // '')) ? 1 : 0 },
		port_listening => sub { $listener{$_[0]} ? 1 : 0 },
		port_owner_pids => sub { $listener{$_[0]} ? ($listener{$_[0]}) : () },
		kill_pid => sub { push @killed, $_[0]; delete $up{$_[0]}; for my $p (keys %listener) { delete $listener{$p} if $listener{$p} == $_[0]; } 1 },
		sleep => sub { }, port_free_wait => 0, log => sub { },
		report_event => sub { push @events, $_[0] },
	);
}
my $gm = manager();

# A running game (PID 7001 on port 2302) and its bot (PID 8001).
%up = (7001 => 1, 8001 => 1);
%exe = (7001 => '/games/49/gamefiles/server', 8001 => '/games/49/bot/bec');
%listener = (2302 => 7001);
my $game = $gm->read_state('49');
$game->{state} = 'RUNNING'; $game->{desired} = 'RUNNING'; $game->{pid} = 7001; $game->{port} = 2302; $game->{command} = '/games/49/gamefiles/server';
$gm->write_state($game);
my $bot = $gm->read_state('49-bot');
$bot->{state} = 'RUNNING'; $bot->{pid} = 8001; $bot->{command} = '/games/49/bot/bec';
$gm->write_state($bot);

my $result = $gm->force_stop('49');
ok($result->{ok}, 'force stop succeeds when the port is free afterwards');
is($gm->read_state('49')->{state}, 'STOPPED', 'the game is STOPPED');
is($gm->read_state('49')->{desired}, 'STOPPED', 'the wanted state is STOPPED, so the check does not start it again');
is($gm->read_state('49-bot')->{state}, 'STOPPED', 'the bot is STOPPED at once');
ok((grep { $_ == 7001 } @killed), 'the game was killed');
ok((grep { $_ == 8001 } @killed), 'the bot was killed');
is_deeply(\@events, ['server_stop_confirmed'], 'the stop is reported once (the bot reports nothing)');

# A bot PID that is alive but is another program now (a reused PID number) is left alone.
@killed = (); @events = ();
%up = (8002 => 1); %exe = (8002 => '/usr/bin/something-else'); %listener = ();
$bot = $gm->read_state('49-bot');
$bot->{state} = 'RUNNING'; $bot->{pid} = 8002; $bot->{command} = '/games/49/bot/bec';
$gm->write_state($bot);
$gm->force_stop('49');
ok(!(grep { $_ == 8002 } @killed), 'a reused PID number is not killed');
is($gm->read_state('49-bot')->{state}, 'STOPPED', 'the bot is still recorded STOPPED');

# The port stays in use (a process from another server's folder holds it): force stop fails and says so.
@killed = (); @events = ();
my $other = GameManager->new(
	state_dir => $root, dir_for => sub { "$root/$_[0]" }, now => sub { 1000 },
	pid_alive => sub { 1 }, pid_path => sub { "$root/50/gamefiles/server" },
	port_listening => sub { 1 }, port_owner_pids => sub { (9001) },
	kill_pid => sub { push @killed, $_[0]; 1 }, sleep => sub { }, port_free_wait => 0, log => sub { },
	report_event => sub { push @events, $_[0] },
);
$game = $other->read_state('49');
$game->{state} = 'RUNNING'; $game->{desired} = 'RUNNING'; $game->{pid} = 0; $game->{port} = 2302;
$other->write_state($game);
$result = $other->force_stop('49');
ok(!$result->{ok} && $result->{port_open}, 'force stop fails while the port is still in use');
is($other->read_state('49')->{state}, 'STOPPING', 'the game is left STOPPING');
ok(!(grep { $_ == 9001 } @killed), 'the game of another server is never killed');
is_deeply(\@events, ['server_stop_failed'], 'the failed stop is reported');

# Force stop sweeps the whole folder, not only recorded PIDs, and a kill that does not take effect fails.
@killed = (); @events = (); %up = (9101 => 1, 9102 => 1); %listener = ();
my %folder = (9101 => 'cmd.exe', 9102 => 'DayZServer_x64.exe');
my $sweeper = GameManager->new(
	state_dir => $root, dir_for => sub { "$root/$_[0]" }, now => sub { 1000 },
	pid_alive => sub { $up{$_[0]} ? 1 : 0 }, port_listening => sub { 0 }, port_owner_pids => sub { () },
	home_procs => sub { [ map { { pid => $_, name => $folder{$_} } } sort grep { $up{$_} } keys %folder ] },
	kill_pid => sub { push @killed, $_[0]; delete $up{$_[0]} unless $_[0] == 9102 && $folder{stubborn}; 1 },
	sleep => sub { }, port_free_wait => 0, log => sub { }, report_event => sub { push @events, $_[0] },
);
$game = $sweeper->read_state('49');
$game->{state} = 'FAILED'; $game->{pid} = 0; $game->{launcher} = 0; $game->{desired} = 'RUNNING';
$sweeper->write_state($game);
$result = $sweeper->force_stop('49');
ok($result->{ok}, 'force stop with pid=0 and launcher=0 still kills the folder processes');
ok((grep { $_ == 9101 } @killed) && (grep { $_ == 9102 } @killed), 'both orphans were killed');
%up = (9102 => 1); $folder{stubborn} = 1; @killed = ();
$result = $sweeper->force_stop('49');
ok(!$result->{ok}, 'a kill that does not take effect is a failed stop');
like($result->{reason}, qr/FAILED to kill pid 9102/, 'and the reason names the pid');

done_testing();
