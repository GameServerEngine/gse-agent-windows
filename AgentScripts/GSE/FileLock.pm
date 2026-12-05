package GSE::FileLock;

# Locking single files of a game home on Windows (the Windows version of "chattr +i" on Linux).
#
# Lock   = nobody running as the agent account can append to, write to or replace the file. The agent account is also
#          the account of the FTP virtual users (see ftp_mgr in agent_core.pl) and of the game, so one deny entry
#          covers the customer's FTP login. Read and execute stay allowed, so the game can still load the file.
# Unlock = icacls /reset, the file inherits the permissions of its folder again (this also removes the deny entry).
#
# This module builds argument lists and reads icacls text. The path check (safe_relative_lock_path) lives in GSE::LockList.
# It never runs icacls, so it can be tested without Windows.

use strict;
use warnings;
use Exporter 'import';
use GSE::LockList qw(safe_relative_lock_path);

our @EXPORT_OK = qw(safe_relative_lock_path lock_icacls_commands icacls_blocking_denies);

# The deny rights of a lock. Tested on game3 on 2026-12-05 with copies of whoami.exe, denying the account that runs them:
#   deny (W)                       -> the program does NOT start (exit code 5, "Access is denied").
#                                     The generic W also carries READ_CONTROL and SYNCHRONIZE, which a start needs.
#   deny (W,D) or (WD,AD,WEA,WA,D) -> does NOT start.
#   deny (WD,AD,WEA,WA)            -> starts fine; append and replace (copy over) are denied.
#                                     Delete still works through the folder (accepted for now).
# So the lock names the four single write rights and nothing else.
use constant LOCK_RIGHTS => '(WD,AD,WEA,WA)';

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
		# Remove old deny entries of this account first. Files locked by older agents carry (DENY)(W,DC) or (W,D),
		# which stop the game from starting; the next lock heals them.
		[$windows_path, '/remove:d', $account, '/C', '/Q'],
		[$windows_path, '/deny', $account . ':' . LOCK_RIGHTS, '/C', '/Q'],
	);
}

# The rights of a DENY entry that stop a program from starting or being read. A deny with any of them is a blocking deny.
my %BLOCKING_RIGHTS = map { $_ => 1 } qw(W D X RX R S RC GW GR GE GA F M);

# Reads the text `icacls <file>` prints and returns the deny entries of the agent account that block starting or
# reading the file, for example "GAME3\gameserver:(DENY)(W,DC)". Returns an empty list when nothing blocks.
# $path is the path given to icacls (it is printed in front of the first entry and is cut off).
# Entries of other accounts are ignored, also "NULL SID" (it belongs to nobody, so it blocks nobody).
sub icacls_blocking_denies {
	my ($text, $path, $account) = @_;
	return () unless defined $text && defined $account && $account ne '';

	my @blocking;
	foreach my $line (split /\r?\n/, $text) {
		$line =~ s/^\s+//;
		$line =~ s/^\Q$path\E\s+//i if defined $path && $path ne '';
		next unless $line =~ /^(.+?):((?:\([^()]*\))+)\s*$/;
		my ($who, $groups) = ($1, $2);
		next unless _is_account($who, $account);
		my @groups = $groups =~ /\(([^()]*)\)/g;
		next unless grep { uc($_) eq 'DENY' } @groups;
		my @rights = map { split /,/ } grep { uc($_) ne 'DENY' } @groups;
		next unless grep { $BLOCKING_RIGHTS{uc $_} } @rights;
		push @blocking, "$who:$groups";
	}
	return @blocking;
}

# True when the icacls account name ("GAME3\gameserver" or "gameserver") is the agent account.
# A name with a domain only matches when the domain is the same (or, when the agent account has no domain,
# when it is this computer), so OTHERHOST\gameserver is not mistaken for the local account.
sub _is_account {
	my ($who, $account) = @_;
	my ($who_domain, $who_name) = $who =~ /^(?:(.*)\\)?([^\\]+)$/;
	my ($acc_domain, $acc_name) = $account =~ /^(?:(.*)\\)?([^\\]+)$/;
	return 0 unless defined $who_name && defined $acc_name && lc($who_name) eq lc($acc_name);
	return 1 unless defined $who_domain && $who_domain ne '';
	my $expected = (defined $acc_domain && $acc_domain ne '') ? $acc_domain : ($ENV{COMPUTERNAME} || '');
	return 1 if $expected eq '';
	return lc($who_domain) eq lc($expected) ? 1 : 0;
}


1;
