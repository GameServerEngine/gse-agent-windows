package GSE::Installation;

# Native rsync installation of a game payload (install contract v2).
# THIS FILE IS THE SAME IN THE LINUX AND THE WINDOWS AGENT. Do not put anything OS specific here: paths,
# ownership, ACLs, permissions, file locks and process-tree termination live in GSE::InstallationAdapter,
# which is a different file in each agent. tests/installation_test.pl and the parity check compare this file.
#
# One job = one installation of one home. The job runs in its own detached worker process and writes its state
# to <run_dir>/installations/home_<home_id>/<installation_id>/status.json (agent-owned, never in gamefiles).
# The per-home lock is a flock held by the worker, so a worker that dies releases it on its own.
#
# Steps (spec section 18): validate, lock, status record, prepare destination, repository check, unlock the
# listed files, pre-install, rsync, verify payload, post-install, permissions, verify runtime, restore file
# protection, report completed, release lock. Post-install never runs after a failed or cancelled transfer.

use strict;
use warnings;
use Fcntl qw(:flock);
use File::Basename qw(basename);
use File::Path qw(make_path remove_tree);
use JSON::PP ();
use POSIX ();
use GSE::InstallationAdapter ();

use constant CONTRACT_VERSION => 1;
use constant SOURCE_PREFIX    => 'rsync://files.vpn.isaserver.net/repository/';
# Server content (mod layers, tools) is installed over a game with the same engine, so the repository areas that may be a source are listed here.
use constant SOURCE_AREAS     => qw(games mods tools);
use constant PARTIAL_DIR      => '.gse-rsync-partial';

# Tests change these. Seconds unless the name says otherwise.
our %LIMITS = (
	rsync_attempts     => 3,
	retry_delay        => 15,
	repo_check_timeout => 120,
	rsync_timeout      => 21600,   # whole transfer, on top of rsync's own --timeout=600 idle limit
	script_timeout     => 1800,
	progress_interval  => 1,
	terminate_wait     => 5,
	cancel_wait        => 20,
	keep_jobs          => 10,
);

my @STATE_ORDER = qw(pending preparing pre_install downloading verifying post_install finalizing);
my %STATE_RANK  = map { $STATE_ORDER[$_] => $_ } 0 .. $#STATE_ORDER;
my %TERMINAL    = map { $_ => 1 } qw(completed failed cancelled interrupted);

# rsync exit codes that are worth another attempt, and the error code each one gets.
my %RETRYABLE   = map { $_ => 1 } (10, 12, 24, 30, 35, 255);
my %RSYNC_ERROR = (
	10 => 'connection_failed', 12 => 'protocol_error', 23 => 'partial_transfer', 24 => 'source_vanished',
	30 => 'transfer_timeout', 35 => 'connection_timeout',
);

my %RESERVED_KEY  = map { $_ => 1 } qw(logs log tmp temp cache metadata meta maintenance);
my %RESERVED_NAME = map { $_ => 1 } (qw(CON PRN AUX NUL), map { ("COM$_", "LPT$_") } 1 .. 9);

# ---------------------------------------------------------------------------------------------------------
# Validation. Every function returns (value, undef) or (undef, error_code, message), or a list of
# (error_code, message) for the check_* functions (empty list = fine).
# ---------------------------------------------------------------------------------------------------------

sub validate_game_key
{
	my ($key) = @_;
	return 'Game key is empty.' unless(defined $key && $key ne '');
	return 'Game key must start with a letter or digit and use only letters, digits, dot, dash and underscore.'
		unless($key =~ /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/);
	return 'Game key must not contain "..".' if(index($key, '..') >= 0);
	return 'Game key must not end with a dot.' if(substr($key, -1) eq '.');
	return 'Game key is a reserved name.' if($RESERVED_KEY{lc $key});
	(my $device = uc $key) =~ s/\..*//;
	return 'Game key is a device name.' if($RESERVED_NAME{$device});
	return '';
}

# Returns (key, undef) for a source that is exactly SOURCE_PREFIX<area>/<key>/<os>/ (area: games, mods or tools) for this agent's OS.
sub validate_rsync_source
{
	my ($source, $os) = @_;
	return (undef, 'rsync_source is empty.') unless(defined $source && $source ne '');
	return (undef, 'rsync_source has characters that are not allowed (userinfo, port, query, fragment, encoding, shell syntax).')
		if($source =~ m{[^A-Za-z0-9._/:-]});
	my $prefix = SOURCE_PREFIX;
	return (undef, 'rsync_source is not on the approved repository.') unless(index($source, $prefix) == 0);
	my $areas = join '|', SOURCE_AREAS;
	my ($area, $key, $source_os) = substr($source, length $prefix) =~ m{^($areas)/([^/]+)/([^/]+)/\z}
		or return (undef, 'rsync_source must be <repository>/<games|mods|tools>/<key>/<os>/ with a trailing slash.');
	my $key_error = validate_game_key($key);
	return (undef, "rsync_source key: $key_error") if($key_error ne '');
	return (undef, 'rsync_source is for a different operating system.') unless($source_os eq $os);
	return ($key, undef);
}

# One safe relative path per line. A trailing slash marks a directory. Characters that rsync treats as pattern
# syntax are refused, so every path is matched literally.
sub parse_protected_files
{
	my ($text) = @_;
	$text = '' unless(defined $text);
	$text =~ s/\{NEWLINE_TOKEN\}/\n/g;
	my (@paths, %seen);
	foreach my $line (split /[\r\n]+/, $text)
	{
		$line =~ s/^\s+|\s+\z//g;
		next if($line eq '');
		return (undef, "Protected path is too long: $line") if(length($line) > 240);
		return (undef, "Protected path is not safe: $line") if($line =~ m{[\x00-\x1F\x7F\\*?\[\]:"<>|]} || $line =~ m{^/} || $line =~ m{//});
		my @segments = split m{/}, $line;
		return (undef, "Protected path is not safe: $line") if(grep { $_ eq '.' || $_ eq '..' || $_ eq PARTIAL_DIR } @segments);
		push @paths, $line unless($seen{$line}++);
	}
	return (undef, 'Too many protected paths.') if(@paths > 200);
	return (\@paths, undef);
}

# Path of $path inside $gamefiles (absolute and under it, or relative to it). '' for an empty path.
sub resolve_payload_path
{
	my ($gamefiles, $path) = @_;
	return ('', undef) unless(defined $path && $path ne '');
	$path = GSE::InstallationAdapter::to_posix_path($path);
	return (undef, 'Path has control characters.') if($path =~ /[\x00-\x1F\x7F]/);
	$path =~ s{/+}{/}g;
	if($path =~ m{^/})
	{
		return (undef, 'Path is outside gamefiles.') unless($path eq $gamefiles || index($path, "$gamefiles/") == 0);
		$path = substr($path, length $gamefiles);
		$path =~ s{^/}{};
	}
	return (undef, 'Path is not safe.') if($path =~ m{[\\:]});
	my @segments = grep { $_ ne '' && $_ ne '.' } split m{/}, $path;
	return (undef, 'Path has a parent directory segment.') if(grep { $_ eq '..' } @segments);
	return (join('/', $gamefiles, @segments), undef);
}

sub check_home_id
{
	my ($in, $req) = @_;
	return ('invalid_home_id', 'home_id must be a number.') unless(defined $in->{home_id} && $in->{home_id} =~ /^[0-9]{1,18}\z/);
	$req->{home_id} = $in->{home_id};
	return ();
}

sub check_game_key
{
	my ($in, $req) = @_;
	my $error = validate_game_key($in->{game_key});
	return ('invalid_game_key', $error) if($error ne '');
	$req->{game_key} = $in->{game_key};
	return ();
}

sub check_source
{
	my ($in, $req) = @_;
	my $os = GSE::InstallationAdapter::os_name();
	my ($key, $error) = validate_rsync_source($in->{rsync_source}, $os);
	return ('invalid_rsync_source', $error) unless(defined $key);
	return ('source_key_mismatch', 'rsync_source key differs from game_key.') unless($key eq $req->{game_key});
	$req->{source} = $in->{rsync_source};
	return ();
}

sub check_management_home
{
	my ($in, $req) = @_;
	my $home = $in->{management_home};
	return ('invalid_management_home', 'management_home is required.') unless(defined $home && $home ne '');
	$home = GSE::InstallationAdapter::to_posix_path($home);
	return ('invalid_management_home', 'management_home has control characters.') if($home =~ /[\x00-\x1F\x7F]/);
	return ('invalid_management_home', 'management_home must be an absolute path.') unless($home =~ m{^/});
	return ('invalid_management_home', 'management_home has a parent directory segment.') if(grep { $_ eq '..' } split m{/}, $home);

	# A new server has no folder yet: create the management home (gamefiles follows in the
	# preparing step), but only below an existing folder that is not the file system root.
	if(!-e $home && !-l $home)
	{
		my @segments = grep { length } split m{/}, $home;
		(my $parent = $home) =~ s{/+[^/]+/*\z}{};
		my $parent_real = $parent ne '' ? GSE::InstallationAdapter::real_path($parent) : undef;
		my $run_dir = GSE::InstallationAdapter::real_path(GSE::InstallationAdapter::run_dir());
		if(@segments >= 2 && defined $parent_real && -d $parent_real
			&& !(defined $run_dir && path_is_inside($parent_real, $run_dir)))
		{
			eval { make_path($home) };
		}
	}

	my $real = GSE::InstallationAdapter::real_path($home);
	return ('invalid_management_home', 'management_home is not an existing directory.') unless(defined $real && -d $real);
	return ('invalid_management_home', 'management_home is too close to the file system root.') if(grep({ length } split m{/}, $real) < 2);
	return ('management_home_is_gamefiles', 'management_home is a gamefiles folder; send the folder that contains gamefiles.')
		if(lc(basename($real)) eq 'gamefiles');
	my $run_dir = GSE::InstallationAdapter::real_path(GSE::InstallationAdapter::run_dir());
	return ('invalid_management_home', 'management_home overlaps the agent installation.')
		if(defined $run_dir && (path_is_inside($real, $run_dir) || path_is_inside($run_dir, $real)));

	$req->{management_home} = $real;
	$req->{gamefiles}       = "$real/gamefiles";
	return check_gamefiles_folder($req->{management_home}, $req->{gamefiles});
}

# gamefiles must be a real folder directly inside the management home. A link or junction is refused.
sub check_gamefiles_folder
{
	my ($home, $gamefiles) = @_;
	return () unless(-e $gamefiles || -l $gamefiles);
	return ('gamefiles_escapes_home', 'gamefiles is a link or junction.') if(GSE::InstallationAdapter::is_link($gamefiles));
	return ('gamefiles_escapes_home', 'gamefiles is not a directory.') unless(-d $gamefiles);
	my $real = GSE::InstallationAdapter::real_path($gamefiles);
	return ('gamefiles_escapes_home', 'gamefiles resolves outside the management home.')
		unless(defined $real && GSE::InstallationAdapter::same_path($real, $gamefiles));
	return ();
}

sub path_is_inside
{
	my ($path, $root) = @_;
	return 1 if(GSE::InstallationAdapter::same_path($path, $root));
	return GSE::InstallationAdapter::same_path(substr($path, 0, length($root) + 1), "$root/") ? 1 : 0;
}

sub check_exec_paths
{
	my ($in, $req) = @_;
	foreach my $field (qw(exec_folder_path exec_path))
	{
		my ($path, $error) = resolve_payload_path($req->{gamefiles}, $in->{$field});
		return ("invalid_$field", "$field: $error") unless(defined $path);
		$req->{$field} = $path;
	}
	return ();
}

sub check_protected_files
{
	my ($in, $req) = @_;
	my ($paths, $error) = parse_protected_files($in->{protected_files});
	return ('invalid_protected_files', $error) unless($paths);
	$req->{protected} = $paths;
	return ();
}

sub check_install_mode
{
	my ($in, $req) = @_;
	my $mode = (defined $in->{install_mode} && $in->{install_mode} ne '') ? $in->{install_mode} : 'update';
	return ('invalid_install_mode', 'install_mode must be install, update or repair.') unless($mode =~ /^(?:install|update|repair)\z/);
	$req->{install_mode} = $mode;
	foreach my $field (qw(precmd postcmd files_to_lock_unlock))
	{
		my $text = defined $in->{$field} ? $in->{$field} : '';
		$text =~ s/\{NEWLINE_TOKEN\}/\n/g;
		$req->{$field} = $text;
	}
	return ();
}

# Returns (\%request, undef) or (undef, error_code, message).
sub validate_request
{
	my (%in) = @_;
	my %req;
	foreach my $check (\&check_home_id, \&check_game_key, \&check_source, \&check_management_home, \&check_exec_paths,
		\&check_protected_files, \&check_install_mode)
	{
		my ($code, $message) = $check->(\%in, \%req);
		return (undef, $code, $message) if(defined $code);
	}
	return (undef, 'rsync_missing', 'The rsync client is not installed.') unless(-x GSE::InstallationAdapter::rsync_binary());
	return (\%req, undef);
}

# ---------------------------------------------------------------------------------------------------------
# rsync arguments. Everything is an argument list. No value from the Panel or the XML reaches a shell.
# ---------------------------------------------------------------------------------------------------------

sub rsync_base_args
{
	my ($mode) = @_;
	return (
		'--archive', '--no-owner', '--no-group', '--safe-links',
		'--partial', '--partial-dir=' . PARTIAL_DIR,
		'--contimeout=30', '--timeout=600',
		'--no-inc-recursive',            # the whole file list is known first, so progress2 percentages are reliable
		'--info=progress2', '--stats',
		($mode eq 'repair' ? '--checksum' : ()),
	);
}

sub destination_arg
{
	my ($req) = @_;
	return "$req->{gamefiles}/";
}

# The main transfer leaves protected paths alone.
sub transfer_args
{
	my ($req) = @_;
	return (rsync_base_args($req->{install_mode}), (map { "--exclude=/$_" } @{ $req->{protected} }), $req->{source}, destination_arg($req));
}

# The second pass installs protected paths that are missing and never touches one that exists.
sub protected_pass_args
{
	my ($req) = @_;
	my (@rules, %seen);
	foreach my $path (@{ $req->{protected} })
	{
		(my $clean = $path) =~ s{/\z}{};
		my @segments = split m{/}, $clean;
		my @parents  = map { '/' . join('/', @segments[0 .. $_]) . '/' } 0 .. $#segments - 1;
		push @rules, grep { !$seen{$_}++ } @parents, ($path =~ m{/\z} ? "/$clean/***" : "/$clean");
	}
	return (rsync_base_args($req->{install_mode}), '--ignore-existing', (map { "--include=$_" } @rules), '--exclude=*',
		$req->{source}, destination_arg($req));
}

sub repo_check_args
{
	my ($req) = @_;
	return ('--list-only', '--dirs', '--contimeout=30', '--timeout=60', $req->{source});
}

# ---------------------------------------------------------------------------------------------------------
# Files: status, log, lock. Status is written atomically (temp file, then rename).
# ---------------------------------------------------------------------------------------------------------

sub now_utc { return POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime); }

sub home_dir
{
	my ($home_id) = @_;
	return GSE::InstallationAdapter::run_dir() . "/installations/home_$home_id";
}

sub write_json
{
	my ($path, $data) = @_;
	my $temp = "$path.tmp$$";
	open(my $fh, '>', $temp) or die "Cannot write $temp: $!";
	print {$fh} JSON::PP->new->canonical->pretty->encode($data);
	close($fh) or die "Cannot write $temp: $!";
	rename($temp, $path) or die "Cannot rename $temp: $!";
}

sub read_json
{
	my ($path) = @_;
	open(my $fh, '<', $path) or return undef;
	local $/;
	my $text = <$fh>;
	close($fh);
	return eval { JSON::PP::decode_json($text) };
}

sub log_line
{
	my ($job, $text) = @_;
	return unless(open(my $fh, '>>', "$job->{dir}/install.log"));
	$text =~ s/[^\x09\x20-\x7E]/?/g;
	print {$fh} now_utc() . " $text\n";
	close($fh);
}

sub save_status
{
	my ($job) = @_;
	$job->{record}{updated_at} = now_utc();
	write_json("$job->{dir}/status.json", $job->{record});
}

sub save_private
{
	my ($job) = @_;
	write_json("$job->{dir}/job.json", { request => $job->{request}, unlocked => $job->{unlocked} ? 1 : 0 });
}

sub try_home_lock
{
	my ($home_dir) = @_;
	make_path($home_dir);
	open(my $fh, '>>', "$home_dir/install.lock") or return undef;
	return flock($fh, LOCK_EX | LOCK_NB) ? $fh : undef;
}

sub set_state
{
	my ($job, $state, $phase) = @_;
	my $current = $job->{record}{state};
	die "State $current is final.\n" if($TERMINAL{$current});
	die "State cannot go from $current to $state.\n" if(!$TERMINAL{$state} && $STATE_RANK{$state} < $STATE_RANK{$current});
	$job->{record}{state} = $state;
	$job->{record}{phase} = $phase;
	log_line($job, "state=$state phase=$phase");
	save_status($job);
}

sub fail_record
{
	my ($code, $message, $exit_code) = @_;
	return { error_code => $code, error_message => $message, exit_code => $exit_code };
}

sub record_rejection
{
	my ($home_id, $code, $message) = @_;
	return unless(defined $home_id && $home_id =~ /^[0-9]{1,18}\z/);
	my $dir = home_dir($home_id);
	make_path($dir);
	write_json("$dir/last_rejection.json", { at => now_utc(), error_code => $code, error_message => $message });
}

# ---------------------------------------------------------------------------------------------------------
# Accepting a request. Everything that can be refused is refused here, before a worker exists.
# Returns ($job) or (undef, error_code, message).
# ---------------------------------------------------------------------------------------------------------

sub accept_job
{
	my (%in) = @_;
	my ($request, $code, $message) = validate_request(%in);
	if(!$request)
	{
		record_rejection($in{home_id}, $code, $message);
		return (undef, $code, $message);
	}
	my $home_dir = home_dir($request->{home_id});
	my $lock = try_home_lock($home_dir);
	if(!$lock)
	{
		record_rejection($request->{home_id}, 'installation_in_progress', 'Another installation is running for this home.');
		return (undef, 'installation_in_progress', 'Another installation is running for this home.');
	}
	recover_stale_jobs($home_dir);
	return new_job($request, $home_dir, $lock);
}

sub new_job
{
	my ($request, $home_dir, $lock) = @_;
	my $id  = POSIX::strftime('%Y%m%dT%H%M%SZ', gmtime) . sprintf('-%04x%04x', $$ & 0xFFFF, int(rand(0x10000)));
	my $dir = "$home_dir/$id";
	make_path($dir);
	my $job = {
		id => $id, dir => $dir, lock => $lock, request => $request, unlocked => 0,
		record => {
			installation_id => $id, home_id => $request->{home_id} + 0, game_key => $request->{game_key}, installer => 'rsync',
			state => 'pending', phase => 'accepted', progress_percent => undef, bytes_transferred => 0,
			started_at => now_utc(), updated_at => now_utc(), completed_at => undef,
			exit_code => undef, error_code => undef, error_message => undef,
			attempt => 0, install_mode => $request->{install_mode}, log_file => "$dir/install.log",
		},
	};
	save_private($job);
	save_status($job);
	write_json("$home_dir/latest.json", { installation_id => $id });
	log_line($job, "accepted home=$request->{home_id} game_key=$request->{game_key} mode=$request->{install_mode} source=$request->{source}");
	prune_old_jobs($home_dir, $id);
	return $job;
}

sub prune_old_jobs
{
	my ($home_dir, $current) = @_;
	opendir(my $dh, $home_dir) or return;
	my @ids = sort grep { /^\d{8}T\d{6}Z-[0-9a-f]+\z/ && $_ ne $current } readdir($dh);
	closedir($dh);
	my $surplus = @ids - ($LIMITS{keep_jobs} - 1);
	remove_tree("$home_dir/$_") foreach(@ids[0 .. $surplus - 1]);
}

# ---------------------------------------------------------------------------------------------------------
# Running a job. start_job detaches a worker; run_job is the worker body (tests call it directly).
# ---------------------------------------------------------------------------------------------------------

sub start_job
{
	my ($job) = @_;
	local $SIG{CHLD} = 'DEFAULT';      # the agent's server ignores SIGCHLD; waitpid needs it back
	my $pid = fork();
	if(!defined $pid)
	{
		finish_job($job, fail_record('worker_start_failed', "The installation worker could not be started: $!"));
		close($job->{lock});
		return 0;
	}
	if($pid)
	{
		waitpid($pid, 0);
		close($job->{lock});       # the worker keeps its own copy of the lock
		return 1;
	}
	POSIX::setsid();
	my $worker = fork();
	POSIX::_exit(defined $worker ? 0 : 1) if(!defined $worker || $worker);
	detach_from_agent($job);
	run_job($job);
	POSIX::_exit(0);
}

# The worker must not hold the agent's sockets or log files open.
sub detach_from_agent
{
	my ($job) = @_;
	my $keep = fileno($job->{lock});
	POSIX::close($_) foreach(grep { $_ != $keep } 3 .. 255);
	open(STDIN,  '<', '/dev/null');
	open(STDOUT, '>', '/dev/null');
	open(STDERR, '>', '/dev/null');
	$SIG{CHLD} = 'DEFAULT';
	$SIG{TERM} = sub { $job->{terminated} = 1; };
}

sub run_job
{
	my ($job) = @_;
	$job->{record}{worker_pid} = $$;
	my $failure = eval { run_steps($job) };
	$failure = fail_record('internal_error', "Unexpected error: $@") if($@);
	finish_job($job, $failure);
	close($job->{lock}) if($job->{lock});
	return $job->{record}{state};
}

sub run_steps
{
	my ($job) = @_;
	my @steps = (
		[preparing    => 'prepare_destination', \&step_prepare_destination],
		[preparing    => 'repository_check',    \&step_repository_check],
		[preparing    => 'unlock_files',        \&step_unlock_files],
		[pre_install  => 'pre_install',         sub { return script_step($_[0], 'pre_install', $_[0]{request}{precmd}); }],
		[downloading  => 'rsync',               \&step_transfer],
		[verifying    => 'verify_payload',      \&step_verify_payload],
		[post_install => 'post_install',        sub { return script_step($_[0], 'post_install', $_[0]{request}{postcmd}); }],
		[finalizing   => 'permissions',         \&step_permissions],
		[finalizing   => 'verify_runtime',      \&step_verify_runtime],
	);
	foreach my $step (@steps)
	{
		my $stop = stop_requested($job);
		return $stop if($stop);
		set_state($job, $step->[0], $step->[1]);
		my $failure = $step->[2]->($job);
		return $failure if($failure);
	}
	return undef;
}

# A cancel request or a TERM signal. Returns a failure record or undef.
sub stop_requested
{
	my ($job) = @_;
	return { cancelled => 1 } if(-e "$job->{dir}/cancel");
	return { interrupted => 1, error_code => 'worker_terminated', error_message => 'The installation worker was stopped.' } if($job->{terminated});
	return undef;
}

# Steps 16 to 18: restore file protection, record the final state, release the lock.
sub finish_job
{
	my ($job, $failure) = @_;
	my $record = $job->{record};
	eval { set_state($job, 'finalizing', 'restore_protection'); 1 } if(!$failure);
	restore_protection($job);
	if(!$failure)
	{
		$record->{progress_percent} = 100;
		$record->{phase} = 'done';
		return finish_state($job, 'completed');
	}
	$record->{exit_code}     = $failure->{exit_code};
	$record->{error_code}    = $failure->{error_code};
	$record->{error_message} = $failure->{error_message};
	return finish_state($job, 'cancelled') if($failure->{cancelled});
	return finish_state($job, 'interrupted') if($failure->{interrupted});
	$record->{error_code} ||= 'failed';
	return finish_state($job, 'failed');
}

sub finish_state
{
	my ($job, $state) = @_;
	my $record = $job->{record};
	$record->{state}        = $state;
	$record->{completed_at} = now_utc();
	$record->{worker_pid}   = undef;
	log_line($job, "state=$state phase=" . ($record->{phase} || '') . ' exit_code=' . (defined $record->{exit_code} ? $record->{exit_code} : '') .
		' error=' . ($record->{error_code} || ''));
	save_status($job);
}

sub restore_protection
{
	my ($job) = @_;
	return unless($job->{unlocked});
	log_line($job, 'restoring file protection');
	eval { GSE::InstallationAdapter::lock_files($job->{request}{gamefiles}, $job->{request}{files_to_lock_unlock}); 1 }
		or log_line($job, "restoring file protection failed: $@");
	$job->{unlocked} = 0;
	save_private($job);
}

# ---------------------------------------------------------------------------------------------------------
# Steps. A step returns undef (fine) or a failure record.
# ---------------------------------------------------------------------------------------------------------

sub step_prepare_destination
{
	my ($job) = @_;
	my $req = $job->{request};
	my $ok = eval { GSE::InstallationAdapter::prepare_destination($req->{gamefiles}) };
	return fail_record('prepare_failed', 'The gamefiles folder could not be prepared.') unless($ok && -d $req->{gamefiles});
	my ($code, $message) = check_gamefiles_folder($req->{management_home}, $req->{gamefiles});
	return fail_record($code, $message) if(defined $code);
	return undef;
}

sub step_repository_check
{
	my ($job) = @_;
	my @lines;
	my $result = rsync_with_retries($job, [repo_check_args($job->{request})], timeout => $LIMITS{repo_check_timeout},
		on_line => sub { return 0 unless($_[0] =~ /^[-dl][-rwxsStT]{9}\s/); push @lines, $_[0] if(@lines < 50 && $_[0] !~ /\s\.\z/); return 1; });
	return $result if($result);
	return fail_record('repository_empty', 'The repository folder for this game is empty.') unless(@lines);
	return undef;
}

sub step_unlock_files
{
	my ($job) = @_;
	my $text = $job->{request}{files_to_lock_unlock};
	return undef unless($text =~ /\S/);
	$job->{unlocked} = 1;               # recorded first, so a crash after unlocking still gets the files locked again
	save_private($job);
	eval { GSE::InstallationAdapter::unlock_files($job->{request}{gamefiles}, $text); 1 }
		or return fail_record('unlock_failed', "Locked files could not be unlocked: $@");
	return undef;
}

# Pre-install and post-install run as bash scripts in the job folder. Exit code 0 is the only success.
sub script_step
{
	my ($job, $name, $text) = @_;
	return undef unless($text =~ /\S/);
	my $script = "$job->{dir}/$name.sh";
	open(my $fh, '>', $script) or return fail_record("${name}_failed", "Cannot write $script: $!");
	print {$fh} join("\n", split(/\r?\n/, $text)) . "\n";
	close($fh);
	my $req = $job->{request};
	my $result = run_command($job, ['/bin/bash', $script], cwd => $req->{gamefiles}, timeout => $LIMITS{script_timeout}, marker => $script,
		env => { GSE_HOME_ID => $req->{home_id}, GSE_GAME_KEY => $req->{game_key}, GSE_MANAGEMENT_HOME => $req->{management_home},
			GSE_GAMEFILES => $req->{gamefiles}, GSE_INSTALLATION_ID => $job->{id} });
	return { cancelled => 1 } if($result->{stopped} && $result->{stopped} eq 'cancelled');
	return { interrupted => 1, error_code => 'worker_terminated', error_message => 'The installation worker was stopped.' } if($result->{stopped});
	return fail_record("${name}_timeout", "The $name script ran too long.", $result->{exit_code}) if($result->{timed_out});
	return fail_record("${name}_failed", "The $name script failed.", $result->{exit_code}) if($result->{exit_code} != 0);
	return undef;
}

# The main pass, then the pass for protected paths. Both are retried as one unit.
sub step_transfer
{
	my ($job) = @_;
	my $req = $job->{request};
	my $failure;
	for my $attempt (1 .. $LIMITS{rsync_attempts})
	{
		$job->{record}{attempt} = $attempt;
		$job->{bytes_done} = 0;
		$failure = transfer_once($job);
		return undef unless($failure);
		return $failure unless($failure->{retry} && $attempt < $LIMITS{rsync_attempts});
		log_line($job, "attempt $attempt failed with exit code $failure->{exit_code}; retrying");
		my $stop = wait_interruptibly($job, $LIMITS{retry_delay});
		return $stop if($stop);
	}
	return $failure;
}

sub transfer_once
{
	my ($job) = @_;
	my $req = $job->{request};
	my $failure = transfer_pass($job, [transfer_args($req)], 1);
	return $failure if($failure || !@{ $req->{protected} });
	return transfer_pass($job, [protected_pass_args($req)], 0);
}

sub transfer_pass
{
	my ($job, $args, $reports_percent) = @_;
	my $progress = { bytes => 0 };
	my $result = run_command($job, [GSE::InstallationAdapter::rsync_binary(), @$args], timeout => $LIMITS{rsync_timeout},
		marker => destination_arg($job->{request}), on_line => sub { return note_rsync_line($job, $progress, $reports_percent, $_[0]); });
	$job->{bytes_done} += $progress->{bytes};
	return rsync_failure($result);
}

# Turns a finished rsync command into undef (success) or a failure record. retry=1 marks transient failures.
sub rsync_failure
{
	my ($result) = @_;
	return { cancelled => 1 } if($result->{stopped} && $result->{stopped} eq 'cancelled');
	return { interrupted => 1, error_code => 'worker_terminated', error_message => 'The installation worker was stopped.' } if($result->{stopped});
	if($result->{timed_out})
	{
		my $failure = fail_record('transfer_timeout', 'The transfer ran longer than the time limit.', $result->{exit_code});
		$failure->{retry} = 1;
		return $failure;
	}
	my $code = $result->{exit_code};
	return undef if($code == 0);
	my $failure = fail_record($RSYNC_ERROR{$code} || 'rsync_failed', "rsync exited with code $code.", $code);
	$failure->{retry} = $RETRYABLE{$code} ? 1 : 0;
	return $failure;
}

# Keeps progress2 and --stats numbers. Returns true when the line was progress (not worth logging).
sub note_rsync_line
{
	my ($job, $progress, $reports_percent, $line) = @_;
	if($line =~ /^\s*([\d,]+)\s+(\d+)%\s+\S+\s+\d+:\d\d:\d\d/)
	{
		(my $bytes = $1) =~ s/,//g;
		$progress->{bytes} = $bytes;
		note_progress($job, $bytes, $reports_percent ? $2 : undef);
		return 1;
	}
	if($line =~ /^Total transferred file size:\s*([\d,]+) bytes/)
	{
		(my $bytes = $1) =~ s/,//g;
		$progress->{bytes} = $bytes;
		note_progress($job, $bytes, undef, 1);
	}
	return 0;
}

sub note_progress
{
	my ($job, $bytes, $percent, $force) = @_;
	my $record = $job->{record};
	$record->{bytes_transferred} = $job->{bytes_done} + $bytes;
	$record->{progress_percent}  = $percent if(defined $percent);
	return if(!$force && time - ($job->{progress_saved} || 0) < $LIMITS{progress_interval});
	$job->{progress_saved} = time;
	save_status($job);
}

sub step_verify_payload
{
	my ($job) = @_;
	my $gamefiles = $job->{request}{gamefiles};
	opendir(my $dh, $gamefiles) or return fail_record('payload_missing', "Cannot read the gamefiles folder: $!");
	my @entries = grep { $_ ne '.' && $_ ne '..' && $_ ne PARTIAL_DIR } readdir($dh);
	closedir($dh);
	return fail_record('payload_empty', 'No game files were installed.') unless(@entries);
	return undef;
}

sub step_permissions
{
	my ($job) = @_;
	my $req = $job->{request};
	my $ok = eval { GSE::InstallationAdapter::apply_permissions($req->{management_home}, $req->{gamefiles}, $req->{exec_path}); 1 };
	return fail_record('permissions_failed', "Permissions could not be applied: $@") unless($ok);
	return undef;
}

sub step_verify_runtime
{
	my ($job) = @_;
	my $exec = $job->{request}{exec_path};
	return undef if($exec eq '' || -f $exec);
	return fail_record('executable_missing', 'The game executable is not in the installed files.');
}

# ---------------------------------------------------------------------------------------------------------
# Running processes: argument lists only, own process group, timeout, cancellation, output to the job log.
# Returns { exit_code, signal, timed_out, stopped => 'cancelled' | 'terminated' | undef }.
# ---------------------------------------------------------------------------------------------------------

sub run_command
{
	my ($job, $argv, %option) = @_;
	pipe(my $reader, my $writer) or return { exit_code => 127 };
	my $pid = fork();
	return { exit_code => 127 } unless(defined $pid);
	exec_child($argv, $writer, $reader, \%option) if(!$pid);
	close($writer);
	my $result = watch_child($job, $pid, $reader, \%option);
	close($reader);
	return $result;
}

sub exec_child
{
	my ($argv, $writer, $reader, $option) = @_;
	POSIX::setpgid(0, 0);
	close($reader);
	chdir($option->{cwd}) if(defined $option->{cwd});
	open(STDIN, '<', '/dev/null');
	open(STDOUT, '>&', $writer);
	open(STDERR, '>&', $writer);
	$ENV{$_} = $option->{env}{$_} foreach(keys %{ $option->{env} || {} });
	{ exec { $argv->[0] } @$argv; }
	POSIX::_exit(127);
}

sub watch_child
{
	my ($job, $pid, $reader, $option) = @_;
	my %result = (exit_code => 0, timed_out => 0, stopped => undef);
	my $io = { pending => '', eof => 0 };
	my $deadline = time + ($option->{timeout} || 3600);
	remember_child($job, $pid, $option->{marker});
	while(1)
	{
		pump_output($job, $reader, $io, $option->{on_line}, 0.5);
		if(waitpid($pid, POSIX::WNOHANG()) == $pid)
		{
			$result{status} = $?;
			1 while(pump_output($job, $reader, $io, $option->{on_line}, 0));
			last;
		}
		my $stop = stop_requested($job);
		$result{stopped} = $stop->{cancelled} ? 'cancelled' : 'terminated' if($stop);
		$result{timed_out} = 1 if(time > $deadline);
		next unless($result{stopped} || $result{timed_out});
		GSE::InstallationAdapter::terminate_tree($pid);
		$result{status} = 255 << 8;
		last;
	}
	log_line($job, $io->{pending}) if($io->{pending} =~ /\S/);
	forget_child($job);
	$result{exit_code} = $result{status} >> 8;
	$result{exit_code} = 255 if($result{status} & 127);
	return \%result;
}

# Reads what is available (waiting up to $wait seconds), logs complete lines and keeps the rest. rsync updates
# its progress with carriage returns, so \r ends a line too. Returns the number of bytes read.
sub pump_output
{
	my ($job, $reader, $io, $on_line, $wait) = @_;
	if($io->{eof})
	{
		select(undef, undef, undef, $wait);
		return 0;
	}
	my $bits = '';
	vec($bits, fileno($reader), 1) = 1;
	return 0 unless(select($bits, undef, undef, $wait) > 0);
	my $count = sysread($reader, my $chunk, 65536);
	if(!$count)
	{
		$io->{eof} = 1;
		return 0;
	}
	my @lines = split /[\r\n]/, $io->{pending} . $chunk, -1;
	$io->{pending} = pop @lines;
	foreach my $line (grep { $_ ne '' } @lines)
	{
		my $consumed = $on_line ? $on_line->($line) : 0;
		log_line($job, substr($line, 0, 2000)) unless($consumed);
	}
	return $count;
}

# The child id and a word from its command line go into the private job file, so a later cancel can find the
# process again without trusting a pid that may have been reused.
sub remember_child
{
	my ($job, $pid, $marker) = @_;
	$job->{record}{child_pid} = $pid;
	$job->{record}{child_marker} = defined $marker ? $marker : '';
	save_status($job);
}

sub forget_child
{
	my ($job) = @_;
	$job->{child_pid} = undef;
	$job->{record}{child_pid} = undef;
	$job->{record}{child_marker} = undef;
}

# Waits up to $seconds, checking for a stop request twice a second. Returns a failure record or undef.
sub wait_interruptibly
{
	my ($job, $seconds) = @_;
	my $until = time + $seconds;
	while(time < $until)
	{
		my $stop = stop_requested($job);
		return $stop if($stop);
		select(undef, undef, undef, 0.5);
	}
	return undef;
}

# A checked rsync command with the same retry rules as the transfer (used for the repository check).
sub rsync_with_retries
{
	my ($job, $args, %option) = @_;
	my $failure;
	for my $attempt (1 .. $LIMITS{rsync_attempts})
	{
		my $result = run_command($job, [GSE::InstallationAdapter::rsync_binary(), @$args], %option);
		$failure = rsync_failure($result);
		return undef unless($failure);
		return $failure unless($failure->{retry} && $attempt < $LIMITS{rsync_attempts});
		my $stop = wait_interruptibly($job, $LIMITS{retry_delay});
		return $stop if($stop);
	}
	return $failure;
}

# ---------------------------------------------------------------------------------------------------------
# Status and cancellation (called by the RPC handlers).
# ---------------------------------------------------------------------------------------------------------

sub valid_ids
{
	my ($home_id, $installation_id) = @_;
	return 0 unless(defined $home_id && $home_id =~ /^[0-9]{1,18}\z/);
	return 1 unless(defined $installation_id && $installation_id ne '');
	return $installation_id =~ /^[A-Za-z0-9-]{1,64}\z/ ? 1 : 0;
}

sub find_job_dir
{
	my ($home_id, $installation_id) = @_;
	return (undef, 'invalid home_id or installation_id') unless(valid_ids($home_id, $installation_id));
	my $home_dir = home_dir($home_id);
	if(!defined $installation_id || $installation_id eq '')
	{
		my $latest = read_json("$home_dir/latest.json");
		$installation_id = $latest ? $latest->{installation_id} : undef;
	}
	return (undef, 'no installation recorded for this home') unless(defined $installation_id && -d "$home_dir/$installation_id");
	return ("$home_dir/$installation_id", undef);
}

# Returns the status record (plus log_tail and last_rejection) or (undef, message). A job that has no worker and
# no final state is reported interrupted; it is never reported completed.
sub read_status
{
	my ($home_id, $installation_id) = @_;
	my ($dir, $error) = find_job_dir($home_id, $installation_id);
	return (undef, $error) unless($dir);
	my $record = read_json("$dir/status.json") or return (undef, 'status record is unreadable');
	if(!$TERMINAL{$record->{state}})
	{
		my $lock = try_home_lock(home_dir($home_id));
		if($lock)
		{
			recover_job($dir);
			$record = read_json("$dir/status.json") || $record;
			close($lock);
		}
	}
	$record->{log_tail}      = log_tail("$dir/install.log");
	$record->{last_rejection} = read_json(home_dir($home_id) . '/last_rejection.json');
	return ($record, undef);
}

sub log_tail
{
	my ($path) = @_;
	open(my $fh, '<', $path) or return '';
	my $size = -s $fh;
	seek($fh, $size > 4096 ? $size - 4096 : 0, 0);
	local $/;
	my $text = <$fh>;
	close($fh);
	return defined $text ? $text : '';
}

# Every unfinished job of a home whose lock we hold has lost its worker.
sub recover_stale_jobs
{
	my ($home_dir) = @_;
	opendir(my $dh, $home_dir) or return;
	my @dirs = grep { -f "$home_dir/$_/status.json" } readdir($dh);
	closedir($dh);
	recover_job("$home_dir/$_") foreach(@dirs);
}

# Finishes a job whose worker is gone (the caller holds the home lock): stop what it left running, put the file
# protection back, and record the final state.
sub recover_job
{
	my ($dir) = @_;
	my $record = read_json("$dir/status.json") or return;
	return if($TERMINAL{$record->{state}});
	my $private = read_json("$dir/job.json") || {};
	my $job = { dir => $dir, record => $record, request => $private->{request} || {}, unlocked => $private->{unlocked} };
	GSE::InstallationAdapter::terminate_tree($record->{child_pid})
		if($record->{child_pid} && GSE::InstallationAdapter::child_matches($record->{child_pid}, $record->{child_marker}));
	restore_protection($job);
	my $cancelled = -e "$dir/cancel";
	$record->{error_code}    = $cancelled ? 'cancelled' : 'worker_missing';
	$record->{error_message} = $cancelled ? 'Cancelled.' : 'The installation worker is gone and left no final result.';
	$record->{child_pid}     = undef;
	finish_state($job, $cancelled ? 'cancelled' : 'interrupted');
}

# Asks the job to stop and waits for its worker to record the result. Returns (outcome, record) where outcome is
# cancelled, cancelling, already_finished or not_found.
sub cancel_job
{
	my ($home_id, $installation_id) = @_;
	my ($dir, $error) = find_job_dir($home_id, $installation_id);
	return ('not_found', undef, $error) unless($dir);
	my ($record) = read_status($home_id, $installation_id);
	return ('not_found', undef, 'status record is unreadable') unless($record);
	return ('already_finished', $record) if($TERMINAL{$record->{state}});
	open(my $fh, '>>', "$dir/cancel") or return ('not_found', $record, "cannot write cancel flag: $!");
	close($fh);
	my $until = time + $LIMITS{cancel_wait};
	while(time < $until)
	{
		($record) = read_status($home_id, $installation_id);
		return ($record->{state} eq 'cancelled' ? 'cancelled' : 'already_finished', $record) if($TERMINAL{$record->{state}});
		select(undef, undef, undef, 0.25);
	}
	return ('cancelling', $record);
}

# The status record as flat text fields, the shape of every other structured reply of the agent.
sub status_fields
{
	my ($record) = @_;
	my %fields = map { $_ => (defined $record->{$_} ? $record->{$_} : '') } qw(installation_id home_id game_key installer state phase
		progress_percent bytes_transferred started_at updated_at completed_at exit_code error_code error_message attempt install_mode log_tail);
	$fields{installation_json} = JSON::PP->new->canonical->encode($record);
	return %fields;
}

1;
