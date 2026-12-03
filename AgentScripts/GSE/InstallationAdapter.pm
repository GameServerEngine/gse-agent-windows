package GSE::InstallationAdapter;

# The WINDOWS (Cygwin) half of the native installation code. GSE::Installation (the core) is the same file in both
# agents and calls only the functions below. The Linux agent has its own GSE/InstallationAdapter.pm with the same
# function names. Everything that depends on the operating system lives here: path forms, junctions, permissions,
# ACLs and file locks (through hooks from agent_core.pl), process-tree termination.
#
# Not yet run on a Windows host: the junction check (fsutil), taskkill and the ACL hooks. See
# docs/features/unified-game-installation.md, "Windows-only items".

use strict;
use warnings;
use Cwd ();
use File::Find ();
use File::Path qw(make_path);
use POSIX ();

no warnings 'exec';    # fsutil and cygpath are missing on a Linux test host; the callers handle that

my %config;

# Keys: run_dir, rsync_binary, and the hooks prepare_destination, apply_permissions, lock_files, unlock_files.
sub configure
{
	my (%settings) = @_;
	%config = (%config, %settings);
}

sub os_name { return 'windows'; }

sub run_dir
{
	die "GSE::InstallationAdapter::configure was not called with run_dir\n" unless(defined $config{run_dir});
	return $config{run_dir};
}

# The Cygwin rsync that ships with the agent. It runs as the agent's service account.
sub rsync_binary { return defined $config{rsync_binary} ? $config{rsync_binary} : '/usr/bin/rsync'; }

# The Panel may send C:\games\home or C:/games/home. The core works with Cygwin paths. List-form open: no shell.
sub to_posix_path
{
	my ($path) = @_;
	return $path unless(defined $path && $path =~ m{^[A-Za-z]:[\\/]});
	open(my $fh, '-|', 'cygpath', '-u', $path) or return $path;
	my $converted = <$fh>;
	close($fh);
	return $path unless(defined $converted);
	$converted =~ s/[\r\n]+\z//;
	return $converted ne '' ? $converted : $path;
}

sub real_path { my ($path) = @_; return Cwd::abs_path($path); }

# A Cygwin symlink or an NTFS reparse point (junction, native symlink, mount point). fsutil prints a "Reparse Tag
# Value" line for a reparse point and an error text for an ordinary folder. If fsutil is missing nothing matches.
sub is_link
{
	my ($path) = @_;
	return 1 if(-l $path);
	open(my $fh, '-|', 'fsutil', 'reparsepoint', 'query', windows_path($path)) or return 0;
	my $output = do { local $/; <$fh> };
	close($fh);
	return (defined $output && $output =~ /Reparse Tag Value/i) ? 1 : 0;
}

sub windows_path
{
	my ($path) = @_;
	open(my $fh, '-|', 'cygpath', '-wa', $path) or return $path;
	my $converted = <$fh>;
	close($fh);
	return $path unless(defined $converted);
	$converted =~ s/[\r\n]+\z//;
	return $converted ne '' ? $converted : $path;
}

# Windows file names are not case sensitive.
sub same_path { my ($first, $second) = @_; return lc($first) eq lc($second) ? 1 : 0; }

sub prepare_destination
{
	my ($gamefiles) = @_;
	return $config{prepare_destination}->($gamefiles) if($config{prepare_destination});
	make_path($gamefiles) unless(-d $gamefiles);
	return -d $gamefiles ? 1 : 0;
}

# Programs get the execute bit (the old install did this with find ... chmod +x); the hook then restores the ACLs
# of the home for the service account, execution, FTP and customer file management.
sub apply_permissions
{
	my ($management_home, $gamefiles, $exec_path) = @_;
	File::Find::find({ no_chdir => 1, wanted => sub { chmod(0755, $File::Find::name) if(-f $File::Find::name && $File::Find::name =~ /\.(?:exe|bat|cmd|com)\z/i); } }, $gamefiles);
	return $config{apply_permissions}->($management_home, $gamefiles, $exec_path) if($config{apply_permissions});
	return 1;
}

# Only the files the XML lists (lock_files). Never every executable.
sub unlock_files
{
	my ($gamefiles, $text) = @_;
	return $config{unlock_files}->($gamefiles, $text) if($config{unlock_files});
	return 1;
}

sub lock_files
{
	my ($gamefiles, $text) = @_;
	return $config{lock_files}->($gamefiles, $text) if($config{lock_files});
	return 1;
}

# True when $pid is still the process we started: its command line holds $marker (Cygwin has /proc).
sub child_matches
{
	my ($pid, $marker) = @_;
	return 0 unless($pid && $pid > 1 && defined $marker && $marker ne '');
	open(my $fh, '<', "/proc/$pid/cmdline") or return 0;
	local $/;
	my $command = <$fh>;
	close($fh);
	return (defined $command && index($command, $marker) >= 0) ? 1 : 0;
}

# Cygwin signals reach Cygwin processes of the group; native Windows programs that a script started are ended with
# taskkill /T (the process and its children). A game server is never in this group.
sub terminate_tree
{
	my ($pid) = @_;
	return unless($pid && $pid > 1);
	my $winpid = windows_pid($pid);
	kill('TERM', -$pid);
	kill('TERM', $pid);
	for(1 .. 50)
	{
		waitpid($pid, POSIX::WNOHANG());
		return unless(kill(0, -$pid) || kill(0, $pid));
		select(undef, undef, undef, 0.1);
	}
	system('taskkill', '/PID', $winpid, '/T', '/F') if($winpid);
	kill('KILL', -$pid);
	kill('KILL', $pid);
	waitpid($pid, 0);
}

sub windows_pid
{
	my ($pid) = @_;
	open(my $fh, '<', "/proc/$pid/winpid") or return '';
	my $winpid = <$fh>;
	close($fh);
	return (defined $winpid && $winpid =~ /^(\d+)/) ? $1 : '';
}

1;
