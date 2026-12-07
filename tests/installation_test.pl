#!/usr/bin/perl
# Tests for the native rsync installation (contract v2): GSE::Installation (the core, the same file in both agents)
# with this agent's GSE::InstallationAdapter. Same test file in the Linux and the Windows agent repo.
#
# The real repository is never contacted. A wrapper script stands in for the rsync binary: it maps
# rsync://files.vpn.isaserver.net/repository/ to a local fixture folder, records every argument list, and can
# fail, hang or point rsync at a closed port, so the real rsync still does the copying.
#
# Parts that need a Windows host (junctions, ACLs, Cygwin rsync) print REQUIRES-WINDOWS and are NOT counted as passed.
use strict;
use warnings;
use FindBin qw($Bin);
use lib "$Bin/../AgentScripts";
use lib "$Bin/..";
use Cwd qw(abs_path);
use File::Basename ();
use Digest::SHA qw(sha256_hex);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JSON::PP;
use POSIX ();
use GSE::Installation ();
use GSE::InstallationAdapter ();

my ($passed, $failures) = (0, 0);
sub check { my ($ok, $name) = @_; print(($ok ? "ok" : "FAIL") . " - $name\n"); $ok ? $passed++ : $failures++; }
sub requires_windows { print "REQUIRES-WINDOWS - $_[0] (not run here, not counted as passed)\n"; }
sub slurp { my ($path) = @_; open(my $fh, '<', $path) or return ''; local $/; my $text = <$fh>; close($fh); return defined $text ? $text : ''; }
sub spew { my ($path, $text, $mode) = @_; make_path(File::Basename::dirname($path)); open(my $fh, '>', $path) or die "$path: $!"; print {$fh} $text; close($fh); chmod($mode, $path) if($mode); }

my $os   = GSE::InstallationAdapter::os_name();
my $root = tempdir(CLEANUP => 1);
my $run  = "$root/run";
my $repo = "$root/repo";
make_path($run, "$repo/games/testgame/$os/bin", "$repo/games/testgame/$os/config", "$repo/games/emptygame/$os");
spew("$repo/games/testgame/$os/bin/server", "#!/bin/sh\necho server\n", 0644);
spew("$repo/games/testgame/$os/server.cfg", "default config\n");
spew("$repo/games/testgame/$os/config/server.ini", "default ini\n");
spew("$repo/games/testgame/$os/config/new.ini", "new ini from source\n");
spew("$repo/games/testgame/$os/readme.txt", "version 2\n");
make_path("$repo/games/testgame/$os/saves");
spew("$repo/games/testgame/$os/saves/world.dat", "default world\n");
my $outside = "$root/outside";
make_path($outside);
symlink($outside, "$repo/games/testgame/$os/escape_link");     # an unsafe link in the source: --safe-links drops it

# The rsync stand-in.
spew("$root/bin/rsync", <<'WRAPPER', 0755);
#!/bin/bash
args=(); listonly=0
for a in "$@"; do
  case "$a" in
    rsync://files.vpn.isaserver.net/repository/*) a="$GSE_TEST_REPO/${a#rsync://files.vpn.isaserver.net/repository/}" ;;
    --list-only) listonly=1 ;;
  esac
  case "$a" in --contimeout=*) continue ;; esac   # a local folder stands in for the daemon, which rsync only allows for a daemon
  args+=("$a")
done
{ printf '%s\n' "ARGS-BEGIN"; printf '%s\n' "$@"; printf '%s\n' "ARGS-END"; } >> "$GSE_TEST_LOG"
mode="${GSE_TEST_MODE:-real}"
case "$mode" in
  fail:*)      [ $listonly = 0 ] && exit "${mode#fail:}" ;;
  fail_once:*) if [ $listonly = 0 ] && [ ! -e "$GSE_TEST_COUNTER" ]; then touch "$GSE_TEST_COUNTER"; exit "${mode#fail_once:}"; fi ;;
  check_fail:*) [ $listonly = 1 ] && exit "${mode#check_fail:}" ;;
  sleep)       [ $listonly = 0 ] && exec -a "sleep-for-${args[-1]}" sleep 60 ;;
  refuse)      [ $listonly = 0 ] && args=(--contimeout=3 "rsync://127.0.0.1:1/repository/games/testgame/") ;;
esac
exec /usr/bin/rsync "${args[@]}"
WRAPPER
$ENV{GSE_TEST_REPO} = $repo;
$ENV{GSE_TEST_LOG}  = "$root/rsync_calls.log";
$ENV{GSE_TEST_COUNTER} = "$root/counter";

my $calls_file = "$root/calls.log";
sub calls { return split(/\n/, slurp($calls_file)); }
sub note_call { open(my $fh, '>>', $calls_file) or die; print {$fh} "$_[0]\n"; close($fh); }
GSE::InstallationAdapter::configure(
	run_dir => $run, rsync_binary => "$root/bin/rsync",
	unlock_files => sub { note_call("unlock:$_[1]"); 1 },
	lock_files   => sub { note_call("lock:$_[1]"); 1 },
);
%GSE::Installation::LIMITS = (%GSE::Installation::LIMITS, retry_delay => 0, rsync_attempts => 3, cancel_wait => 15, terminate_wait => 2);

my $source = "rsync://files.vpn.isaserver.net/repository/games/testgame/$os/";
my $next_home = 100;
sub new_home
{
	my ($name) = @_;
	my $home = "$root/homes/" . ($name || 'h' . $next_home) . '/' . $next_home++;
	make_path($home);
	return $home;
}
sub request
{
	my ($home, %override) = @_;
	return (home_id => $next_home++, management_home => $home, game_key => 'testgame', rsync_source => $source,
		exec_folder_path => '', exec_path => '', precmd => '', postcmd => '', files_to_lock_unlock => '', protected_files => '',
		install_mode => 'update', %override);
}
# Accept and run in this process. Returns ($record, $job).
sub run_now
{
	my (%request) = @_;
	my ($job, $code, $message) = GSE::Installation::accept_job(%request);
	return ({ rejected => $code, message => $message }, undef) unless($job);
	GSE::Installation::run_job($job);
	my ($record) = GSE::Installation::read_status($request{home_id});
	return ($record, $job);
}
sub wait_for
{
	my ($home_id, $wanted, $seconds) = @_;
	for(1 .. ($seconds || 15) * 10)
	{
		my ($record) = GSE::Installation::read_status($home_id);
		return $record if($record && ($record->{state} eq $wanted || ($wanted eq 'final' && $record->{state} =~ /^(completed|failed|cancelled|interrupted)\z/)));
		select(undef, undef, undef, 0.1);
	}
	return undef;
}
sub rsync_calls { return slurp("$root/rsync_calls.log"); }
sub reset_calls { open(my $fh, '>', "$root/rsync_calls.log"); close($fh); unlink($ENV{GSE_TEST_COUNTER}); unlink($calls_file); $ENV{GSE_TEST_MODE} = 'real'; }

# ---- contract and capability --------------------------------------------------------------------------------------
my $agent_core = -f "$Bin/../agent_core.pl" ? "$Bin/../agent_core.pl" : "$Bin/../AgentScripts/agent_core.pl";
my $core_text = slurp($agent_core);
my ($names) = $core_text =~ /sub start_rsync_install_v2\b.*?my \@names = qw\(([^)]*)\)/s;
check(defined $names && $names eq 'home_id management_home game_key rsync_source exec_folder_path exec_path precmd postcmd files_to_lock_unlock protected_files install_mode',
	'RPC argument order: home_id management_home game_key rsync_source exec_folder_path exec_path precmd postcmd files_to_lock_unlock protected_files install_mode');
check($core_text =~ /sub start_rsync_install_v2\s*\{\s*return "Bad Encryption Key" unless\(decrypt_param\(pop\(\@_\)\) eq "Encryption checking OK"\);/, 'start_rsync_install_v2 checks the encryption check first');
check($core_text =~ /sub installation_status\s*\{\s*return component_update_response\(success => 0, status => 'bad_encryption'/, 'installation_status checks the encryption check');
check($core_text =~ /sub installation_cancel\s*\{\s*return component_update_response\(success => 0, status => 'bad_encryption'/, 'installation_cancel checks the encryption check');
foreach my $rpc (qw(start_rsync_install_v2 installation_status installation_cancel start_rsync_install stop_update rsync_progress))
{
	check($core_text =~ /\b$rpc\s*=> \\&$rpc,/, "RPC $rpc is registered");
}
check($core_text =~ /rsync_install_v2 => 1, install_contract => GSE::Installation::CONTRACT_VERSION/, 'agent_version advertises rsync_install_v2 and install_contract');
check($core_text =~ /sub rsync_progress\b.*?du -sk/s, 'rsync_progress (du -sk) is unchanged');

# ---- the shared core is identical in both agents ------------------------------------------------------------------
my $core_file = -f "$Bin/../GSE/Installation.pm" ? "$Bin/../GSE/Installation.pm" : "$Bin/../AgentScripts/GSE/Installation.pm";
my ($recorded) = slurp("$Bin/installation_core.sha256") =~ /^([0-9a-f]{64})/;
check(defined $recorded && sha256_hex(slurp($core_file)) eq $recorded, 'GSE::Installation matches tests/installation_core.sha256 (update the file in BOTH agent repos when the core changes)');
foreach my $sibling ($ENV{GSE_OTHER_AGENT_REPO}, "$Bin/../../gse-agent-windows-unified-install", "$Bin/../../gse-agent-linux-unified-install")
{
	next unless(defined $sibling);
	my ($other) = grep { -f $_ } ("$sibling/GSE/Installation.pm", "$sibling/AgentScripts/GSE/Installation.pm");
	next unless($other && abs_path($other) ne abs_path($core_file));
	check(slurp($other) eq slurp($core_file), "GSE::Installation is byte-identical to the other agent's copy ($other)");
	last;
}

# ---- game key and source validation ---------------------------------------------------------------------------------
my $other_os = $os eq 'linux' ? 'windows' : 'linux';
foreach my $key (qw(teeworlds urbanterror cs_go cs2.beta Game-1))
{
	check(GSE::Installation::validate_game_key($key) eq '', "valid game key $key");
}
foreach my $key ('', '.hidden', '_x', 'a/b', 'a\\b', '..', 'a..b', 'a b', 'a;b', 'game.', 'CON', 'nul.txt', 'logs', "a\nb", 'a$(x)', 'x' x 65)
{
	(my $shown = $key) =~ s/\n/\\n/g;
	check(GSE::Installation::validate_game_key($key) ne '', "invalid game key '$shown'");
}
my $good = "rsync://files.vpn.isaserver.net/repository/games/teeworlds/$os/";
my ($good_key) = GSE::Installation::validate_rsync_source($good, $os);
check(defined $good_key && $good_key eq 'teeworlds', 'valid rsync source');
foreach my $area (qw(mods tools))
{
	my ($content_key) = GSE::Installation::validate_rsync_source("rsync://files.vpn.isaserver.net/repository/$area/sourcemod/$os/", $os);
	check(defined $content_key && $content_key eq 'sourcemod', "valid rsync source in the $area area (server content)");
}
my ($other_area) = GSE::Installation::validate_rsync_source("rsync://files.vpn.isaserver.net/repository/backups/teeworlds/$os/", $os);
check(!defined $other_area, 'rsync source in an area that is not games, mods or tools is refused');
my %bad_source = (
	'wrong host'               => "rsync://evil.example.com/repository/games/teeworlds/$os/",
	'public mirror'            => "rsync://mirror.example.org/games/teeworlds/$os/",
	'http scheme'              => "http://files.vpn.isaserver.net/repository/games/teeworlds/$os/",
	'ssh syntax'               => "ssh://files.vpn.isaserver.net/repository/games/teeworlds/$os/",
	'user info'                => "rsync://user\@files.vpn.isaserver.net/repository/games/teeworlds/$os/",
	'user and password'        => "rsync://user:pw\@files.vpn.isaserver.net/repository/games/teeworlds/$os/",
	'port'                     => "rsync://files.vpn.isaserver.net:874/repository/games/teeworlds/$os/",
	'query'                    => "$good?x=1",
	'fragment'                 => "$good#x",
	'traversal'                => "rsync://files.vpn.isaserver.net/repository/games/../tools/x/$os/",
	'traversal in key'         => "rsync://files.vpn.isaserver.net/repository/games/teeworlds/../$os/",
	'encoded traversal'        => "rsync://files.vpn.isaserver.net/repository/games/%2e%2e/$os/",
	'encoded slash'            => "rsync://files.vpn.isaserver.net/repository/games/a%2fb/$os/",
	'shell metacharacters'     => "rsync://files.vpn.isaserver.net/repository/games/a;rm -rf/$os/",
	'command substitution'     => "rsync://files.vpn.isaserver.net/repository/games/\$(id)/$os/",
	'backticks'                => "rsync://files.vpn.isaserver.net/repository/games/`id`/$os/",
	'space'                    => "rsync://files.vpn.isaserver.net/repository/games/a b/$os/",
	'newline'                  => "$good\nextra",
	'empty key'                => "rsync://files.vpn.isaserver.net/repository/games//$os/",
	'missing trailing slash'   => "rsync://files.vpn.isaserver.net/repository/games/teeworlds/$os",
	"other OS ($other_os)"     => "rsync://files.vpn.isaserver.net/repository/games/teeworlds/$other_os/",
	'no OS directory'          => "rsync://files.vpn.isaserver.net/repository/games/teeworlds/",
	'extra path below OS'      => "rsync://files.vpn.isaserver.net/repository/games/teeworlds/$os/bin/",
	'repository root'          => 'rsync://files.vpn.isaserver.net/repository/',
	'maintenance file'         => 'rsync://files.vpn.isaserver.net/repository/sources.json',
	'hidden metadata dir'      => "rsync://files.vpn.isaserver.net/repository/games/.logs/$os/",
	'metadata key'             => "rsync://files.vpn.isaserver.net/repository/games/metadata/$os/",
	'empty'                    => '',
	'rsync option'             => '--rsh=evil',
	'backslash'                => "rsync://files.vpn.isaserver.net/repository/games/a\\b/$os/",
	'double slash'             => "rsync://files.vpn.isaserver.net/repository//games/teeworlds/$os/",
);
foreach my $name (sort keys %bad_source)
{
	my ($key) = GSE::Installation::validate_rsync_source($bad_source{$name}, $os);
	check(!defined $key, "invalid rsync source: $name");
}

# ---- request validation: management home, gamefiles, paths ------------------------------------------------------------
{
	my $home = new_home('valid home');
	my ($req, $code) = GSE::Installation::validate_request(request($home));
	check($req && $req->{gamefiles} eq abs_path($home) . '/gamefiles', 'valid management home: gamefiles is <management_home>/gamefiles');
	check($req && $req->{gamefiles} !~ m{/gamefiles/gamefiles}, 'gamefiles is not doubled');

	my $fresh = "$root/fresh_home_" . $$;
	my ($fresh_req) = GSE::Installation::validate_request(request($fresh));
	check($fresh_req && -d $fresh && $fresh_req->{gamefiles} eq abs_path($fresh) . '/gamefiles', 'a new management home is created below an existing folder');

	my %rejected = (
		'relative management home'    => [management_home => 'relative/home'],
		'empty management home'       => [management_home => ''],
		'management home without a parent folder' => [management_home => "$root/nowhere/deeper"],
		'management home traversal'   => [management_home => "$home/../../etc"],
		'management home is a file'   => [management_home => $core_file],
		'filesystem root'             => [management_home => '/'],
		'one level below root'        => [management_home => '/tmp'],
		'management home with NUL'    => [management_home => "$home\0x"],
		'management home is the agent folder' => [management_home => $run],
		'management home inside the agent folder' => [management_home => do { make_path("$run/inside_agent"); "$run/inside_agent" }],
		'missing game_key'            => [game_key => ''],
		'invalid game_key'            => [game_key => '../x'],
		'game_key not matching source' => [game_key => 'othergame'],
		'bad source'                  => [rsync_source => "rsync://evil.example.com/repository/games/testgame/$os/"],
		'bad home_id'                 => [home_id => '12;rm'],
		'bad install_mode'            => [install_mode => 'delete'],
		'exec outside gamefiles'      => [exec_path => '/etc/passwd'],
		'exec traversal'              => [exec_path => '../../etc/passwd'],
		'exec folder traversal'       => [exec_folder_path => 'bin/../../x'],
		'protected absolute'          => [protected_files => '/etc/passwd'],
		'protected traversal'         => [protected_files => "server.cfg\n../outside"],
		'protected glob'              => [protected_files => 'saves/*'],
		'protected backslash'         => [protected_files => 'a\\b'],
		'protected double slash'      => [protected_files => 'a//b'],
		'protected partial dir'       => [protected_files => '.gse-rsync-partial/x'],
	);
	foreach my $name (sort keys %rejected)
	{
		my ($r, $c, $m) = GSE::Installation::validate_request(request($home, @{ $rejected{$name} }));
		check(!$r && $c, "rejected: $name" . ($c ? " ($c)" : ''));
	}
	my $gf = new_home('gf') . '/gamefiles';
	make_path($gf);
	my ($r, $c) = GSE::Installation::validate_request(request($gf));
	check(!$r && $c eq 'management_home_is_gamefiles', 'a gamefiles folder sent as management_home is rejected (no gamefiles/gamefiles)');

	my $escape = new_home('escape');
	symlink($outside, "$escape/gamefiles");
	($r, $c) = GSE::Installation::validate_request(request($escape));
	check(!$r && $c eq 'gamefiles_escapes_home', 'gamefiles that is a symlink out of the home is rejected');
	my $linked_home = new_home('linkhome');
	my $real_home = new_home('realhome');
	rmdir($linked_home);
	symlink($real_home, $linked_home);
	($r) = GSE::Installation::validate_request(request($linked_home));
	check($r && $r->{management_home} eq abs_path($real_home), 'a symlinked management home resolves to its real folder');
	my ($traversal) = GSE::Installation::resolve_payload_path('/a/gamefiles', '/a/gamefiles/../x');
	check(!defined $traversal, 'resolve_payload_path refuses traversal');
	check((GSE::Installation::resolve_payload_path('/a/gamefiles', 'bin/my game/server'))[0] eq '/a/gamefiles/bin/my game/server', 'resolve_payload_path keeps spaces');
	check((GSE::Installation::resolve_payload_path('/a/gamefiles', '/a/gamefiles/bin/x'))[0] eq '/a/gamefiles/bin/x', 'resolve_payload_path accepts an absolute path inside gamefiles');
	if($os eq 'windows') { requires_windows('Windows junction escape (junction gamefiles -> outside) rejected through fsutil'); }
}

# ---- rsync arguments --------------------------------------------------------------------------------------------------
{
	my ($req) = GSE::Installation::validate_request(request(new_home('args'), protected_files => "server.cfg\nconfig/server.ini\nsaves/"));
	my @args = GSE::Installation::transfer_args($req);
	my %have = map { $_ => 1 } @args;
	check($have{$_}, "baseline flag $_") foreach(qw(--archive --no-owner --no-group --safe-links --partial --partial-dir=.gse-rsync-partial --contimeout=30 --timeout=600 --info=progress2 --stats));
	check(!(grep { /^--(delete|delete-excluded|inplace|copy-links|update|compress|rsh|rsync-path)/ } @args), 'no --delete, --delete-excluded, --inplace, --copy-links, --update, --rsh');
	check($args[-2] eq $source && $args[-1] eq "$req->{gamefiles}/", 'source and destination (with trailing slash) are the last two arguments');
	check(!$have{'--checksum'}, 'update mode does not use --checksum');
	check($have{'--exclude=/server.cfg'} && $have{'--exclude=/config/server.ini'} && $have{'--exclude=/saves/'}, 'protected paths are anchored excludes');
	my ($repair) = GSE::Installation::validate_request(request(new_home('repair'), install_mode => 'repair'));
	check((grep { $_ eq '--checksum' } GSE::Installation::transfer_args($repair)), 'repair mode adds --checksum');
	my @second = GSE::Installation::protected_pass_args($req);
	check((grep { $_ eq '--ignore-existing' } @second) && (grep { $_ eq '--exclude=*' } @second), 'the protected pass uses --ignore-existing and ends the rules with --exclude=*');
	check((grep { $_ eq '--include=/config/' } @second) && (grep { $_ eq '--include=/saves/***' } @second), 'the protected pass includes parent folders and folder contents');
}

# ---- success, spaces, argument escaping ---------------------------------------------------------------------------------
reset_calls();
{
	my $home = new_home("my games/it's \$(touch PWNED) game");
	my ($record, $job) = run_now(request($home, exec_path => 'bin/server', precmd => 'echo pre > "$GSE_GAMEFILES/pre.txt"',
		postcmd => 'echo post > "$GSE_GAMEFILES/post.txt"'));
	check($record->{state} eq 'completed', 'success: state completed') or print "# " . JSON::PP->new->canonical->encode($record) . "\n";
	check($record->{progress_percent} == 100 && !defined $record->{error_code}, 'success: progress 100, no error');
	check(-f "$home/gamefiles/bin/server" && -f "$home/gamefiles/readme.txt", 'success: files are in <management_home>/gamefiles');
	check(!-e "$home/gamefiles/gamefiles", 'success: no gamefiles/gamefiles');
	check(!-e "$home/gamefiles/escape_link", 'success: an unsafe source link is not installed (--safe-links)');
	check(-f "$home/gamefiles/pre.txt" && -f "$home/gamefiles/post.txt", 'success: pre-install and post-install ran, in the gamefiles folder');
	check(!-e "$home/PWNED" && !-e "$home/gamefiles/PWNED" && !-e 'PWNED', 'argument escaping: a path with quotes and $(...) is never run as shell syntax');
	check(-x "$home/gamefiles/bin/server", 'permissions: the game executable is executable') if($os eq 'linux');
	my $calls = rsync_calls();
	check(index($calls, "\n$source\n") >= 0 && index($calls, "\n" . abs_path($home) . "/gamefiles/\n") >= 0, 'rsync got the source and the destination (with spaces and quotes) as single arguments');
	check($record->{installer} eq 'rsync' && $record->{game_key} eq 'testgame' && $record->{started_at} && $record->{completed_at}, 'status has installer, game_key, started_at, completed_at');
	check($record->{log_tail} =~ /state=completed/, 'the per-job log records the final state');
	check(-f "$run/installations/home_$record->{home_id}/$record->{installation_id}/install.log" && !-e "$home/gamefiles/install.log", 'the log is in agent storage, not in gamefiles');
	my @fields = qw(installation_id home_id game_key installer state phase progress_percent bytes_transferred started_at updated_at completed_at exit_code error_code error_message);
	check(!(grep { !exists $record->{$_} } @fields), 'status has every field of the contract');
	my %flat = GSE::Installation::status_fields($record);
	check(!(grep { !exists $flat{$_} } @fields) && $flat{state} eq 'completed', 'status_fields flattens every contract field');
}

# ---- failures: no post-install after a failed transfer ------------------------------------------------------------------
my %failure_case = (
	'rsync failure (exit 1)'         => ['fail:1',  'failed',  'rsync_failed',       1,  0],
	'connection timeout (exit 35)'   => ['fail:35', 'failed',  'connection_timeout', 35, 1],
	'transfer timeout (exit 30)'     => ['fail:30', 'failed',  'transfer_timeout',   30, 1],
	'connection refused (real rsync)' => ['refuse', 'failed',  'connection_failed',  10, 1],
	'partial transfer (exit 23)'     => ['fail:23', 'failed',  'partial_transfer',   23, 0],
);
foreach my $name (sort keys %failure_case)
{
	my ($mode, $state, $error_code, $exit_code, $retried) = @{ $failure_case{$name} };
	reset_calls();
	$ENV{GSE_TEST_MODE} = $mode;
	my $home = new_home('fail');
	spew("$home/gamefiles/server.cfg", "customer config\n");
	unlink($calls_file);
	my ($record) = run_now(request($home, postcmd => 'touch "$GSE_GAMEFILES/post_ran"', files_to_lock_unlock => 'server.cfg'));
	check($record->{state} eq $state && $record->{error_code} eq $error_code && $record->{exit_code} == $exit_code, "$name: $state, $error_code, exit code $exit_code")
		or print "# " . JSON::PP->new->canonical->encode($record) . "\n";
	check($record->{phase} eq 'rsync', "$name: failed phase recorded (rsync)");
	check(!-e "$home/gamefiles/post_ran", "$name: post-install did not run");
	check(slurp("$home/gamefiles/server.cfg") eq "customer config\n", "$name: customer data preserved");
	check(join(',', calls()) eq 'unlock:server.cfg,lock:server.cfg', "$name: unlocked files are locked again");
	check(($record->{attempt} > 1) == ($retried ? 1 : 0), "$name: " . ($retried ? 'retried' : 'not retried') . " (attempt $record->{attempt})");
}
{
	reset_calls();
	$ENV{GSE_TEST_MODE} = 'check_fail:35';
	my ($record) = run_now(request(new_home('check'), postcmd => 'touch "$GSE_GAMEFILES/post_ran"'));
	check($record->{state} eq 'failed' && $record->{phase} eq 'repository_check' && $record->{error_code} eq 'connection_timeout', 'repository check failure: failed in phase repository_check');
	reset_calls();
	my $home = new_home('emptyrepo');
	my ($empty) = run_now(request($home, game_key => 'emptygame', rsync_source => "rsync://files.vpn.isaserver.net/repository/games/emptygame/$os/"));
	check($empty->{state} eq 'failed' && $empty->{error_code} eq 'repository_empty', 'an empty repository folder is a failure, not an install');
	my ($missing) = run_now(request(new_home('missingrepo'), game_key => 'nosuchgame', rsync_source => "rsync://files.vpn.isaserver.net/repository/games/nosuchgame/$os/"));
	check($missing->{state} eq 'failed' && $missing->{phase} eq 'repository_check', 'a missing repository folder fails the repository check');
}
{
	reset_calls();
	$ENV{GSE_TEST_MODE} = 'sleep';
	local $GSE::Installation::LIMITS{rsync_timeout} = 2;
	local $GSE::Installation::LIMITS{rsync_attempts} = 1;
	my ($record) = run_now(request(new_home('wall'), postcmd => 'touch "$GSE_GAMEFILES/post_ran"'));
	check($record->{state} eq 'failed' && $record->{error_code} eq 'transfer_timeout', 'transfer timeout (wall clock): the hung rsync is stopped and the job fails');
	my $left = `ps -eo args 2>/dev/null | grep -c "[s]leep-for-"`;
	check($left + 0 == 0, 'transfer timeout: no hung process is left behind');
}

# ---- retry ----------------------------------------------------------------------------------------------------------------
{
	reset_calls();
	$ENV{GSE_TEST_MODE} = 'fail_once:35';
	my $home = new_home('retry');
	my ($record) = run_now(request($home, postcmd => 'touch "$GSE_GAMEFILES/post_ran"'));
	check($record->{state} eq 'completed' && $record->{attempt} == 2, 'retry: a transient failure is retried and the job completes (attempt 2)');
	check(-e "$home/gamefiles/post_ran", 'retry: post-install runs once, after the successful attempt');
	reset_calls();
	$ENV{GSE_TEST_MODE} = 'fail:35';
	my $same = new_home('again');
	my %first = request($same);
	my ($failed) = run_now(%first);
	check($failed->{state} eq 'failed', 'retry: first job fails');
	reset_calls();
	my ($second) = run_now(%first);
	check($second->{state} eq 'completed' && $second->{installation_id} ne $failed->{installation_id}, 'retry after failure: a new job for the same home completes');
}

# ---- pre-install and post-install failures ------------------------------------------------------------------------------
{
	reset_calls();
	my $home = new_home('pre');
	my ($record) = run_now(request($home, precmd => 'exit 3', files_to_lock_unlock => 'server.cfg'));
	check($record->{state} eq 'failed' && $record->{phase} eq 'pre_install' && $record->{exit_code} == 3 && $record->{error_code} eq 'pre_install_failed', 'pre-install failure: failed in pre_install with its exit code');
	check(rsync_calls() !~ /--archive/, 'pre-install failure: no transfer was started');
	check(join(',', calls()) eq 'unlock:server.cfg,lock:server.cfg', 'pre-install failure: files are locked again');

	reset_calls();
	$home = new_home('post');
	($record) = run_now(request($home, postcmd => 'exit 7', files_to_lock_unlock => 'server.cfg', exec_path => 'bin/server'));
	check($record->{state} eq 'failed' && $record->{phase} eq 'post_install' && $record->{exit_code} == 7 && $record->{error_code} eq 'post_install_failed', 'post-install failure: failed in post_install with its exit code');
	check(join(',', calls()) eq 'unlock:server.cfg,lock:server.cfg', 'post-install failure: files are locked again');

	reset_calls();
	($record) = run_now(request(new_home('noexec'), exec_path => 'bin/missing_server'));
	check($record->{state} eq 'failed' && $record->{error_code} eq 'executable_missing', 'a missing game executable after the install is a failure');
}

# ---- customer data and file protection -------------------------------------------------------------------------------------
{
	reset_calls();
	my $home = new_home('customer');
	spew("$home/gamefiles/server.cfg", "customer edited\n");
	spew("$home/gamefiles/config/server.ini", "customer ini\n");
	spew("$home/gamefiles/saves/world.dat", "customer world\n");
	spew("$home/gamefiles/saves/mine.dat", "customer only\n");
	spew("$home/gamefiles/mods/my_plugin.dll", "plugin\n");
	spew("$home/gamefiles/readme.txt", "version 1\n");
	my ($record) = run_now(request($home, protected_files => "server.cfg\nconfig/server.ini\nsaves/\nconfig/not_in_source.ini", files_to_lock_unlock => 'readme.txt'));
	check($record->{state} eq 'completed', 'protected install completes') or print "# " . JSON::PP->new->canonical->encode($record) . "\n";
	check(slurp("$home/gamefiles/server.cfg") eq "customer edited\n", 'protected file is not overwritten');
	check(slurp("$home/gamefiles/config/server.ini") eq "customer ini\n", 'protected file in a folder is not overwritten');
	check(slurp("$home/gamefiles/saves/world.dat") eq "customer world\n" && slurp("$home/gamefiles/saves/mine.dat") eq "customer only\n", 'a protected folder keeps its contents');
	check(slurp("$home/gamefiles/config/new.ini") eq "new ini from source\n", 'an unprotected file that is new is installed');
	check(slurp("$home/gamefiles/readme.txt") eq "version 2\n", 'an unprotected file is updated');
	check(slurp("$home/gamefiles/mods/my_plugin.dll") eq "plugin\n", 'customer files that are not in the source are never deleted');
	check(join(',', calls()) eq 'unlock:readme.txt,lock:readme.txt', 'only the listed files are unlocked, then locked again');

	reset_calls();
	my $fresh = new_home('fresh');
	($record) = run_now(request($fresh, protected_files => "server.cfg\nsaves/"));
	check($record->{state} eq 'completed' && slurp("$fresh/gamefiles/server.cfg") eq "default config\n" && -f "$fresh/gamefiles/saves/world.dat", 'missing protected files are installed from the source on a first install');
	check(!calls(), 'no files listed: nothing is unlocked or locked');
}
{
	reset_calls();
	my $home = new_home('link');
	make_path("$home/gamefiles");
	make_path("$outside/target");
	symlink("$outside/target", "$home/gamefiles/config");        # customer symlink where the source has a folder
	my ($record) = run_now(request($home));
	check($record->{state} eq 'completed' && !-e "$outside/target/server.ini" && !-e "$outside/target/new.ini", 'a symlink inside gamefiles is not written through to a folder outside');
	check(!-e "$outside/escape_link" && !-e "$outside/readme.txt", 'nothing is written outside gamefiles');
}

# ---- permissions ---------------------------------------------------------------------------------------------------------------
{
	reset_calls();
	my @order;
	GSE::InstallationAdapter::configure(
		apply_permissions => sub { push @order, 'permissions'; 1 },
		unlock_files => sub { push @order, 'unlock'; 1 }, lock_files => sub { push @order, 'lock'; 1 },
	);
	my ($record) = run_now(request(new_home('perm'), files_to_lock_unlock => 'server.cfg', postcmd => 'true'));
	check(join(',', @order) eq 'unlock,permissions,lock', 'order: unlock, install, permissions, then lock again');
	@order = ();
	$ENV{GSE_TEST_MODE} = 'fail:1';
	run_now(request(new_home('perm2'), files_to_lock_unlock => 'server.cfg'));
	check(join(',', @order) eq 'unlock,lock', 'failed install: permissions step is skipped, protection restored');
	GSE::InstallationAdapter::configure(apply_permissions => undef, unlock_files => sub { note_call("unlock:$_[1]"); 1 }, lock_files => sub { note_call("lock:$_[1]"); 1 });
	if($os eq 'windows') { requires_windows('ACLs for the service account, FTP and customer file management after an install (take_ownership, icacls)'); }
}

# ---- status persistence and a worker that disappears ---------------------------------------------------------------------------
{
	reset_calls();
	my $home = new_home('persist');
	my %request = request($home);
	my ($job) = GSE::Installation::accept_job(%request);
	check(-f "$job->{dir}/status.json" && !(glob("$job->{dir}/*.tmp*")), 'status record exists after accept; no temporary file is left');
	my ($record) = GSE::Installation::read_status($request{home_id});
	check($record->{state} eq 'pending', 'accepted, not completed: state is pending');
	GSE::Installation::run_job($job);
	my $on_disk = decode_json(slurp("$job->{dir}/status.json"));
	check($on_disk->{state} eq 'completed' && $on_disk->{installation_id} eq $job->{id}, 'status persists on disk');
	($record) = GSE::Installation::read_status($request{home_id}, $job->{id});
	check($record->{state} eq 'completed', 'status is read back by installation_id');
	my ($unknown, $error) = GSE::Installation::read_status($request{home_id}, '20000101T000000Z-0000');
	check(!$unknown && $error, 'an unknown installation_id is not found');
	($unknown, $error) = GSE::Installation::read_status(999999);
	check(!$unknown && $error, 'a home without installations is not found');
	($unknown) = GSE::Installation::read_status('../x');
	check(!$unknown, 'a bad home_id is refused');
}
{
	reset_calls();
	my $home = new_home('lost');
	my %request = request($home, files_to_lock_unlock => 'server.cfg');
	my ($job) = GSE::Installation::accept_job(%request);
	$job->{unlocked} = 1;
	GSE::Installation::save_private($job);
	close($job->{lock});                                   # the worker never ran: a job that vanished without a final state
	my ($record) = GSE::Installation::read_status($request{home_id});
	check($record->{state} eq 'interrupted' && $record->{error_code} eq 'worker_missing', 'a job without a worker is reported interrupted, never completed');
	check(join(',', calls()) eq 'lock:server.cfg', 'interrupted job: file protection is restored');
	my ($next) = GSE::Installation::accept_job(%request);
	check($next, 'after an interrupted job the home accepts a new installation');
	close($next->{lock}) if($next);
}

# ---- detached worker: cancel, restart, concurrency ---------------------------------------------------------------------------------
{
	local $SIG{CHLD} = 'IGNORE';        # as in the agent's server process
	reset_calls();
	$ENV{GSE_TEST_MODE} = 'sleep';
	my $game_pid = fork();
	if(!$game_pid) { POSIX::setsid(); { exec('sleep', '55'); } POSIX::_exit(1); }   # stands in for a running game server
	my $home = new_home('cancel');
	my %request = request($home, files_to_lock_unlock => 'server.cfg', postcmd => 'touch "$GSE_GAMEFILES/post_ran"');
	my ($job) = GSE::Installation::accept_job(%request);
	check($job && GSE::Installation::start_job($job), 'a detached worker starts');
	my $running = wait_for($request{home_id}, 'downloading');
	check($running && $running->{phase} eq 'rsync', 'the job reports state downloading while rsync runs');

	my ($again, $code) = GSE::Installation::accept_job(request($home, home_id => $request{home_id}));
	check(!$again && $code eq 'installation_in_progress', 'a second installation for the same home is rejected');
	my ($status) = GSE::Installation::read_status($request{home_id});
	check($status->{last_rejection} && $status->{last_rejection}{error_code} eq 'installation_in_progress', 'the rejection reason is readable through the status');
	check($status->{state} eq 'downloading', 'the running job is not disturbed by the rejected request');

	my %other = request(new_home('cancel_other'));
	my ($other_job) = GSE::Installation::accept_job(%other);
	check($other_job && GSE::Installation::start_job($other_job), 'an installation for a different home is accepted at the same time');
	check(wait_for($other{home_id}, 'downloading'), 'both homes download at once');

	my ($outcome, $record) = GSE::Installation::cancel_job($request{home_id});
	check($outcome eq 'cancelled' && $record->{state} eq 'cancelled', 'cancellation: the job records cancelled');
	check(!-e "$home/gamefiles/post_ran", 'cancellation: post-install did not run');
	check(join(',', calls()) eq 'unlock:server.cfg,lock:server.cfg', 'cancellation: file protection restored');
	my ($other_status) = GSE::Installation::read_status($other{home_id});
	check($other_status->{state} eq 'downloading', 'cancellation affects only the intended job');
	check(kill(0, $game_pid), 'cancellation does not touch a running game server process');
	my ($after) = GSE::Installation::accept_job(request($home, home_id => $request{home_id}));
	check($after, 'after cancellation the lock is released and a new installation is accepted');
	close($after->{lock}) if($after);
	my ($done_outcome) = GSE::Installation::cancel_job($request{home_id});
	check($done_outcome eq 'already_finished' || $done_outcome eq 'cancelled', 'cancelling a finished job changes nothing');
	my ($none) = GSE::Installation::cancel_job(424242);
	check($none eq 'not_found', 'cancelling a home without installations is not_found');

	# agent restart: the worker and its rsync are killed with no chance to record anything
	my $worker_pid = $other_status->{worker_pid};
	my $rsync_pid  = $other_status->{child_pid};
	kill('KILL', $worker_pid);
	select(undef, undef, undef, 0.3);
	my ($lost) = GSE::Installation::read_status($other{home_id});
	check($lost->{state} eq 'interrupted', 'agent restart during an installation: reported interrupted, not completed');
	check($rsync_pid && !kill(0, $rsync_pid), 'agent restart: the orphaned rsync is stopped when the interrupted job is recovered');
	kill('KILL', $game_pid);
	waitpid($game_pid, 0);
}
{
	reset_calls();
	$ENV{GSE_TEST_MODE} = 'sleep';
	my %request = request(new_home('terminated'), postcmd => 'touch "$GSE_GAMEFILES/post_ran"');
	my ($job) = GSE::Installation::accept_job(%request);
	GSE::Installation::start_job($job);
	my $running = wait_for($request{home_id}, 'downloading');
	kill('TERM', $running->{worker_pid});
	my $final = wait_for($request{home_id}, 'final');
	check($final && $final->{state} eq 'interrupted' && $final->{error_code} eq 'worker_terminated', 'a worker that gets SIGTERM records interrupted and stops its rsync');
}

# ---- the core must stay free of OS-specific code ---------------------------------------------------------------------------------
check(slurp($core_file) !~ /\b(chattr|icacls|cygpath|sudo|taskkill|setfacl|chown)\b/, 'the shared core contains no OS-specific commands');

print "\n$passed passed, $failures failed\n";
exit($failures ? 1 : 0);
