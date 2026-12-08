package GSE::FileLock;
# Permission checks of game files on Windows. Locking itself is done by the GSE-Root service
# (root-helper/gse-root.pl): lock = owner Administrators and a deny of write, change permissions and take ownership
# for the agent's account; read and run stay allowed, so the game can still load the file.
#
# The start check and diagnose_home need to know whether a deny entry stops the agent's account from reading or
# starting a file. icacls cannot tell: it prints a lock (WD,AD,WEA,WA) and a blocking generic write deny the same
# way, "(W)" (checked on game3 on 2026-12-08). So the entries are read with PowerShell Get-Acl, which gives the exact
# rights as a number (acl_script builds that script, parse_acl_lines reads its output). Nothing here runs a program,
# so it can be tested without Windows.

use strict;
use warnings;
use Exporter 'import';
use GSE::LockList qw(safe_relative_lock_path);

our @EXPORT_OK = qw(safe_relative_lock_path acl_script parse_acl_lines blocking_denies);

# Rights a deny must not take from the agent's account, or the file cannot be read or started:
# read data, execute, read control and synchronize (a start needs both), and the generic rights.
use constant BLOCKING_MASK => 0x1 | 0x20 | 0x20000 | 0x100000 | 0xF0000000;

sub _ps_quote { my ($t) = @_; $t =~ s/'/''/g; return "'$t'"; }

# PowerShell that prints one line per access entry of each path: path TAB account TAB Allow|Deny TAB rights (number).
sub acl_script {
	my (@paths) = @_;
	my $list = join(',', map { _ps_quote($_) } @paths);
	return "foreach (\$p in \@($list)) { try { \$a = Get-Acl -LiteralPath \$p -ErrorAction Stop } catch { continue }; "
		. "foreach (\$r in \$a.Access) { \"\$p`t\$(\$r.IdentityReference)`t\$(\$r.AccessControlType)`t\$([int64]\$r.FileSystemRights)\" } }";
}

# Reads the output of acl_script: {path => [ {who, type, mask}, ... ]}. Path keys are as printed (Windows paths).
sub parse_acl_lines {
	my ($text) = @_;
	my %acl;
	foreach my $line (split /\r?\n/, $text // '') {
		my ($path, $who, $type, $mask) = split /\t/, $line;
		next unless defined $mask && $mask =~ /^-?\d+$/;
		push @{ $acl{$path} }, { who => $who, type => $type, mask => ($mask < 0 ? $mask + 2**32 : $mask) };
	}
	return \%acl;
}

# The deny entries of the agent's account that stop it from reading or starting the file, as text like
# "GAME3\gameserver:(DENY)(0x00120089)". Empty when nothing blocks (a lock never blocks).
sub blocking_denies {
	my ($entries, $account) = @_;
	return () unless $entries && defined $account && $account ne '';
	return map { sprintf('%s:(DENY)(0x%08X)', $_->{who}, $_->{mask}) }
		grep { lc($_->{type} // '') eq 'deny' && _is_account($_->{who}, $account) && ($_->{mask} & BLOCKING_MASK) } @$entries;
}

# True when the account name ("GAME3\gameserver" or "gameserver") is the agent account.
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
