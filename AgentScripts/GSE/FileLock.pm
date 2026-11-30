package GSE::FileLock;

# Locking single files of a game home on Windows (the Windows version of "chattr +i" on Linux).
#
# Lock   = nobody running as the agent account can change, replace or delete the file. The agent account is also the
#          account of the FTP virtual users (see ftp_mgr in agent_core.pl) and of the game, so one deny entry covers
#          the customer's FTP login. Read and execute stay allowed, so the game can still load the file.
# Unlock = icacls /reset, the file inherits the permissions of its folder again (this also removes the deny entry).
#
# This module only builds argument lists and checks paths. It never runs icacls, so it can be tested without Windows.

use strict;
use warnings;
use Exporter 'import';
use Cwd qw(abs_path);

our @EXPORT_OK = qw(safe_relative_lock_path lock_icacls_commands);

# Returns the path of $line relative to $homedir, or undef when the line must be refused.
# Accepted: a relative path, or a path that starts with $homedir (what {GAME_HOME_DIR} turns into).
sub safe_relative_lock_path {
	my ($homedir, $line) = @_;
	return undef unless defined $homedir && $homedir ne '' && defined $line;

	$line =~ s/^\s+|\s+$//g;
	$line =~ s{\\}{/}g;
	(my $home = $homedir) =~ s{/+$}{};
	$line =~ s{^\Q$home\E/}{};

	return undef if $line eq '';
	return undef if $line =~ m{^/};                # absolute path
	return undef if $line =~ m{^[A-Za-z]:};        # drive letter
	return undef if $line =~ m{[*?"<>|:]};         # wildcards and characters Windows does not allow
	return undef if grep { $_ eq '..' } split m{/}, $line;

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

# The icacls argument lists (one array reference per icacls run) for one file.
# $windows_path is the file as a Windows path, $account the agent account, $action is "lock" or anything else for unlock.
sub lock_icacls_commands {
	my ($windows_path, $account, $action) = @_;

	if ($action ne 'lock') {
		return ([$windows_path, '/reset', '/C', '/Q']);
	}
	return (
		# Keep the inherited entries as normal entries, then stop inheriting.
		[$windows_path, '/inheritance:d', '/C', '/Q'],
		# W = write, D = delete. Read and execute are not denied.
		[$windows_path, '/deny', "$account:(W,D)", '/C', '/Q'],
	);
}

1;
