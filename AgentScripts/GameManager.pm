package GameManager;
# Game manager for GSE servers. Rules are in docs/server-lifecycle.md.
# State lives in one file per server: <state_dir>/status-<id>.
# Process and port checks are injected, so the rules can be tested without a real server.
use strict;
use warnings;
use File::Spec;
use Fcntl qw(:flock);

our $VERSION = '1.0';

# What the panel shows for each internal state. Every state this module can set must
# have an entry here; a state missing from this table would silently show as OFFLINE,
# which is how a CRASHED home once went invisible to the panel.
our %PANEL_STATUS_FOR = (
	RUNNING  => 'RUNNING',
	STARTING => 'STARTING',
	# HUNG is only written for an instant: the same check kills the game and restarts it.
	# The panel has no HUNG screen, so it sees a restart in progress.
	HUNG     => 'STARTING',
	STOPPED  => 'OFFLINE',
	STOPPING => 'STOPPING',
	CRASHED  => 'CRASHED',
	FAILED   => 'FAILED',
	UNKNOWN  => 'UNKNOWN',
);

sub panel_status_for {
	my ($state) = @_;
	return $PANEL_STATUS_FOR{$state // ''} // 'OFFLINE';
}

sub new {
	my ($class, %args) = @_;
	my $self = {
		state_dir       => $args{state_dir} // die("state_dir required"),
		dir_for         => $args{dir_for},   # id -> game folder; state lives there as 'status'
		now             => $args{now}             // sub { time() },
		pid_alive       => $args{pid_alive}       // sub { 0 },
		pid_executable_matches => $args{pid_executable_matches} // sub { 1 },
		port_listening  => $args{port_listening}  // sub { 0 },
		port_owner_pids => $args{port_owner_pids} // sub { () },
		# A live process matching the expected executable name whose path is inside a
		# given directory (the home's gamefiles folder, or a bot's working directory).
		# Default is permissive-empty so command/state tests do not depend on it.
		find_pid_in_dir => $args{find_pid_in_dir} // sub { 0 },
		# Every live copy of this game's executable in its folder (arrayref, or undef if unknown).
		list_dir_pids   => $args{list_dir_pids},
		# Every live process, for the folder sweep: ($fresh) -> arrayref of { ProcessId, ParentProcessId,
		# Name, ExecutablePath, CommandLine, Cwd }, or undef when the list could not be read (unknown, never
		# "none"). $fresh asks for a new read instead of the shared recent one. Without it nothing is swept.
		process_list    => $args{process_list},
		# PIDs the sweep must never kill: the agent and its parent. Their ancestors are protected too.
		protected_pids  => $args{protected_pids}  // sub { () },
		# Executable path of a live PID, or undef if unknown. Used to tell a process from
		# this server's folder apart from a game that belongs to another server.
		pid_path        => $args{pid_path}        // sub { undef },
		# Child and grandchild PIDs of a process (the launcher), to find the real game.
		child_pids      => $args{child_pids}      // sub { () },
		# Diagnostics logged when a start hangs. Dialog text is empty when not available.
		log_tail        => $args{log_tail},
		dialog_text     => $args{dialog_text}     // sub { '' },
		# Pause between port checks, in seconds. Tests replace it with a no-op.
		sleep           => $args{sleep}           // sub { select(undef, undef, undef, $_[0]); },
		port_free_wait  => $args{port_free_wait}  // 30,
		kill_pid        => $args{kill_pid}        // sub { 1 },
		# Every live process whose executable or command line is inside a home folder:
		# ($dir, $fresh) -> arrayref of { pid, name, path, cmd }, or undef when the process list
		# could not be read (unknown, never "nothing running"). Not given = no folder sweep.
		home_procs      => $args{home_procs},
		# Windows PIDs that must never be killed (the agent and its ancestors).
		protected_pids  => $args{protected_pids}  // sub { () },
		# Seconds to wait for a killed PID to disappear, and extra kill attempts after the first.
		kill_wait       => $args{kill_wait}       // 2,
		kill_retries    => $args{kill_retries}    // 1,
		launch          => $args{launch}          // sub { undef },
		foreground      => $args{foreground}      // sub { 0 },
		# Optional: called with the state hash before a start; returns a reason text to refuse the start, or undef.
		pre_start_check => $args{pre_start_check},
		# Platform wiring supplies the real check; the portable manager default is
		# permissive so command/state tests do not depend on the host filesystem.
		executable_exists => $args{executable_exists} // sub { 1 },
		log             => $args{log}             // sub { },
		# Sends one agent event to the panel: ($event_type, $severity, \%fields). The agents pass their
		# queue_agent_event. Called for every state change the panel should hear about (see state_change_event).
		report_event    => $args{report_event}    // sub { },
		killed          => [],   # PIDs killed since the last launch, written to the launch log line
		# Seconds a launched game may stay STARTING before it counts as hung (5 minutes).
		# A server's own start_timeout value in its state file overrides this.
		startup_timeout => $args{startup_timeout} // 300,
		# Start attempts per Start: the first try plus one restart.
		max_attempts    => $args{max_attempts}    // 2,
		restart_limit   => $args{restart_limit}   // 3,
		# Failed checks in a row before a RUNNING game counts as crashed (3 checks, so a blip is not a crash).
		miss_limit      => $args{miss_limit}      // 3,
		restart_window  => $args{restart_window}  // 1800,
		# Folder of the agent install. The start and stop scripts written into each server folder point here.
		agent_dir       => $args{agent_dir}       // 'C:\\GSE\\Agent',
		# Platform settings. The defaults are Windows; the Linux agent passes its own.
		# script_ext: serverStart, startserver and stopserver files in each server folder.
		# write_script / write_admin_script: write those files ($self, $h, $dir[, $action]); undef = batch files.
		# launcher_image: the process that runs serverStart (its tree is the game). shell_images: launcher
		# helpers that are never the game. fold_case: compare folder paths without case (Windows).
		script_ext      => $args{script_ext}      // '.bat',
		write_script    => $args{write_script},
		write_admin_script => $args{write_admin_script},
		launcher_image  => $args{launcher_image}  // 'cmd.exe',
		shell_images    => $args{shell_images}    // ['cmd.exe', 'conhost.exe'],
		fold_case       => $args{fold_case}       // 1,
		# Seconds Start, Stop and Set desired wait for another process that is working on the same server.
		lock_wait       => $args{lock_wait}       // 60,
		locked          => {},   # server ids this process already holds the lock for (see _with_lock)
	};
	return bless $self, $class;
}

# The home folder for a server, as the platform path that the folder helpers use.
sub home_dir {
	my ($self, $id) = @_;
	return $self->{dir_for} ? $self->{dir_for}->($id) : undef;
}

# State file: <game folder>\status when dir_for is given (per-server), else <state_dir>\status-<id>.
sub _path {
	my ($self, $id) = @_;
	# A bot lives in its game server folder; its state is bot-status there.
	if ($self->{dir_for} && $id =~ /^(\d+)-bot$/) { return File::Spec->catfile($self->{dir_for}->($1), 'bot-status'); }
	return File::Spec->catfile($self->{dir_for}->($id), 'status') if $self->{dir_for};
	return File::Spec->catfile($self->{state_dir}, "status-$id");
}

# Read the state file. Line 1: "<epoch>,<STATE>" (the panel reads this). Other lines: key=value.
sub read_state {
	my ($self, $id) = @_;
	my %h = (id => $id, state => 'STOPPED', ts => 0, pid => 0, port => 0, crashes => '', attempts => 0, launched_at => 0, start_timeout => 0, launcher => 0, miss => 0, reason => '', command => '', workdir => '', desired => 'RUNNING', process_running => 0, port_listening => 0, session_running => 0, query_port_listening => 0, updated_at => 0, stuck_pids => '', stuck_reason => '');
	my $f = $self->_path($id);
	return \%h unless -e $f;
	open(my $fh, '<', $f) or return \%h;
	my $first = <$fh>;
	if (defined $first && $first =~ /^(\d+),(\w+)/) { $h{ts} = $1; $h{state} = $2; }
	while (my $line = <$fh>) {
		# Strip the line ending. Status files written on Windows may end lines with CRLF;
		# plain chomp would leave the \r on the value ("STOPPED\r") and the check would fail.
		$line =~ s/[\r\n]+\z//;
		if ($line =~ /^(\w+)=(.*)$/) { $h{$1} = $2; }
	}
	close $fh;
	return \%h;
}

# Atomic write: temp file, then rename, so a crash mid-write never leaves a broken file.
sub write_state {
	my ($self, $h) = @_;
	my $f = $self->_path($h->{id});
	my $tmp = "$f.tmp";
	open(my $fh, '>', $tmp) or die("cannot write $tmp: $!");
	print $fh "$h->{ts},$h->{state}\n";
	$h->{updated_at} = $h->{ts} unless defined $h->{updated_at} && $h->{updated_at};
	for my $k (qw(status pid port crashes attempts launched_at start_timeout reason command workdir desired process_running port_listening session_running query_port_listening updated_at launcher miss stuck_pids stuck_reason)) {
		$h->{status} = $h->{state} if $k eq 'status';
		print $fh "$k=" . (defined $h->{$k} ? $h->{$k} : '') . "\n";
	}
	close $fh;
	rename($tmp, $f) or die("cannot replace $f: $!");
	return 1;
}

# Logs any time a home's desired state actually changes (not just re-asserted to the
# same value), naming the calling sub and line via caller(), and this process's pid (two
# processes can both be writing status files - see agent_core.pl's scheduler child - so
# the pid says which one), so a flip that should not have happened (e.g. a stale start
# request reasserting RUNNING) leaves a trace of exactly what wrote it, and from where.
sub _set_desired {
	my ($self, $h, $new) = @_;
	my $old = $h->{desired} // '';
	if ($old ne $new) {
		my @site   = caller(0);
		my @caller = caller(1);
		my $where = ($caller[3] // 'main') . ':' . ($site[2] // 0);
		$self->{log}->("$h->{id}: desired changed from $old to $new (by $where) pid=$$");
	}
	$h->{desired} = $new;
	return $h;
}

sub _set {
	my ($self, $h, $state, %extra) = @_;
	my $old = $h->{state} // '';
	$h->{state} = $state;
	$h->{ts} = $self->{now}->();
	$h->{$_} = $extra{$_} for keys %extra;
	# Stuck processes are only reported on a FAILED home (see _publish_stuck) or by a failed stop.
	if ($state ne 'FAILED') {
		$h->{stuck_pids}   = '' unless exists $extra{stuck_pids};
		$h->{stuck_reason} = '' unless exists $extra{stuck_reason};
	}
	$self->write_state($h);
	# Log only real changes, as "Server ID 49 RUNNING" (bots: "Bot for server ID 49 RUNNING").
	if ($old ne $state) {
		my $reason = $extra{reason} // '';
		my $line = ($h->{id} =~ /^(\d+)-bot$/) ? "Bot for server ID $1 $state" : "Server ID $h->{id} $state";
		$line .= ": $reason" if $reason ne '';
		$self->{log}->($line);
		$self->_report_state_change($h, $old, $state);
	}
	return $h;
}

# Tells the panel about a state change (crash, start confirmed, automatic restart...). A failure to
# report is logged and never stops the game manager: the state file is already written.
sub _report_state_change {
	my ($self, $h, $old, $new) = @_;
	my $event = state_change_event($old, $new, $h);
	return unless $event;
	my $fields = {
		home_id        => $h->{id},
		state          => $new,
		previous_state => $old,
		status         => panel_status_for($new),
		reason         => $h->{reason} // '',
		pid            => $h->{pid} // '',
		game_port      => $h->{port} // '',
		message        => $event->{message},
	};
	my $ok = eval { $self->{report_event}->($event->{type}, $event->{severity}, $fields); 1 };
	$self->{log}->("$h->{id}: could not report $event->{type}: $@") unless $ok;
}

# The agent event for one change of a game server's state, or undef when the panel does not need it.
# Bots ("49-bot") report nothing. The crash times stay in the state file until a fresh Start clears them,
# so a start that follows a crash is an automatic restart.
# There is no server_port_restored: a port that stays closed for three checks counts as a crash, and its
# return is reported as automatic_restart_succeeded.
sub state_change_event {
	my ($old, $new, $h) = @_;
	return undef unless ($h->{id} // '') =~ /^\d+$/;
	my $after_crash = ($h->{crashes} // '') ne '' ? 1 : 0;
	my $reason = $h->{reason} // '';
	if ($new eq 'CRASHED') {
		return { type => 'server_crash_detected', severity => 'error', message => "The game server stopped unexpectedly: $reason." };
	}
	if ($new eq 'HUNG') {
		return { type => 'server_unresponsive', severity => 'warning', message => "The game server hung while starting ($reason). It is started again." };
	}
	if ($new eq 'STARTING' && $old eq 'CRASHED') {
		return { type => 'automatic_restart_started', severity => 'warning', message => 'The game server is restarted after a crash.' };
	}
	if ($new eq 'RUNNING' && $old eq 'STARTING' && $after_crash) {
		return { type => 'automatic_restart_succeeded', severity => 'info', message => 'The game server runs again after a crash.' };
	}
	if ($new eq 'RUNNING') {
		return { type => 'server_start_confirmed', severity => 'info', message => 'The game server is running and its port answers.' };
	}
	if ($new eq 'FAILED' && $after_crash && ($old eq 'CRASHED' || $old eq 'STARTING')) {
		return { type => 'automatic_restart_failed', severity => 'error', message => "The game server could not be restarted after a crash: $reason." };
	}
	if ($new eq 'FAILED') {
		return { type => 'server_start_failed', severity => 'error', message => "The game server could not be started: $reason." };
	}
	if ($new eq 'STOPPING') {
		return { type => 'server_stop_failed', severity => 'error', message => "The game server did not stop: $reason." };
	}
	if ($new eq 'STOPPED' && $old ne 'OFFLINE' && $old ne 'UNKNOWN') {
		return { type => 'server_stop_confirmed', severity => 'info', message => 'The game server is stopped and its port is free.' };
	}
	return undef;
}

# ---- Folders: which processes belong to this server, which to another one ----

# Forward-slash form of a path, lower-case when $fold (Windows), so paths compare the same way.
sub _norm_path {
	my ($path, $fold) = @_;
	return '' unless defined $path;
	$path =~ s{\\}{/}g;
	$path =~ s{/+$}{};
	return ($fold // 1) ? lc($path) : $path;
}

sub _path_inside {
	my ($path, $dir, $fold) = @_;
	$path = _norm_path($path, $fold);
	$dir  = _norm_path($dir, $fold);
	return 0 if $path eq '' || $dir eq '';
	return substr($path, 0, length($dir) + 1) eq "$dir/" ? 1 : 0;
}

# This server's folder. Bot ids ("49-bot") use the folder of server 49.
sub _server_dir {
	my ($self, $h) = @_;
	return undef unless $self->{dir_for};
	my ($game_id) = ($h->{id} // '') =~ /^(\d+)/;
	return undef unless defined $game_id;
	return $self->{dir_for}->($game_id);
}

# True if this PID runs from the folder of a different server. Such a process is another
# customer's game: it is never killed, even if it holds our port.
sub _belongs_to_other_server {
	my ($self, $h, $pid) = @_;
	my $dir = $self->_server_dir($h);
	return 0 unless defined $dir;
	(my $all_servers = $dir) =~ s{[\\/][^\\/]+$}{};
	my $path = $self->{pid_path}->($pid);
	return 0 unless _path_inside($path, $all_servers, $self->{fold_case});
	return _path_inside($path, $dir, $self->{fold_case}) ? 0 : 1;
}

# Short name of a PID's executable, for log and error text.
sub _pid_exe_name {
	my ($self, $pid) = @_;
	my $path = $self->{pid_path}->($pid);
	return 'unknown' unless defined $path && length $path;
	$path =~ s{.*[\\/]}{};
	return $path;
}

# PIDs listening on this server's configured port.
sub _port_holders {
	my ($self, $h) = @_;
	return () unless $h->{port};
	return grep { defined $_ && /^\d+$/ } $self->{port_owner_pids}->($h->{port});
}

# Is this live PID the game of this server (and not a reused PID number)?
# Returns 1, 0, or undef when the process check could not run.
sub _pid_is_ours {
	my ($self, $h, $pid) = @_;
	return 1 if grep { $_ == $pid } $self->_port_holders($h);
	return 1 if _path_inside($self->{pid_path}->($pid), $self->_server_dir($h), $self->{fold_case});
	return $self->{pid_executable_matches}->($pid, $self->_executable_path($h));
}

# ---- Killing ----

# Waits up to kill_wait seconds for a PID to disappear. Returns 1 when it is gone.
sub _wait_gone {
	my ($self, $pid) = @_;
	my $polls = int($self->{kill_wait} * 2);
	for my $i (0 .. $polls) {
		return 1 unless $self->{pid_alive}->($pid);
		$self->{sleep}->(0.5) if $i < $polls;
	}
	return 0;
}

# Kills one PID (and its tree) and checks that it is really gone, trying again when it is not.
# Returns 1 only when the process is gone. The caller logs "killed" or "FAILED to kill".
sub _kill_verified {
	my ($self, $pid) = @_;
	for my $try (1 .. 1 + $self->{kill_retries}) {
		$self->{kill_pid}->($pid);
		return 1 if $self->_wait_gone($pid);
	}
	return 0;
}

# Every live process from this server's folder (executable or command line inside it), minus the
# agent and its ancestors and anything another server owns. Returns an arrayref, or undef when
# the process list could not be read (unknown). No sweep wired (unit tests) means none.
sub _home_procs {
	my ($self, $h, $fresh) = @_;
	return [] unless $self->{home_procs};
	my $dir = $self->_server_dir($h);
	return [] unless defined $dir && length $dir;
	my $rows = $self->{home_procs}->($dir, $fresh);
	return undef unless ref($rows) eq 'ARRAY';
	my %protect = map { $_ => 1 } $self->{protected_pids}->();
	return [ grep { !$protect{$_->{pid}} } @$rows ];
}

# Kill everything that belongs to this server: the launcher tree, the saved game PID tree,
# whatever holds the game port, and then EVERY live process from the server's folder (any
# executable or command line inside it: the game, cmd.exe running serverStart.bat, bots), however
# the status file looks. The sweep repeats until the folder is clear. A process from another
# server's folder is never killed. "killed" is logged only once the process is really gone.
# Returns { failed => [pids that would not die], remaining => [pids still alive in the folder],
# unknown => 1 when the process list could not be read }.
sub _kill_all {
	my ($self, $h) = @_;
	my (%done, @failed);
	my $kill = sub {
		my ($pid, $what) = @_;
		return if $done{$pid}++;
		if ($self->_kill_verified($pid)) {
			push @{ $self->{killed} }, "$what $pid";
			$self->{log}->("$h->{id}: killed $what pid $pid");
		} else {
			push @failed, $pid;
			$self->{log}->("$h->{id}: FAILED to kill $what pid $pid (still alive)");
		}
	};
	# The launcher (cmd.exe running the batch file): killing its tree also ends the game it started.
	if ($h->{launcher} && $self->{pid_alive}->($h->{launcher}) && $self->{pid_executable_matches}->($h->{launcher}, $self->{launcher_image})) {
		$kill->($h->{launcher}, 'launcher');
	}
	if ($h->{pid} && $self->{pid_alive}->($h->{pid}) && !$self->_belongs_to_other_server($h, $h->{pid})) {
		$kill->($h->{pid}, 'game');
	}
	for my $owner ($self->_port_holders($h)) {
		next if $self->_belongs_to_other_server($h, $owner);
		$kill->($owner, "port $h->{port} owner");
	}
	my $copies = $self->{list_dir_pids} ? $self->{list_dir_pids}->($self->_executable_path($h), $h->{workdir}) : undef;
	$kill->($_, 'game executable from server folder') for ($copies ? @$copies : ());
	# The folder sweep: three kill passes (a killed launcher can leave a child behind), then a look.
	my ($remaining, $unknown) = ([], 0);
	for my $round (1 .. 4) {
		my $procs = $self->_home_procs($h, 1);
		if (!defined $procs) { $unknown = 1; last; }
		$remaining = $procs;
		last unless @$procs;
		my @todo = grep { !$done{$_->{pid}} } @$procs;
		last if !@todo || $round == 4;
		$kill->($_->{pid}, 'process from server folder (' . ($_->{name} // 'unknown') . ')') for @todo;
	}
	my %rem = map { $_->{pid} => 1 } @$remaining;
	return { failed => [ grep { !$rem{$_} } @failed ], remaining => [ map { $_->{pid} } @$remaining ],
		remaining_rows => $remaining, unknown => $unknown };
}

# Plain-text reason for a kill result that left something behind, or '' when all is clear.
sub _kill_problems {
	my ($self, $k) = @_;
	my @parts;
	my %seen;
	my @pids = grep { !$seen{$_}++ } (@{ $k->{remaining} }, @{ $k->{failed} });
	for my $pid (@pids) { push @parts, "FAILED to kill pid $pid"; }
	push @parts, 'process list unreadable, cannot confirm the server folder is clear' if $k->{unknown};
	return join('; ', @parts);
}

# Poll until nothing listens on the port, up to port_free_wait seconds. Returns 1 if free.
sub _wait_port_free {
	my ($self, $h) = @_;
	return 1 unless $h->{port};
	for my $second (0 .. $self->{port_free_wait}) {
		return 1 unless $self->_port_holders($h);
		$self->{sleep}->(1) if $second < $self->{port_free_wait};
	}
	return 0;
}

# Make the configured port free before a launch. Returns undef when it is free, or the
# failure reason. A listener from another server's folder is left alone and fails the start.
sub _free_port {
	my ($self, $h) = @_;
	return undef unless $h->{port};
	my $k = $self->_kill_all($h);
	my $problems = $self->_kill_problems($k);
	# Old processes of this folder that would not die: do not launch on top of them.
	return "old server processes still alive: $problems" if @{ $k->{remaining} } || @{ $k->{failed} };
	return undef if $self->_wait_port_free($h);
	my ($holder) = $self->_port_holders($h);
	return 'port in use by ' . $self->_pid_exe_name($holder) . " $holder, could not free";
}

# Crash times kept as a comma-separated list of epoch seconds.
sub _crash_times { my ($h) = @_; return grep { /^\d+$/ } split(/,/, $h->{crashes} // ''); }

sub _recent_crashes {
	my ($self, $h) = @_;
	my $cutoff = $self->{now}->() - $self->{restart_window};
	return grep { $_ >= $cutoff } _crash_times($h);
}

# Reset the crash counter (and so any restart-limit-reached state) for one status id,
# if that status file exists. A fresh Start request, whether from the panel or from the
# agent's own startup, must not stay blocked by crash history from before the request.
sub _reset_restart_counter {
	my ($self, $id) = @_;
	return unless -e $self->_path($id);
	my $h = $self->read_state($id);
	return if ($h->{crashes} // '') eq '';
	$h->{crashes} = '';
	$self->write_state($h);
}

# A port the panel can really have configured: a whole number above 0.
sub _port_configured { my ($port) = @_; return (defined $port && $port =~ /^\d+$/ && $port > 0) ? 1 : 0; }

# ---- One worker per server ----

# The panel request (Start, Stop) and the 30 second check run in different processes. Each one
# takes this server's lock file before it changes anything, so they never act on one server at
# the same time. (Two launches at once is how a healthy game was once judged FAILED.)
# $wait is how many seconds to wait for the lock; 0 means do not wait. Returns undef when the
# lock could not be had. The OS frees the lock when the process ends, so it can never stay stuck.
sub _with_lock {
	my ($self, $id, $wait, $work) = @_;
	# One lock per game: the bot (52-bot) shares the lock of its game (52).
	my ($game_id) = $id =~ /^(\d+)/;
	my $key = $game_id // $id;
	return $work->() if $self->{locked}{$key};   # already ours: tick calls start and stop
	my $dir = ($self->{dir_for} && defined $game_id) ? $self->{dir_for}->($game_id) : undef;
	# No server folder to keep a lock file in (unit tests): nothing to lock on.
	return $work->() unless defined $dir && -d $dir;
	open(my $fh, '>>', File::Spec->catfile($dir, 'status.lock')) or return $work->();
	my $got = flock($fh, LOCK_EX | LOCK_NB);
	for (1 .. $wait) {
		last if $got;
		$self->{sleep}->(1);
		$got = flock($fh, LOCK_EX | LOCK_NB);
	}
	return undef unless $got;
	local $self->{locked}{$key} = 1;
	return $work->();   # the lock is released when $fh goes out of scope
}

# Panel Start. Refuses if the server is already up or has no configured port.
sub start {
	my ($self, $id, %opt) = @_;
	# Logged every time start() is called, regardless of outcome, with the full caller
	# chain (caller(0), caller(1), caller(2): sub name and line for each) and this
	# process's pid. start() always forces desired=RUNNING (see _set_desired below), so
	# any unexpected caller flips a home's desired state; this is what lets a log answer
	# "which code path called GameManager::start, and from where" instead of only seeing
	# the desired-change line below name start() itself as the writer.
	{
		my @chain;
		for my $depth (0 .. 2) {
			my @c = caller($depth);
			last unless @c;
			push @chain, ($c[3] // 'main') . ':' . ($c[2] // 0);
		}
		$self->{log}->("$id: GameManager::start called (pid $$) caller chain: " . join(' <- ', @chain));
	}
	my $result = $self->_with_lock($id, $self->{lock_wait}, sub { $self->_start($id, %opt) });
	return $result // { ok => 0, reason => 'busy: another request is working on this server' };
}

# The Start work. Always called with the server's lock held (see start).
sub _start {
	my ($self, $id, %opt) = @_;
	my $h = $self->read_state($id);
	$h->{command} = $opt{command} // $h->{command};
	$h->{workdir} = $opt{workdir} // $h->{workdir};
	# The panel always sends the configured port. A start without one is stored as port 0,
	# so later checks cannot launch with an old port the panel no longer has.
	$h->{port} = exists $opt{port} ? ($opt{port} // 0) : $h->{port};
	$self->_set_desired($h, 'RUNNING');
	if (!_port_configured($h->{port})) {
		$h->{port} = 0 unless defined $h->{port} && $h->{port} =~ /^\d+$/;
		$self->_set($h, 'FAILED', pid => 0, desired => 'RUNNING', reason => 'port not configured');
		return { ok => 0, reason => 'port not configured' };
	}
	# A Start command is a fresh request: crash history and the attempt counter
	# (and any FAILED state built on them) from before this command must not block it.
	$h->{crashes} = '';
	$h->{attempts} = 0;
	$self->_reset_restart_counter("$id-bot");
	# An agent restart adopts a game it still has a live PID for. A game found only by
	# its port is not adopted: the port owner rule kills it and launches clean.
	if ($h->{pid} && $self->{pid_alive}->($h->{pid}) && $self->_pid_is_ours($h, $h->{pid})) {
		my $pid = $h->{pid};
		my $port_ok = $self->{port_listening}->($h->{port}) ? 1 : 0;
		$self->_set($h, $port_ok ? 'RUNNING' : 'STARTING', pid => $pid, desired => 'RUNNING',
			process_running => 1, port_listening => $port_ok, reason => 'reattached to existing game');
		return { ok => 0, attached => 1, pid => $pid, reason => 'already running' } if $port_ok;
		return { ok => 1, attached => 1, pid => $pid };
	}
	if (!$self->_executable_present($h)) {
		# Name the expected path and the stored command so the cause can be seen.
		my $reason = 'executable missing: ' . $self->_executable_path($h) . ' (command: ' . ($h->{command} // '') . ')';
		$self->_set($h, 'FAILED', pid => 0, desired => 'RUNNING', reason => $reason);
		return { ok => 0, reason => $reason };
	}
	# The host can refuse the start before anything is launched (Windows: a deny entry on the game file).
	my $blocked = $self->{pre_start_check} ? $self->{pre_start_check}->($h) : undef;
	if (defined $blocked && length $blocked) {
		$self->_set($h, 'FAILED', pid => 0, desired => 'RUNNING', reason => $blocked);
		return { ok => 0, reason => $blocked };
	}
	# launched_at is stamped now, so the check never measures this start against an old launch time.
	$self->_set($h, 'STARTING', pid => 0, launcher => 0, attempts => 0, launched_at => $self->{now}->(), crashes => $h->{crashes}, command => $h->{command}, workdir => $h->{workdir}, port => $h->{port});
	return $self->_run_attempts($h);
}

# serverStart.bat in the game folder: starts the game by hand, or as the restart script.
sub _script_path {
	my ($self, $h) = @_;
	return undef unless $self->{dir_for};
	return File::Spec->catfile($self->{dir_for}->($h->{id}), "serverStart$self->{script_ext}");
}

# serverStart.bat in the game folder: cd to the run folder, load gse_prestart.cmd (environment, the
# launch profile's wrapper and the game config's pre-start commands, written at Start), then run the
# game command. No "start": the game stays a child of this cmd.exe, so the launched tree can be
# stopped as one.
sub _write_script {
	my ($self, $h) = @_;
	my $wd = $h->{workdir} // '';
	my $dir = $self->{dir_for} ? $self->{dir_for}->($h->{id}) : $wd;
	return 0 unless defined $dir && -d $dir;
	return $self->{write_script}->($self, $h, $dir) if $self->{write_script};
	open(my $fh, '>', File::Spec->catfile($dir, 'serverStart.bat')) or return 0;
	print $fh "\@echo off\r\necho %date% %time% start > \"%~dp0last-start.txt\"\r\nset GSE_LAUNCH_PREFIX=\r\ncd /d \"$wd\"\r\n"
		. "if exist \"%~dp0gse_prestart.cmd\" call \"%~dp0gse_prestart.cmd\"\r\ncd /d \"$wd\"\r\n"
		. "%GSE_LAUNCH_PREFIX% $h->{command}\r\necho %date% %time% exit %errorlevel% >> \"%~dp0last-start.txt\"\r\n";
	close $fh;
	return 1;
}


# startserver.bat and stopserver.bat in the game folder, for an admin working on the host.
# They only record what is wanted (RUNNING or STOPPED). The agent's check then launches or stops
# the game, keeps the status file and the bot right, and restarts the game if it dies. Closing or
# killing the game by hand does not stop it: while RUNNING is wanted, the agent starts it again.
sub _has_admin_scripts {
	my ($self, $h) = @_;
	my ($id) = ($h->{id} // '') =~ /^(\d+)/;
	my $dir = ($self->{dir_for} && defined $id) ? $self->{dir_for}->($id) : undef;
	return 1 unless defined $dir && -d $dir;
	my $ext = $self->{script_ext};
	return (-e File::Spec->catfile($dir, "startserver$ext") && -e File::Spec->catfile($dir, "stopserver$ext")) ? 1 : 0;
}

sub _write_admin_scripts {
	my ($self, $h) = @_;
	my ($id) = ($h->{id} // '') =~ /^(\d+)/;
	my $dir = ($self->{dir_for} && defined $id) ? $self->{dir_for}->($id) : undef;
	return 0 unless defined $dir && -d $dir;
	if ($self->{write_admin_script}) {
		for my $action (qw(start stop)) { $self->{write_admin_script}->($self, $id, $dir, $action) or return 0; }
		return 1;
	}
	my $ctl = "\"$self->{agent_dir}\\bin\\perl.exe\" \"$self->{agent_dir}\\AgentScripts\\gse_ctl.pl\"";
	for my $action (qw(start stop)) {
		open(my $fh, '>', File::Spec->catfile($dir, "${action}server.bat")) or return 0;
		print $fh "\@echo off\r\nrem $action game server $id, like the panel button. The agent does the work within 30 seconds.\r\n$ctl $action $id\r\n";
		close $fh;
	}
	return 1;
}

# One launch: free the port, write serverStart.bat, start it. Returns undef on success
# or the reason it failed. The state becomes STARTING with the launch time.
sub _launch {
	my ($self, $h) = @_;
	my $err = $self->_free_port($h);
	return $err if defined $err;
	$self->_write_script($h);
	$self->_write_admin_scripts($h);
	my $script = $self->_script_path($h);
	my $exe = $self->_executable_path($h);
	$self->{log}->("$h->{id}: launching command=[" . ($h->{command} // '') . "] exe=[$exe] workdir=[" . ($h->{workdir} // '')
		. "] expected port=$h->{port} killed=[" . join(', ', @{ $self->{killed} }) . "]");
	$self->{killed} = [];
	# launch() may be called in list context to get a reason naming which step failed
	# (building the command, running wmic, or wmic's own create call); injected test
	# doubles that return a plain scalar still work, since a single-scalar return in
	# list context just leaves $reason undef.
	my ($pid, $reason) = $self->{launch}->($h->{command}, $h->{workdir},
		{ foreground => $self->{foreground}->($h) ? 1 : 0, script => $script });
	return ((defined $reason && length $reason) ? $reason : 'launch failed') unless $pid;
	# $pid is the launched cmd.exe. The game's own PID is found while STARTING (the port
	# owner, a process from this folder, or a child of the launcher). The launcher is kept
	# separately so stop can take the whole tree down.
	$self->_set($h, 'STARTING', pid => 0, launcher => $pid, launched_at => $self->{now}->(), reason => '');
	return undef;
}

# Launch, and if that fails, kill everything and try again until the attempts run out.
# Returns { ok => 1 } once launched, or { ok => 0 } when the state is FAILED.
sub _run_attempts {
	my ($self, $h) = @_;
	while (1) {
		my $err = $self->_launch($h);
		return { ok => 1, pid => $h->{launcher} } unless defined $err;
		my $failed = $self->_attempt_failed($h, $err);
		return $failed if $failed;
	}
}

# One start attempt failed (hung, died while starting, port not freed, launch error).
# Kill everything and count it. Returns the FAILED result when no attempts are left,
# or undef when the caller should try again.
sub _attempt_failed {
	my ($self, $h, $why) = @_;
	$self->{log}->("$h->{id}: start attempt failed: $why");
	$self->_kill_all($h);
	my $attempts = ($h->{attempts} || 0) + 1;
	if ($attempts >= $self->{max_attempts}) {
		# A launcher that ended with an exit code names it ("FAILED: launcher exit code 5 (access denied)").
		my $reason = $why =~ /^launcher exit code/ ? "FAILED: $why" : 'Failed to Start: max restarts reached';
		$self->_set($h, 'FAILED', pid => 0, launcher => 0, attempts => $attempts, reason => $reason);
		return { ok => 0, reason => $reason };
	}
	$self->_set($h, 'STARTING', pid => 0, launcher => 0, attempts => $attempts, reason => "restarting after: $why");
	return undef;
}

# A start attempt failed while the scheduler was watching it: count it and restart.
sub _start_failed {
	my ($self, $h, $why) = @_;
	return $self->read_state($h->{id})->{state} if $self->_attempt_failed($h, $why);
	$self->_run_attempts($h);
	return $self->read_state($h->{id})->{state};
}


# Panel Stop. Writes desired STOPPED, kills the launcher tree, the game tree and the port
# owner, then confirms the port is free before reporting STOPPED.
sub stop {
	my ($self, $id) = @_;
	my $result = $self->_with_lock($id, $self->{lock_wait}, sub { $self->_stop($id) });
	return $result // { ok => 0, port_open => 1, reason => 'busy: another request is working on this server' };
}

# The Stop work. Always called with the server's lock held (see stop).
# Stop does not depend on the recorded state: FAILED, CRASHED, UNKNOWN, pid=0, launcher=0 or a
# missing or broken status file all end the same way, because every process whose executable or
# command line is inside the server's folder is killed. desired STOPPED is written first so the
# check never starts the game again. ok is true only when nothing from the folder is left, the
# process list could be read, and the port is free.
sub _stop {
	my ($self, $id) = @_;
	my $h = eval { $self->read_state($id) } // { id => $id, state => 'UNKNOWN', ts => 0, pid => 0, launcher => 0, port => 0 };
	$self->_set_desired($h, 'STOPPED');
	eval { $self->write_state($h); 1 } or $self->{log}->("$id: could not write desired STOPPED before the stop: $@");
	my $k = $self->_kill_all($h);
	my $port_open = $self->_wait_port_free($h) ? 0 : 1;
	my $problems = $self->_kill_problems($k);
	my $clear = ($problems eq '') ? 1 : 0;
	# Keep the PID only if that process is still alive, so the status file never holds a stale PID.
	my $alive = ($h->{pid} && $self->{pid_alive}->($h->{pid})) ? $h->{pid} : 0;
	my @left = @{ $k->{remaining} };
	# The live process and port fields are set from what is true now, not left from the last
	# healthy check, so the panel can verify the stop.
	if ($port_open || !$clear) {
		my $reason = join('; ', grep { length } ($problems, $port_open ? "stop requested, port $h->{port} still in use" : ''));
		$reason = "stop requested: $reason" unless $reason =~ /^stop requested/;
		$self->_set($h, 'STOPPING', pid => $alive, process_running => (($alive || @left) ? 1 : 0), port_listening => ($port_open ? 1 : 0),
			stuck_pids => join(',', @left), stuck_reason => (@left ? $problems : ''), reason => $reason);
		return { ok => 0, port_open => $port_open, remaining => [@left], failed => $k->{failed}, unknown => $k->{unknown}, reason => $reason };
	}
	$self->_set($h, 'STOPPED', pid => 0, launcher => 0, process_running => 0, port_listening => 0,
		stuck_pids => '', stuck_reason => '', reason => 'stop requested');
	return { ok => 1, port_open => 0, remaining => [], failed => [], unknown => 0 };
}

# Panel Force Stop: the same hard stop as Stop, and the bot is stopped at once instead of on the next check.
sub force_stop {
	my ($self, $id) = @_;
	my $result = $self->_with_lock($id, $self->{lock_wait}, sub {
		my $stopped = $self->_stop($id);
		$self->_stop_bot($id);
		return $stopped;
	});
	return $result // { ok => 0, port_open => 1, reason => 'busy: another request is working on this server' };
}

# Kills this server's bot and records it STOPPED. Only a live PID that really is the bot is killed
# (the same check the bot monitor uses), never a reused PID number.
sub _stop_bot {
	my ($self, $id) = @_;
	my $bot = $self->read_state("$id-bot");
	my $pid = $self->_find_live_pid($bot);
	$self->_kill_verified($pid) if $pid;
	$self->_set($bot, 'STOPPED', pid => 0, reason => 'force stop') if $pid || $bot->{state} ne 'STOPPED';
	return 1;
}

# Called once, for every home, on the first scheduler tick after the agent process
# starts. desired RUNNING must be tried again even if the previous agent run left the
# home FAILED with "restart limit reached": that reason describes crashes from the old
# run, not a verdict on whether the home can run now. Reuses start()'s own crash-counter
# reset, so this follows exactly the same fresh-start rule as a panel Start command.
sub agent_start_recover {
	my ($self, $id) = @_;
	my $h = $self->read_state($id);
	return $h->{state} if ($h->{desired} // 'RUNNING') eq 'STOPPED';
	my ($live_pid, $probe_ok) = $self->_probe_pid($h);
	return $h->{state} unless $probe_ok;
	my $pid_ok = $live_pid ? 1 : 0;
	my $port_ok = $self->{port_listening}->($h->{port}) ? 1 : 0;
	if ($pid_ok && $port_ok) {
		# Really running already, whatever the file says (FAILED, STOPPED...): take it over.
		# Never start it again: that frees the port and kills the live game.
		# A crash-limited bot still gets a fresh start.
		$self->_reset_restart_counter("$id-bot");
		if ($h->{state} ne 'RUNNING' || $live_pid != ($h->{pid} // 0)) {
			my $done = $self->_with_lock($id, $self->{lock_wait}, sub {
				$self->_set($self->read_state($id), 'RUNNING', pid => $live_pid, crashes => '', attempts => 0, miss => 0, process_running => 1, port_listening => 1, reason => 'adopted the running game');
				1;
			});
			return $self->read_state($id)->{state} unless $done;
		}
		return 'RUNNING';
	}
	my $result = $self->start($id, command => $h->{command}, workdir => $h->{workdir}, port => $h->{port});
	if ($result->{ok}) {
		my $h2 = $self->read_state($id);
		$self->_set($h2, $h2->{state}, reason => 'starting after agent start');
	}
	return $self->read_state($id)->{state};
}

sub set_desired {
	my ($self, $id, $desired) = @_;
	$desired = uc($desired // '');
	return { ok => 0, reason => 'desired must be RUNNING or STOPPED' } unless $desired eq 'RUNNING' || $desired eq 'STOPPED';
	my $done = $self->_with_lock($id, $self->{lock_wait}, sub { $self->_save_desired($id, $desired) });
	return $done // { ok => 0, reason => 'busy: another request is working on this server' };
}

# Records what is wanted. The next check does the work: it launches, adopts or stops the game.
sub _save_desired {
	my ($self, $id, $desired) = @_;
	my $h = $self->read_state($id);
	$self->_set_desired($h, $desired);
	$h->{reason} = 'desired state set to ' . $desired;
	# A new wish to run starts clean. FAILED and CRASHED would otherwise block the next check.
	if ($desired eq 'RUNNING' && $h->{state} =~ /^(FAILED|CRASHED)$/) {
		$h->{state} = 'STOPPED';
		$h->{ts} = $self->{now}->();
		$h->{crashes} = '';
		$h->{attempts} = 0;
	}
	$self->write_state($h);
	return { ok => 1, desired => $desired };
}

sub _executable_path {
	my ($self, $h) = @_;
	my $cmd = $h->{command} // '';
	return $1 if $cmd =~ /^\s*"([^"]+)"/;
	return $1 if $cmd =~ /^\s*(\S+)/;
	return '';
}

# Finds the live game PID. Returns ($pid, $known). $known is 0 when a process check itself
# failed (tasklist, netstat or wmic could not run). An unknown result must never be read
# as "not running".
# The saved game PID is used first. Only when none is saved does it search: the port owner,
# then a process of the game executable in this server's folder, then a child of the launcher.
sub _probe_pid {
	my ($self, $h) = @_;
	my $known = 1;
	if ($h->{pid} && $self->{pid_alive}->($h->{pid})) {
		my $ours = $self->_pid_is_ours($h, $h->{pid});
		return ($h->{pid}, 1) if $ours;
		# A live PID that is not our game is a reused PID number: search again.
		$known = 0 unless defined $ours;
	}
	# The saved PID is gone (or was never saved). The game may still be up under another PID, for
	# example one started by hand, so look for it by port and folder instead of calling it dead.
	for my $owner ($self->_port_holders($h)) {
		return ($owner, 1) unless $self->_belongs_to_other_server($h, $owner);
	}
	my $expected_exe = $self->_executable_path($h);
	my $found = $self->{find_pid_in_dir}->($expected_exe, $h->{workdir});
	$known = 0 unless defined $found;
	return ($found, $known) if $found && $found =~ /^\d+$/;
	return ($self->_launcher_child($h, $expected_exe), $known);
}

# A descendant of the launcher that is the game: the expected executable first, otherwise
# the first one that is not a launcher helper (shell_images). Returns 0 if there is none.
sub _launcher_child {
	my ($self, $h, $expected_exe) = @_;
	return 0 unless $h->{launcher} && $self->{pid_alive}->($h->{launcher});
	my @kids = $self->{child_pids}->($h->{launcher});
	for my $kid (@kids) {
		return $kid if $self->{pid_executable_matches}->($kid, $expected_exe);
	}
	for my $kid (@kids) {
		my $name = lc $self->_pid_exe_name($kid);
		return $kid unless $name eq 'unknown' || grep { $name eq lc $_ } @{ $self->{shell_images} };
	}
	return 0;
}


sub _find_live_pid {
	my ($self, $h) = @_;
	my ($pid) = $self->_probe_pid($h);
	return $pid;
}


sub _executable_present {
	my ($self, $h) = @_;
	my $path = $self->_executable_path($h);
	return 0 unless $path ne '';
	return $self->{executable_exists}->($path) ? 1 : 0;
}

sub _publish_observation {
	my ($self, $h, $pid_ok, $port_ok, $reason) = @_;
	$h->{process_running} = $pid_ok ? 1 : 0;
	$h->{port_listening} = $port_ok ? 1 : 0;
	$h->{session_running} = 0;
	$h->{reason} = $reason if defined $reason;
	$h->{updated_at} = $self->{now}->();
	$self->write_state($h);
}

# Scheduler tick for one game server. Call every 5 seconds.
# Exit code of the last game run, from last-start.txt in the home folder (written by serverStart.bat).
# undef while the game is still running or the file is missing.
sub _last_exit_code {
	my ($self, $id) = @_;
	return undef unless $self->{dir_for};
	open(my $fh, '<', File::Spec->catfile($self->{dir_for}->($id), 'last-start.txt')) or return undef;
	my $last;
	while (my $line = <$fh>) { $last = $line; }
	close $fh;
	return undef unless defined $last && $last =~ /exit\s+(-?\d+)/;
	return $1;
}

# "launcher exit code 5 (access denied)": the exit code of the start script with its plain meaning.
# 5 is access denied, 2 and 3 are file not found, any other code is shown as the number only.
sub launcher_exit_text {
	my ($code) = @_;
	my %meaning = (5 => ' (access denied)', 2 => ' (file not found)', 3 => ' (file not found)');
	return "launcher exit code $code" . ($meaning{$code} // '');
}

# Keeps exactly one copy of a game: any other process from this home's folder with the game's
# executable is killed, but only once the kept copy is the one holding the game's port. Copies from
# other folders are never touched, and nothing is killed if the port owner is not the kept copy.
sub _kill_duplicates {
	my ($self, $h, $good) = @_;
	return unless $self->{list_dir_pids} && $good;
	my $all = $self->{list_dir_pids}->($self->_executable_path($h), $h->{workdir});
	return unless $all && @$all;
	my %owner = map { $_ => 1 } grep { defined } $self->{port_owner_pids}->($h->{port});
	return unless $owner{$good};
	for my $pid (@$all) {
		next if $pid == $good;
		$self->{log}->("$h->{id}: duplicate copy pid $pid from this home is not holding port $h->{port}; killing it");
		$self->{kill_pid}->($pid);
	}
}

# True while the cmd.exe that launched this server's batch file is still running.
sub _launcher_alive {
	my ($self, $h) = @_;
	return 0 unless $h->{launcher};
	return $self->{pid_alive}->($h->{launcher}) ? 1 : 0;
}

# Seconds this server may stay STARTING: its own start_timeout, else the default (300).
sub _start_timeout {
	my ($self, $h) = @_;
	my $own = $h->{start_timeout} // '';
	return $own =~ /^\d+$/ && $own > 0 ? $own : $self->{startup_timeout};
}

# Scheduler check for a server that is STARTING. RUNNING once the game's port is listening
# and the port owner is the saved game PID. After the start timeout it is HUNG: the log
# tail and dialog text are logged, everything is killed, and the start is counted and retried.
sub _check_starting {
	my ($self, $h, $pid_ok) = @_;
	# The port owner is the real game once it listens, even if another process was saved first.
	my ($owner) = grep { !$self->_belongs_to_other_server($h, $_) } $self->_port_holders($h);
	if ($owner && $owner != ($h->{pid} || 0)) {
		$h->{pid} = $owner;
		$self->write_state($h);
	}
	if ($owner && $owner == $h->{pid}) {
		$self->_set($h, 'RUNNING', attempts => 0, reason => '');
		return 'RUNNING';
	}
	my $since = $h->{launched_at} || $h->{ts};
	my $limit = $self->_start_timeout($h);
	if ($self->{now}->() - $since >= $limit) {
		$self->_set($h, 'HUNG', reason => "no response on port $h->{port} after $limit seconds");
		$self->_log_hang_details($h);
		return $self->_start_failed($h, "hung: no response on port $h->{port} after $limit seconds");
	}
	# The game can take a while to appear after its launcher starts. While the launcher
	# (cmd.exe running serverStart.bat) is alive, keep waiting. A launcher that has exited
	# with no game running is a failed start.
	if (!$pid_ok && !$self->_launcher_alive($h)) {
		my $code = $self->_last_exit_code($h->{id});
		return $self->_start_failed($h, defined $code ? launcher_exit_text($code) : 'process exited during startup');
	}
	return 'STARTING';
}

sub _log_hang_details {
	my ($self, $h) = @_;
	my $tail = $self->{log_tail} ? $self->{log_tail}->($h) : $self->_default_log_tail($h->{id});
	my $dialog = $self->{dialog_text}->($h);
	$self->{log}->("$h->{id}: HUNG log tail: " . ((defined $tail && length $tail) ? $tail : '(none)'));
	$self->{log}->("$h->{id}: HUNG dialog text: " . ((defined $dialog && length $dialog) ? $dialog : '(none)'));
}

# Last lines of last-start.txt in the home folder (written by serverStart.bat).
sub _default_log_tail {
	my ($self, $id) = @_;
	return '' unless $self->{dir_for};
	open(my $fh, '<', File::Spec->catfile($self->{dir_for}->($id), 'last-start.txt')) or return '';
	my @lines = <$fh>;
	close $fh;
	@lines = @lines[-10 .. -1] if @lines > 10;
	s/[\r\n]+\z// for @lines;
	return join(' | ', @lines);
}

# Scheduler tick for one game server. Call every CHECK_INTERVAL_SECONDS.
# The check is skipped (the state stays as it is) while a Start, a Stop or an earlier check is
# working on this server; the next check sees the result.
sub tick {
	my ($self, $id) = @_;
	my $state = $self->_with_lock($id, 0, sub { $self->_tick($id) });
	return $state // $self->read_state($id)->{state};
}

# The check work. Always called with the server's lock held (see tick).
sub _tick {
	my ($self, $id) = @_;
	my $h = $self->read_state($id);
	# A home started before the admin scripts existed gets them now, without a game restart.
	$self->_write_admin_scripts($h) unless $self->_has_admin_scripts($h);
	my ($live_pid, $probe_ok) = $self->_probe_pid($h);
	my $pid_ok = $live_pid ? 1 : 0;
	# Keep the status file's pid pointed at the real running game, including when it was
	# only found by the directory scan (the recorded pid was lost or never matched).
	if ($pid_ok && $live_pid != ($h->{pid} || 0)) { $h->{pid} = $live_pid; $self->write_state($h); }
	my $port_raw = $self->{port_listening}->($h->{port});
	my $port_ok = $port_raw ? 1 : 0;
	$probe_ok = 0 unless defined $port_raw;
	my $desired = ($h->{desired} // 'RUNNING') eq 'STOPPED' ? 'STOPPED' : 'RUNNING';
	$self->_set_desired($h, $desired);
	if (!$probe_ok) {
		# A check could not run, so the real state is unknown. Change nothing and retry on the
		# next tick: never crash, relaunch or report STOPPED on a failed lookup.
		$self->_publish_observation($h, $pid_ok, $port_ok, 'status unknown: process check failed, retrying');
		return $self->read_state($id)->{state};
	}
	if ($desired eq 'STOPPED') {
		# Orphans from the home folder count too: pid=0 and no port is not "nothing running".
		my $orphans = $self->_home_procs($h);
		if ($pid_ok || $port_ok || !defined $orphans || @$orphans) { $self->stop($id); return $self->read_state($id)->{state} eq 'STOPPED' ? 'STOPPED' : 'STOPPING'; }
		$self->_set($h, 'STOPPED', pid => 0, reason => 'desired state STOPPED');
		return 'STOPPED';
	}
	# The game is really up (a live process holding its port) and it is wanted up. Whatever the
	# file says (FAILED, STOPPED, CRASHED...), it is RUNNING: take it over. This is how a game
	# started by hand, or left over from a start that was judged FAILED, shows up correctly.
	if ($pid_ok && $port_ok && ($h->{state} // '') !~ /^(RUNNING|STARTING)$/) {
		$self->_set($h, 'RUNNING', pid => $live_pid, crashes => '', attempts => 0, miss => 0, process_running => 1, port_listening => 1, reason => 'adopted the running game');
		return 'RUNNING';
	}
	if (($h->{state} // '') eq 'FAILED' && ($h->{reason} // '') =~ /^(restart limit reached|Failed to Start: max restarts reached|port not configured)$/) { $self->_note_stuck($h, $port_ok); return 'FAILED'; }
	if (($h->{state} // '') eq 'FAILED' && ($h->{reason} // '') =~ /^(executable missing:|FAILED: launcher exit code|start blocked:)/) { $self->_note_stuck($h, $port_ok); return 'FAILED'; }
	if (!$pid_ok && ($h->{state} // '') =~ /^(STOPPED|UNKNOWN|OFFLINE)$/) {
		return $self->start($id, command => $h->{command}, workdir => $h->{workdir}, port => $h->{port})->{ok} ? 'STARTING' : $self->read_state($id)->{state};
	}
	my $state = $h->{state};
	if ($state eq 'STARTING') { return $self->_check_starting($h, $pid_ok); }
	if (!$pid_ok && $state ne 'RUNNING' && $state ne 'STARTING' && $state ne 'CRASHED' && $state ne 'FAILED') {
		$self->_set($h, 'OFFLINE', pid => 0, reason => 'no process');
		$self->_publish_observation($h, 0, $port_ok);
		return $self->start($id, command => $h->{command}, workdir => $h->{workdir}, port => $h->{port})->{ok} ? 'STARTING' : $self->read_state($id)->{state};
	}
	if ($state eq 'RUNNING') {
		if ($pid_ok && $port_ok) {
			if (($h->{miss} || 0) != 0) { $h->{miss} = 0; $self->write_state($h); }
			$self->_kill_duplicates($h, $live_pid) unless $id =~ /-bot$/;
			# Publish the live process and port state every healthy tick, so the status file the panel
			# reads never says process_running=0 or port_listening=0 while the game is up.
			$self->_publish_observation($h, 1, 1, undef);
			return 'RUNNING';
		}
		# One failed check can be a blip (a slow netstat or tasklist). Only act after several in a row,
		# and never kill a game on a single miss.
		my $miss = ($h->{miss} || 0) + 1;
		if ($miss < $self->{miss_limit}) {
			$h->{miss} = $miss;
			$self->_publish_observation($h, $pid_ok, $port_ok, "check failed $miss of $self->{miss_limit}, confirming");
			return 'RUNNING';
		}
		$h->{miss} = 0;
		if (!$pid_ok && defined($self->_last_exit_code($id)) && $self->_last_exit_code($id) == 0) {
			# The game exited cleanly with code 0: BEC's scheduled #shutdown for a server restart.
			# That is a normal relaunch, not a crash, so no crash is counted.
			$self->{log}->("$id: game exited cleanly (scheduled restart), relaunching");
			return $self->start($id, command => $h->{command}, workdir => $h->{workdir}, port => $h->{port})->{ok} ? 'STARTING' : $self->read_state($id)->{state};
		}
		if (!$pid_ok) { $self->_crash($h, 'process died'); }
		else { $self->_crash($h, 'game port closed'); }
		return $self->read_state($id)->{state};
	}
	if ($state eq 'CRASHED') {
		# Retry only while under the restart limit; otherwise it stays FAILED until a manual Start.
		my $count = scalar($self->_recent_crashes($h));
		if ($count <= $self->{restart_limit} && $self->{now}->() - ($h->{ts} // 0) >= $self->_backoff($count)) {
			$self->_set($h, 'STARTING', pid => 0, launcher => 0, attempts => 0, reason => 'auto-restart');
			$self->_run_attempts($self->read_state($id));
		}
		return $self->read_state($id)->{state};
	}
	$self->_publish_observation($self->read_state($id), $pid_ok, $port_ok);
	$self->_note_stuck($self->read_state($id), $port_ok);
	return $self->read_state($id)->{state};
}

# Status truthfulness: a home that is not running (FAILED, CRASHED, HUNG...) but still has live
# processes in its folder while the game is not listening is stuck, not offline. The state is
# kept; process_running=1, stuck_pids and stuck_reason say so, and Stop clears them by killing the
# processes. Written only when something changes. An unreadable process list changes nothing.
sub _note_stuck {
	my ($self, $h, $port_ok) = @_;
	return if $port_ok || ($h->{state} // '') =~ /^(RUNNING|STARTING)$/;
	my $procs = $self->_home_procs($h);
	return unless defined $procs;
	my $pids = join(',', sort { $a <=> $b } map { $_->{pid} } @$procs);
	return if $pids eq ($h->{stuck_pids} // '') && ($pids eq '' || $h->{process_running});
	$h->{stuck_pids} = $pids;
	$h->{stuck_reason} = $pids eq '' ? '' : "processes from the server folder are alive but the game is not listening (pids $pids); press Stop";
	$h->{process_running} = 1 if $pids ne '';
	$h->{updated_at} = $self->{now}->();
	$self->write_state($h);
	return 1;
}

# Crash backoff: 30s after the first crash, doubling, capped at 10 minutes.
sub _backoff {
	my ($self, $count) = @_;
	# No crash delay: a detected crash is restarted at once. Cleanup happens before relaunch.
	return 0;
}

sub _crash {
	my ($self, $h, $reason) = @_;
	my @times = $self->_recent_crashes($h);
	push @times, $self->{now}->();
	$h->{crashes} = join(',', @times);
	$self->_kill_all($h);
	$self->_set($h, 'CRASHED', pid => 0, crashes => $h->{crashes}, reason => $reason);
	if (scalar(@times) >= $self->{restart_limit}) {
		$self->{log}->("$h->{id}: restart limit reached (" . scalar(@times) . " crashes in " . $self->{restart_window} . "s); staying FAILED");
		$self->_set($self->read_state($h->{id}), 'FAILED', reason => 'restart limit reached');
		return;
	}
	# Wait before the restart; tick() relaunches after the backoff.
	# Keep the actionable crash reason in the state file; the crash timestamp drives backoff.
}

# The bot is _alsoRun.cmd in the server folder: a normal batch file (cd to the bot folder, then the command).
# It is run through cmd.exe, so the bot is one process tree and stops with taskkill /T.
sub read_bot_config {
	my ($file) = @_;
	return undef unless defined $file && -e $file;
	my $dir = $file;
	$dir =~ s/[\\\/][^\\\/]+$//;
	# The bot is its own batch file (_alsoRun.cmd), which changes into the bot's folder itself.
	return { script => $file, workdir => $dir, executable => 'C:\\Windows\\System32\\cmd.exe', arguments => "/c \"$file\"",
		command => "C:\\Windows\\System32\\cmd.exe /c $file" };
}


# Bot rules (PID only, never a port): the bot runs only while its game is RUNNING.
# STARTING -> RUNNING when its PID is alive; a dead PID while RUNNING is a CRASH and is restarted
# under the same restart limit as the game. When the game is not RUNNING, a running bot is stopped.
sub _bot_launch {
	my ($self, $bot, $cfg, $home_win) = @_;
	if ($cfg->{script}) {
		# Same method as the game: run the bot's batch file through cmd.exe. Its PID is the launcher,
		# which stays alive for as long as the bot runs, so the bot is tracked by that PID.
		my $script = $cfg->{script};
		my $wd = $cfg->{workdir} // $home_win;
		my $command = $cfg->{command} // "C:\\Windows\\System32\\cmd.exe /c $script";
		my ($pid, $reason) = $self->{launch}->($command, $wd, { script => $script, foreground => 0 });
		if ($pid) { $self->_set($bot, 'STARTING', pid => $pid, command => $command, workdir => $wd, reason => ''); }
		else { $self->_set($bot, 'CRASHED', pid => 0, reason => 'bot launch failed: ' . ($reason // '')); }
		return;
	}
	my $wd = $cfg->{workdir} // '';
	$wd = $home_win if $wd eq '';
	$wd = "$home_win\\$wd" unless $wd =~ /^[A-Za-z]:/;
	my $exe = $cfg->{executable};
	my $full = $exe =~ /^[A-Za-z]:/ ? $exe : "$wd\\$exe";
	my $command = "\"$full\" " . ($cfg->{arguments} // '');
	my $pid = $self->{launch}->($command, $wd);
	if ($pid) { $self->_set($bot, 'STARTING', pid => $pid, command => $command, workdir => $wd, reason => ''); }
	else { $self->_set($bot, 'CRASHED', pid => 0, reason => 'bot launch failed'); }
	return;
}

sub ensure_bot {
	my ($self, $id, $cfg, $home_win) = @_;
	return $self->_with_lock($id, 0, sub { $self->_ensure_bot($id, $cfg, $home_win) });
}

# The bot check work. Always called with the server's lock held (see ensure_bot).
sub _ensure_bot {
	my ($self, $id, $cfg, $home_win) = @_;
	my $game = $self->read_state($id);
	my $bot  = $self->read_state("$id-bot");
	# A bot PID that is alive but is not actually the bot's own executable is treated as
	# not running, the same safety rule the game server uses, so it is never killed by
	# mistake. _find_live_pid also recognises a bot still running from its own working
	# directory under a PID the agent lost track of, the same rule used for the game.
	my $live_bot_pid = $self->_find_live_pid($bot);
	my $alive = $live_bot_pid ? 1 : 0;
	if ($alive && $live_bot_pid != ($bot->{pid} // 0)) { $bot->{pid} = $live_bot_pid; $self->write_state($bot); }
	if ($game->{state} ne 'RUNNING') {
		if ($alive) {
			$self->{kill_pid}->($bot->{pid});
			$self->_set($bot, 'STOPPED', pid => 0, reason => 'game not running');
		}
		return;
	}
	return unless $cfg;
	if ($alive) {
		$self->_set($bot, 'RUNNING', reason => '') if $bot->{state} eq 'STARTING';
		return;
	}
	if ($bot->{state} eq 'STARTING' || $bot->{state} eq 'RUNNING') {
		# The game restarted (or its PID is gone) after this bot launched: the bot exits with it.
		# That exit is expected, so relaunch the bot without counting a crash.
		my $game_pid_ok = ($game->{pid} && $self->{pid_alive}->($game->{pid})
			&& $self->{pid_executable_matches}->($game->{pid}, $self->_executable_path($game))) ? 1 : 0;
		if (($game->{ts} // 0) > ($bot->{ts} // 0) || !$game_pid_ok) {
			$self->_set($bot, 'STARTING', pid => 0, reason => 'game restarted, bot relaunched');
			$self->_bot_launch($self->read_state("$id-bot"), $cfg, $home_win);
			return;
		}
		# The bot process is gone: a crash. Count it, then restart unless the limit is reached.
		my @times = $self->_recent_crashes($bot);
		push @times, $self->{now}->();
		$bot->{crashes} = join(',', @times);
		$self->_set($bot, 'CRASHED', pid => 0, crashes => $bot->{crashes}, reason => 'bot process exited');
		if (scalar(@times) > $self->{restart_limit}) {
			$self->_set($bot, 'CRASHED', reason => 'bot restart limit reached');
			return;
		}
		$self->_bot_launch($self->read_state("$id-bot"), $cfg, $home_win);
		return;
	}
	if ($bot->{state} eq 'CRASHED') {
		return if scalar($self->_recent_crashes($bot)) > $self->{restart_limit};
		$self->_bot_launch($bot, $cfg, $home_win);
		return;
	}
	# No bot running and none recorded (or stopped): start it.
	$self->_bot_launch($bot, $cfg, $home_win);
	return;
}

1;
