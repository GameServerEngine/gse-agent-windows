package GSE::Diagnose;

# The read-only home check behind the RPC diagnose_home (contract 1).
# THIS FILE IS THE SAME IN THE LINUX AND THE WINDOWS AGENT. Do not put anything OS specific here: the facts are
# collected by GSE::DiagnoseWin (Windows) or GSE::DiagnoseLinux (Linux), and this file turns them into the reply.
#
# It never runs a command and never changes anything. The collectors give it plain data, so it is tested with
# fixtures (tests/diagnose_test.pl) and no Windows or Linux host is needed.

use strict;
use warnings;
use Exporter 'import';

our @EXPORT_OK = qw(build_report redact_line agent_log_lines log_entry cap_report);

use constant CONTRACT    => 1;
use constant MAX_ITEMS   => 50;
use constant MAX_STRING  => 2000;
use constant LOW_MEMORY_PERCENT => 5;
use constant LOW_MEMORY_MB      => 512;
use constant LOW_DISK_MB        => 2048;

# $facts is a hash reference from a collector:
#   os, agent_version, home_id, home_path, game_path
#   state        {state, reason, desired, restarts, last_start_at, last_exit_code}   ('' for an unknown exit code)
#   logs         list of {name, mtime, size}
#   agent_log    list of lines
#   permissions  list of {path, problem, detail}
#   ports        list of {port, proto, listening, owner_pid, owner_name}
#   game_pids    pids of the game of this home
#   memory, disk {total_mb, free_mb}
#   events       list of lines
# Returns the XML-RPC struct of the contract (every list at most 50 items, every string at most 2000 characters).
sub build_report {
	my ($facts) = @_;

	my $state    = { %{ $facts->{state} || {} } };
	my @game_pids = @{ $facts->{game_pids} || [] };
	my %is_game_pid = map { $_ => 1 } @game_pids;

	my @logs = map { { %$_, stale => _is_stale($_, $state) } } @{ $facts->{logs} || [] };
	my @ports = map { { %$_, owned_by_home => ($_->{owner_pid} && $is_game_pid{ $_->{owner_pid} } ? 1 : 0) } } @{ $facts->{ports} || [] };

	my $report = {
		contract      => CONTRACT,
		agent_version => $facts->{agent_version},
		os            => $facts->{os},
		home_id       => $facts->{home_id},
		home_path     => $facts->{home_path},
		game_path     => $facts->{game_path},
		status        => $state,
		logs          => \@logs,
		agent_log     => [ map { redact_line($_) } @{ $facts->{agent_log} || [] } ],
		permissions   => $facts->{permissions} || [],
		ports         => \@ports,
		processes     => { game_alive => (@game_pids ? 1 : 0), pids => \@game_pids },
		memory        => $facts->{memory} || { total_mb => 0, free_mb => 0 },
		disk          => $facts->{disk} || { total_mb => 0, free_mb => 0 },
		events        => $facts->{events} || [],
	};
	$report->{findings} = _findings($report);
	return cap_report($report);
}

# A log is stale when it was last written before the last start of the game.
sub _is_stale {
	my ($log, $state) = @_;
	my $started = $state->{last_start_at} || 0;
	return 0 unless $started && defined $log->{mtime};
	return $log->{mtime} < $started ? 1 : 0;
}

# Red findings first, then yellow, then info.
sub _findings {
	my ($report) = @_;
	my @found;
	push @found, _permission_findings($report->{permissions});
	push @found, _port_findings($report->{ports});
	push @found, _resource_findings($report);
	push @found, _log_findings($report);
	push @found, _start_findings($report->{status});

	my %rank = (red => 0, yellow => 1, info => 2);
	return [ sort { $rank{ $a->{severity} } <=> $rank{ $b->{severity} } } @found ];
}

sub _finding {
	my ($severity, $code, $text, $evidence, $fix) = @_;
	return { severity => $severity, code => $code, text => $text, evidence => $evidence // '', fix => $fix // '' };
}

# One row of the permissions list becomes one finding. Windows and Linux use the same problem names.
sub _permission_findings {
	my ($permissions) = @_;
	my %known = (
		exec_blocked     => ['red',    'The game program is blocked from starting by a Windows deny rule.', 'reset_acl'],
		read_blocked     => ['red',    'A game file cannot be read because of a Windows deny rule.',        'reset_acl'],
		wrong_owner      => ['red',    'A game file is not owned by the user that runs the game.',          'chown'],
		missing_user     => ['red',    'The Linux user that runs this game does not exist.',                ''],
		no_exec_bit      => ['red',    'The game program is not marked as executable.',                     'chmod_x'],
		immutable_unlisted => ['yellow', 'A file is write-protected but is not in the lock list.',          'unlock'],
		noexec_mount     => ['red',    'The disk that holds the game is mounted so programs cannot run.',   'remount_exec'],
	);
	my @found;
	foreach my $row (@$permissions) {
		my $rule = $known{ $row->{problem} // '' } or next;
		my ($severity, $text, $fix_name) = @$rule;
		my $fix = $fix_name ne '' ? "$fix_name:$row->{path}" : '';
		push @found, _finding($severity, $row->{problem} eq 'missing_user' ? 'wrong_owner' : $row->{problem}, $text, "$row->{path}: $row->{detail}", $fix);
	}
	return @found;
}

# A listening port that the game of this home does not own.
sub _port_findings {
	my ($ports) = @_;
	my @found;
	foreach my $port (@$ports) {
		next unless $port->{listening} && !$port->{owned_by_home};
		my $owner = $port->{owner_name} ? "$port->{owner_name} (pid $port->{owner_pid})" : 'an unknown program';
		my $fix = $port->{owner_pid} ? "kill_pid:$port->{owner_pid}" : '';
		push @found, _finding('red', 'port_taken', "Port $port->{port}/$port->{proto} is used by another program.", "owner: $owner", $fix);
	}
	return @found;
}

sub _resource_findings {
	my ($report) = @_;
	my @found;
	my ($mem, $disk) = ($report->{memory}, $report->{disk});
	if ($mem->{total_mb}) {
		my $percent = 100 * $mem->{free_mb} / $mem->{total_mb};
		if ($percent < LOW_MEMORY_PERCENT || $mem->{free_mb} < LOW_MEMORY_MB) {
			push @found, _finding('yellow', 'low_memory', 'The host is almost out of memory.', "free $mem->{free_mb} MB of $mem->{total_mb} MB", '');
		}
	}
	if ($disk->{total_mb} && $disk->{free_mb} < LOW_DISK_MB) {
		push @found, _finding('yellow', 'low_disk', 'The game disk is almost full.', "free $disk->{free_mb} MB of $disk->{total_mb} MB", '');
	}
	return @found;
}

# A log that was not written since the last start. Only a warning while the game runs.
sub _log_findings {
	my ($report) = @_;
	my @found;
	foreach my $log (@{ $report->{logs} }) {
		next unless $log->{stale};
		my $severity = $report->{processes}{game_alive} ? 'yellow' : 'info';
		push @found, _finding($severity, 'stale_log', "The log $log->{name} was not written since the last start.", "modified $log->{mtime}, last start $report->{status}{last_start_at}", '');
	}
	return @found;
}

sub _start_findings {
	my ($state) = @_;
	return () unless ($state->{state} // '') eq 'FAILED';
	my $code = $state->{last_exit_code};
	my $evidence = ($state->{reason} // '') . (defined $code && $code ne '' ? " (exit code $code)" : '');
	return _finding('red', 'start_failed', 'The last start of the game failed.', $evidence, '');
}

# Shortens every list to MAX_ITEMS items and every string to MAX_STRING characters, at any depth.
sub cap_report {
	my ($value) = @_;
	if (ref $value eq 'HASH') {
		return { map { $_ => cap_report($value->{$_}) } keys %$value };
	}
	if (ref $value eq 'ARRAY') {
		my @items = @$value;
		splice(@items, MAX_ITEMS) if @items > MAX_ITEMS;
		return [ map { cap_report($_) } @items ];
	}
	return $value unless defined $value && length($value) > MAX_STRING;
	return substr($value, 0, MAX_STRING);
}

# Hides passwords and keys in one log line.
sub redact_line {
	my ($line) = @_;
	$line = '' unless defined $line;
	$line =~ s/\b((?:pass(?:word|wd)?|pwd|secret|token|api[_-]?key|key|auth)\w*)(\s*[=:]\s*)("[^"]*"|'[^']*'|\S+)/$1$2<hidden>/gi;
	$line =~ s/(echo\s+)(?:'[^']*'|"[^"]*")(\s*\|\s*sudo)/$1<hidden>$2/gi;
	$line =~ s/(\s-p\s*)(?:'[^']*'|"[^"]*"|\S+)/$1<hidden>/g if $line =~ /\bsudo\b|\bsu\b/;
	return $line;
}

# The last $max lines of the agent log that mention this home id, passwords and keys hidden.
# Only the end of the file is read. Matches "HOME ID:52" and the game manager's "52: ..." lines.
sub agent_log_lines {
	my ($file, $home_id, $max) = @_;
	return () unless defined $home_id && $home_id =~ /^\d+\z/;
	open(my $fh, '<', $file) or return ();
	my $size = -s $fh;
	my $tail_bytes = 2_000_000;
	seek($fh, $size - $tail_bytes, 0) if $size > $tail_bytes;
	my @lines;
	while (my $line = <$fh>) {
		next unless $line =~ /HOME ID:\s*$home_id(?!\d)/i || $line =~ /\s$home_id(?:-bot)?:\s/;
		$line =~ s/[\r\n]+\z//;
		push @lines, redact_line($line);
		shift @lines if @lines > $max;
	}
	close($fh);
	return @lines;
}

# {name, mtime, size} for one log file, or undef when it does not exist. $name is shown relative to the home.
sub log_entry {
	my ($name, $path) = @_;
	my @stat = stat($path) or return undef;
	return { name => $name, mtime => $stat[9], size => $stat[7] };
}

1;
