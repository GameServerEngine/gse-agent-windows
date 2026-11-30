package GSE::LockList;

# Builds the list of files to lock in one game home. This file is the same in the Windows and the Linux agent.
#
# The list is: the files named in the game XML (<lock_files>), plus every executable and library file in the
# game folder. The Panel asks for the second part by adding the line {LOCK_EXECUTABLES}. It leaves the line out
# when the server runs in a container, because the container already isolates the server.
#
# This module only builds the list and checks paths. It never locks anything, so it can be tested anywhere.

use strict;
use warnings;
use Exporter 'import';
use Cwd qw(abs_path);
use File::Find ();

our @EXPORT_OK = qw(build_lock_list safe_relative_lock_path find_executable_files EXECUTABLES_TOKEN);

use constant EXECUTABLES_TOKEN => '{LOCK_EXECUTABLES}';

# File name endings that count as executable or library on Windows.
my $WINDOWS_EXECUTABLE = qr/\.(?:exe|dll|bat|cmd|com|ps1|scr|sys)\z/i;

# Returns the path of $line relative to $homedir, or undef when the line must be refused.
# Accepted: a relative path, or a path that starts with $homedir (what {GAME_HOME_DIR} turns into).
# $os is "windows" or "linux". Windows also refuses drive letters and characters Windows does not allow.
sub safe_relative_lock_path {
	my ($homedir, $line, $os) = @_;
	return undef unless defined $homedir && $homedir ne '' && defined $line;
	$os = 'windows' unless defined $os;

	$line =~ s/^\s+|\s+$//g;
	$line =~ s{\\}{/}g if $os eq 'windows';
	(my $home = $homedir) =~ s{/+$}{};
	$line =~ s{^\Q$home\E/}{};

	return undef if $line eq '';
	return undef if $line =~ m{^/};                # absolute path
	return undef if grep { $_ eq '..' } split m{/}, $line;
	if ($os eq 'windows') {
		return undef if $line =~ m{^[A-Za-z]:};        # drive letter
		return undef if $line =~ m{[*?"<>|:]};         # wildcards and characters Windows does not allow
	}

	# A link inside the home must not point out of it.
	my $full = "$home/$line";
	if (-e $full) {
		my $real_home = abs_path($home);
		my $real_file = abs_path($full);
		return undef unless defined $real_home && defined $real_file;
		return undef unless index($real_file, "$real_home/") == 0;
	}
	return $line;
}

# Returns the paths (relative to $homedir) of all executable and library files in the game folder.
# Windows: by file name ending. Linux: .so and .sh files, and files with the execute bit set.
# Links are skipped, so nothing outside the game folder is ever listed.
sub find_executable_files {
	my ($homedir, $os) = @_;
	return () unless defined $homedir && -d $homedir;
	(my $home = $homedir) =~ s{/+$}{};

	my @found;
	my $look_at_file = sub {
		my $path = $File::Find::name;
		return if -l $path;
		return unless -f $path;
		return unless _is_executable_file($path, $os);
		(my $relative = $path) =~ s{^\Q$home\E/}{};
		push @found, $relative;
	};
	File::Find::find({ wanted => $look_at_file, no_chdir => 1 }, $home);
	return sort @found;
}

sub _is_executable_file {
	my ($path, $os) = @_;
	return $path =~ $WINDOWS_EXECUTABLE ? 1 : 0 if $os eq 'windows';
	return 1 if $path =~ /\.so(?:\.[0-9]+)*\z/ || $path =~ /\.sh\z/;
	return -x $path ? 1 : 0;
}

# $xml_text is the <lock_files> text, one path per line. Returns the safe relative paths, without doubles.
sub build_lock_list {
	my ($homedir, $xml_text, $os) = @_;
	$xml_text = '' unless defined $xml_text;

	my @candidates;
	my $lock_executables = 0;
	foreach my $line (split /[\r\n]+/, $xml_text) {
		(my $trimmed = $line) =~ s/^\s+|\s+$//g;
		if ($trimmed eq EXECUTABLES_TOKEN) {
			$lock_executables = 1;
			next;
		}
		push @candidates, $line;
	}
	push @candidates, find_executable_files($homedir, $os) if $lock_executables;

	my (%seen, @list);
	foreach my $candidate (@candidates) {
		my $relative = safe_relative_lock_path($homedir, $candidate, $os);
		next unless defined $relative;
		next if $seen{$relative}++;
		push @list, $relative;
	}
	return @list;
}

1;
