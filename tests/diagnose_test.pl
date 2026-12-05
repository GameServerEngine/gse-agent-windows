#!/usr/bin/perl
# Tests for diagnose_home: the shared report builder (GSE::Diagnose) and the Windows collector parsers.
# Fixtures only: nothing is run on the host.
use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/../AgentScripts";
use File::Temp qw(tempdir);
use GSE::Diagnose qw(build_report redact_line agent_log_lines log_entry);
use GSE::DiagnoseWin qw(port_rows parse_tasklist_names split_icacls_by_known_paths permission_rows parse_ps_numbers);

my $failures = 0;
sub check { my ($ok, $name) = @_; print(($ok ? "ok" : "FAIL") . " - $name\n"); $failures++ unless $ok; }
sub codes { my ($report) = @_; return join(',', sort map { $_->{code} } @{ $report->{findings} }); }

# A healthy home: running, port owned by the game, enough memory and disk.
sub healthy_facts {
	return {
		os => 'windows', agent_version => '1.14.0', home_id => 52, home_path => '/h/52', game_path => '/h/52/gamefiles',
		state => { state => 'RUNNING', reason => '', desired => 'RUNNING', restarts => 0, last_start_at => 1000, last_exit_code => '' },
		logs => [ { name => 'console.log', mtime => 2000, size => 10 } ],
		agent_log => [], permissions => [],
		ports => [ { port => 27015, proto => 'udp', listening => 1, owner_pid => 77, owner_name => 'game' } ],
		game_pids => [77], memory => { total_mb => 16000, free_mb => 8000 }, disk => { total_mb => 500000, free_mb => 100000 }, events => [],
	};
}

my $ok = build_report(healthy_facts());
check($ok->{contract} == 1 && $ok->{os} eq 'windows' && $ok->{home_id} == 52, 'the reply carries contract, os and home id');
check(codes($ok) eq '', 'a healthy home has no findings');
check($ok->{ports}[0]{owned_by_home} == 1 && $ok->{processes}{game_alive} == 1 && "@{ $ok->{processes}{pids} }" eq '77', 'port owner is the game, game_alive is set');
check($ok->{logs}[0]{stale} == 0, 'a log written after the start is not stale');

my $facts = healthy_facts();
$facts->{logs}[0]{mtime} = 500;
$facts->{state}{state} = 'FAILED';
$facts->{state}{reason} = 'FAILED: launcher exit code 5 (access denied)';
$facts->{state}{last_exit_code} = 5;
$facts->{game_pids} = [];
$facts->{ports}[0] = { port => 27015, proto => 'udp', listening => 1, owner_pid => 99, owner_name => 'other.exe' };
$facts->{memory} = { total_mb => 16000, free_mb => 400 };
$facts->{disk} = { total_mb => 500000, free_mb => 1000 };
$facts->{permissions} = [
	{ path => 'gamefiles/server.exe', problem => 'exec_blocked', detail => 'deny entry' },
	{ path => 'gamefiles/a.dll', problem => 'read_blocked', detail => 'deny entry' },
	{ path => 'gamefiles/srv', problem => 'wrong_owner', detail => 'root' },
	{ path => 'gamefiles/srv', problem => 'no_exec_bit', detail => 'mode 0644' },
	{ path => 'gamefiles/x.cfg', problem => 'immutable_unlisted', detail => 'i flag' },
	{ path => 'gamefiles', problem => 'noexec_mount', detail => 'noexec' },
];
my $bad = build_report($facts);
check(codes($bad) eq join(',', sort qw(exec_blocked read_blocked wrong_owner no_exec_bit immutable_unlisted noexec_mount port_taken low_memory low_disk stale_log start_failed)), 'every problem produces its finding code');
my %by = map { $_->{code} => $_ } @{ $bad->{findings} };
check($by{exec_blocked}{fix} eq 'reset_acl:gamefiles/server.exe' && $by{no_exec_bit}{fix} eq 'chmod_x:gamefiles/srv' && $by{wrong_owner}{fix} eq 'chown:gamefiles/srv', 'fix hints name the action and the relative path');
check($by{port_taken}{fix} eq 'kill_pid:99' && $by{port_taken}{severity} eq 'red', 'a port held by another program gives kill_pid');
check($by{start_failed}{evidence} =~ /exit code 5/ && $by{start_failed}{severity} eq 'red', 'start_failed carries the exit code');
check($by{stale_log}{severity} eq 'info' && $bad->{logs}[0]{stale} == 1, 'a stale log is info while the game is not running');
check($bad->{findings}[0]{severity} eq 'red' && $bad->{findings}[-1]{severity} ne 'red', 'findings are sorted red first');

$facts = healthy_facts();
$facts->{memory} = { total_mb => 100000, free_mb => 4000 };
check(codes(build_report($facts)) eq 'low_memory', 'less than 5 percent memory free is low');
$facts->{memory} = { total_mb => 1000, free_mb => 600 };
check(codes(build_report($facts)) eq '', '600 of 1000 MB free is fine');
$facts->{logs}[0]{mtime} = 1;
check((grep { $_->{code} eq 'stale_log' } @{ build_report($facts)->{findings} })[0]{severity} eq 'yellow', 'a stale log is yellow while the game runs');

# Caps.
$facts = healthy_facts();
$facts->{agent_log} = [ map { "line $_" } 1 .. 80 ];
$facts->{events} = [ 'x' x 5000 ];
my $capped = build_report($facts);
check(@{ $capped->{agent_log} } == 50 && length($capped->{events}[0]) == 2000, 'lists hold 50 items and strings 2000 characters');

# Redaction and the agent log.
check(redact_line('connect password=hunter2 ok') eq 'connect password=<hidden> ok', 'password= is hidden');
check(redact_line("echo 'secretpw' | sudo -S ls") !~ /secretpw/, 'the sudo password is hidden');
check(redact_line('api_key: abc123') eq 'api_key: <hidden>', 'api_key is hidden');
check(redact_line('server started on port 27015') eq 'server started on port 27015', 'a normal line is unchanged');

my $dir = tempdir(CLEANUP => 1);
open(my $fh, '>', "$dir/agent.log") or die;
print $fh "Mon Dec 5 10:00:00 2026 Start request received for HOME ID:52.\n";
print $fh "Mon Dec 5 10:00:01 2026 Start request received for HOME ID:520.\n";
print $fh "Mon Dec 5 10:00:02 2026 52: launching command=[x] password=abc\n";
print $fh "Mon Dec 5 10:00:03 2026 5: launching\n";
close($fh);
my @lines = agent_log_lines("$dir/agent.log", 52, 40);
check(@lines == 2 && $lines[1] =~ /password=<hidden>/ && $lines[0] =~ /HOME ID:52\./, 'only lines of this home id are kept, redacted');
check(agent_log_lines("$dir/agent.log", 52, 1) == 1, 'the line limit applies');
check(!agent_log_lines("$dir/missing.log", 52, 40), 'a missing agent log gives no lines');
check(!defined log_entry('x', "$dir/nope") && log_entry('agent.log', "$dir/agent.log")->{size} > 0, 'log_entry reads size and skips missing files');

# Windows collector.
my $netstat = <<'END';
  Proto  Local Address          Foreign Address        State           PID
  TCP    0.0.0.0:27015          0.0.0.0:0              LISTENING       4120
  TCP    10.0.0.5:27015         10.0.0.9:51000         ESTABLISHED     4120
  UDP    0.0.0.0:27015          *:*                                    4120
  TCP    0.0.0.0:8080           0.0.0.0:0              LISTENING       999
END
my @rows = port_rows(27015, $netstat, qq("game.exe","4120","Services","0","50,000 K"\n"other.exe","999","Services","0","1 K"\n));
check(@rows == 2 && $rows[0]{proto} eq 'tcp' && $rows[0]{listening} && $rows[0]{owner_pid} == 4120 && $rows[0]{owner_name} eq 'game.exe', 'netstat: tcp listener and tasklist name');
check($rows[1]{proto} eq 'udp' && $rows[1]{listening} && $rows[1]{owner_pid} == 4120, 'netstat: udp row');
@rows = port_rows(27016, $netstat, '');
check(!$rows[0]{listening} && !$rows[1]{listening} && $rows[0]{owner_pid} == 0, 'a free port is not listening');
check(parse_tasklist_names(qq("a b.exe","12","Console","1","1 K"\n))->{12} eq 'a b.exe', 'tasklist names with spaces');

my $folder = 'C:\GSE\home\52\gamefiles';
my $listing = "$folder\\server.exe GAME3\\gameserver:(DENY)(W,DC)\n"
	. "                      NT AUTHORITY\\SYSTEM:(I)(F)\n"
	. "$folder\\ok.dll GAME3\\gameserver:(DENY)(WD,AD,WEA,WA)\n"
	. "                      NULL SID:(DENY)(Rc,S,DC)\n"
	. "$folder\\other.dll NULL SID:(DENY)(Rc,S,DC)\n\nSuccessfully processed 3 files; Failed processing 0 files\n";
my $blocks = split_icacls_by_known_paths($listing, "$folder\\server.exe", "$folder\\ok.dll", "$folder\\other.dll");
check(keys(%$blocks) == 3 && $blocks->{"$folder\\server.exe"} =~ /SYSTEM/ && $blocks->{"$folder\\ok.dll"} =~ /NULL SID/, 'icacls output is cut into one block per file');

my $home_win = 'C:\GSE\home\52';
my $game = "$home_win\\gamefiles";
my %folder = ($game => [qw(server.exe ok.dll readme.txt @mod)], "$game\\\@mod" => ['a.pbo']);
my %icacls = (
	"$game\\*" => "$game\\server.exe GAME3\\gameserver:(DENY)(W,DC)\n   NT AUTHORITY\\SYSTEM:(I)(F)\n$game\\ok.dll GAME3\\gameserver:(DENY)(WD,AD,WEA,WA)\n",
	"$game\\\@mod\\*" => "$game\\\@mod\\a.pbo GAME3\\gameserver:(DENY)(Rc,S)\n",
);
my @perm = permission_rows(
	home_path => $home_win, game_path => $game, exec_file => "$game\\server.exe", lock_files => [], account => 'gameserver',
	icacls => sub { return $icacls{ $_[0] } // ''; },
	is_dir => sub { return exists $folder{ $_[0] }; },
	list_dir => sub { return @{ $folder{ $_[0] } || [] }; });
check(@perm == 2, 'two blocked files are found, the clean ones are not reported');
check($perm[0]{path} eq 'gamefiles/@mod/a.pbo' && $perm[0]{problem} eq 'read_blocked', 'a mod file is read_blocked with a path relative to the home');
check($perm[1]{path} eq 'gamefiles/server.exe' && $perm[1]{problem} eq 'exec_blocked' && $perm[1]{detail} =~ /gameserver/, 'the exec file is exec_blocked');
check(parse_ps_numbers('Free=1024 Total=2048')->{Total} == 2048, 'PowerShell numbers are parsed');

print $failures ? "$failures FAILED\n" : "all passed\n";
exit($failures ? 1 : 0);
