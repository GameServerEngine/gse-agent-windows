package GSE::LockList;

# Builds the list of files to lock in one game home. This file is the same in the Windows and the Linux agent.
#
# The list is only the files named in the game XML (<lock_files>). Executables and libraries are never added on
# their own. An older Panel still sends the line {LOCK_EXECUTABLES}; it is skipped and locks nothing.
#
# This module only builds the list and checks paths. It never locks anything, so it can be tested anywhere.

use strict;
use warnings;
use Exporter 'import';
use Cwd qw(abs_path);

our @EXPORT_OK = qw(build_lock_list safe_relative_lock_path EXECUTABLES_TOKEN save_lock_list load_lock_list);

use constant EXECUTABLES_TOKEN => '{LOCK_EXECUTABLES}';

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

# $xml_text is the <lock_files> text, one path per line. Returns the safe relative paths, without doubles.
sub build_lock_list {
	my ($homedir, $xml_text, $os) = @_;
	$xml_text = '' unless defined $xml_text;

	my @candidates;
	foreach my $line (split /[\r\n]+/, $xml_text) {
		(my $trimmed = $line) =~ s/^\s+|\s+$//g;
		next if $trimmed eq EXECUTABLES_TOKEN;   # sent by an older Panel, ignored
		push @candidates, $line;
	}

	my (%seen, @list);
	foreach my $candidate (@candidates) {
		my $relative = safe_relative_lock_path($homedir, $candidate, $os);
		next unless defined $relative;
		next if $seen{$relative}++;
		push @list, $relative;
	}
	return @list;
}

# The locked files of a home are kept in one agent-owned file (one relative path per line), so the start check and
# diagnose_home know which files the lock list covers. An empty list (unlock) removes the file.
sub save_lock_list {
	my ($file, @relative_paths) = @_;
	return unless defined $file;
	if (!@relative_paths) {
		unlink $file;
		return;
	}
	(my $folder = $file) =~ s{/[^/]*$}{};
	mkdir $folder unless -d $folder;
	open(my $fh, '>', $file) or return;
	print $fh "$_\n" foreach @relative_paths;
	close($fh);
}

# The saved list again, checked once more with build_lock_list. Empty when nothing was saved.
sub load_lock_list {
	my ($file, $homedir, $os) = @_;
	return () unless defined $file && open(my $fh, '<', $file);
	my @lines = <$fh>;
	close($fh);
	return build_lock_list($homedir, join('', @lines), $os);
}

1;
