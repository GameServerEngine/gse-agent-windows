package GSE::FileLock;

# Locking single files of a game home on Windows (the Windows version of "chattr +i" on Linux).
#
# Lock   = nobody running as the agent account can change, replace or delete the file. The agent account is also the
#          account of the FTP virtual users (see ftp_mgr in agent_core.pl) and of the game, so one deny entry covers
#          the customer's FTP login. Read and execute stay allowed, so the game can still load the file.
# Unlock = icacls /reset, the file inherits the permissions of its folder again (this also removes the deny entry).
#
# This module only builds argument lists. The path check (safe_relative_lock_path) lives in GSE::LockList.
# It never runs icacls, so it can be tested without Windows.

use strict;
use warnings;
use Exporter 'import';
use GSE::LockList qw(safe_relative_lock_path);

our @EXPORT_OK = qw(safe_relative_lock_path lock_icacls_commands);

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
		# W = write only (write data, append data, write attributes, write extended attributes).
		# Do NOT add D (delete): Windows refuses to start an executable or load a library that has a delete deny
		# ("Access is denied", exit code 5, tested on the game host), so a locked game would never start again.
		[$windows_path, '/deny', "$account:(W)", '/C', '/Q'],
	);
}

1;
