package GSE::DiagnoseWin;

# The Windows half of diagnose_home: collects plain facts for GSE::Diagnose. Read-only: it only reads folders and
# runs `icacls <file>`, `netstat -ano` and `tasklist` (to look), never to change anything.
# The parsers take text, so tests/diagnose_test.pl runs them with captured output and no Windows host.

use strict;
use warnings;
use Exporter 'import';
use GSE::FileLock qw(icacls_blocking_denies);

our @EXPORT_OK = qw(parse_netstat_listeners parse_tasklist_names split_icacls_by_known_paths
	permission_rows port_rows parse_ps_numbers);

# Rows of `netstat -ano` for one port: a list of {proto, listening, owner_pid}. Always one row per protocol
# (tcp, udp); listening is 0 and owner_pid 0 when nothing holds the port.
sub parse_netstat_listeners {
	my ($text, $port) = @_;
	my %row = (tcp => { proto => 'tcp', listening => 0, owner_pid => 0 }, udp => { proto => 'udp', listening => 0, owner_pid => 0 });
	return () unless defined $port && $port =~ /^\d+\z/;
	foreach my $line (split /\r?\n/, $text // '') {
		my @f = split ' ', $line;
		next unless @f >= 4 && $f[0] =~ /^(TCP|UDP)\z/i;
		next unless $f[1] =~ /:$port\z/;
		my $proto = lc $f[0];
		next if $proto eq 'tcp' && !(@f >= 5 && uc($f[3]) eq 'LISTENING');
		next unless $f[-1] =~ /^\d+\z/;
		%{ $row{$proto} } = (proto => $proto, listening => 1, owner_pid => $f[-1] + 0);
	}
	return ($row{tcp}, $row{udp});
}

# {pid => image name} from `tasklist /FO CSV /NH` ("name.exe","1234","Console","1","12,345 K").
sub parse_tasklist_names {
	my ($text) = @_;
	my %names;
	foreach my $line (split /\r?\n/, $text // '') {
		$names{$2} = $1 if $line =~ /^"([^"]*)","(\d+)"/;
	}
	return \%names;
}

# The port rows of the reply: {port, proto, listening, owner_pid, owner_name}.
sub port_rows {
	my ($port, $netstat_text, $tasklist_text) = @_;
	my $names = parse_tasklist_names($tasklist_text);
	return map { { port => $port + 0, %$_, owner_name => $names->{ $_->{owner_pid} } // '' } } parse_netstat_listeners($netstat_text, $port);
}

# Cuts the output of `icacls <folder>\*` into one text per file. A block starts at a line that begins with one of the
# known paths (that is how the file name is told from an account name that has spaces); the following lines belong to it.
sub split_icacls_by_known_paths {
	my ($text, @paths) = @_;
	my (%blocks, $current);
	foreach my $line (split /\r?\n/, $text // '') {
		my ($match) = sort { length($b) <=> length($a) } grep { index(lc $line, lc $_) == 0 } @paths;
		$current = $match if defined $match;
		$blocks{$current} .= "$line\n" if defined $current;
	}
	return \%blocks;
}

# Permission problems of one home. Arguments:
#   home_path, game_path     Windows paths
#   exec_file                the game program
#   lock_files               Windows paths of the files in the lock list
#   account                  the agent account
#   icacls                   code reference: icacls output for a path or a pattern like C:\x\*
#   list_dir                 code reference: names in a folder
#   is_dir                   code reference: true for a folder
# Checked: the exec file, every *.exe and *.dll at the top of the game folder, the top level of every @mod folder
# and the lock list files. Returns {path (relative to the home, with /), problem, detail}.
# problem is exec_blocked for the exec file and read_blocked for the others.
sub permission_rows {
	my (%in) = @_;
	my %problem_of;
	$problem_of{ $in{exec_file} } = 'exec_blocked' if defined $in{exec_file} && $in{exec_file} ne '';

	my @folders = ($in{game_path});
	foreach my $name ($in{list_dir}->($in{game_path})) {
		my $path = "$in{game_path}\\$name";
		if ($name =~ /\.(exe|dll)\z/i) { $problem_of{$path} ||= 'read_blocked'; }
		elsif ($name =~ /^\@/ && $in{is_dir}->($path)) { push @folders, $path; }
	}
	foreach my $folder (@folders[1 .. $#folders]) {
		$problem_of{"$folder\\$_"} ||= 'read_blocked' foreach $in{list_dir}->($folder);
	}
	$problem_of{$_} ||= 'read_blocked' foreach @{ $in{lock_files} || [] };

	# One icacls run per folder lists every file in it. Files outside those folders get their own run.
	my %text_of;
	foreach my $folder (@folders) {
		my @inside = grep { (my $p = $_) =~ s/\\[^\\]*\z//; lc $p eq lc $folder } keys %problem_of;
		next unless @inside;
		%text_of = (%text_of, %{ split_icacls_by_known_paths($in{icacls}->("$folder\\*"), @inside) });
	}
	foreach my $path (grep { !exists $text_of{$_} } keys %problem_of) {
		$text_of{$path} = $in{icacls}->($path);
	}

	my @rows;
	foreach my $path (sort keys %problem_of) {
		my @denies = icacls_blocking_denies($text_of{$path}, $path, $in{account});
		next unless @denies;
		push @rows, { path => _relative_to($in{home_path}, $path), problem => $problem_of{$path}, detail => "deny entry for $in{account}: " . join(' ', @denies) };
	}
	return @rows;
}

sub _relative_to {
	my ($home, $path) = @_;
	(my $short = $path) =~ s/^\Q$home\E[\\\/]*//i;
	$short =~ s{\\}{/}g;
	return $short;
}

# The numbers of PowerShell output like "FreeSpace=123 Size=456" as a hash {FreeSpace => 123, Size => 456}.
sub parse_ps_numbers {
	my ($text) = @_;
	my %numbers = (($text // '') =~ /(\w+)=(\d+)/g);
	return \%numbers;
}

1;
