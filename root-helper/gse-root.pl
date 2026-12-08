#!/usr/bin/perl
# gse-root (Windows): the only thing the GSE agent may do with administrator rights. It runs as the
# GSE-Root service (LocalSystem) and answers requests on a local socket that only the agent's account
# may use. It does a fixed list of jobs and checks every argument, because anything running as the
# agent's account (a customer's mod included) can send requests too. The same jobs as gse-root on Linux.
#
# Installed by root-helper/install-root-helper.sh into /root-helper (C:\GSE\Agent\root-helper), which
# only Administrators and SYSTEM may change. Settings: /root-helper/gse-root.conf.
#
# Requests: one line, the job and its arguments separated by tabs. Reply: "<code>\t<text>".
#   lock PATH            make a game file unchangeable for the agent's account (owner Administrators, deny
#                        write, change permissions and take ownership; read and run stay allowed)
#   unlock PATH          undo lock (the file inherits its folder's permissions again, owner the agent's account)
#   fix-home PATH [isolate]   give a game server folder its permissions: SYSTEM, Administrators and the agent's
#                        account full control; isolate also removes inheritance and the broad groups
#   reboot               restart the machine in 10 seconds (at most once an hour)
#
# PATH is a Cygwin path inside a game server folder: <home_root>/<server id>[/...]. Codes: 0 done,
# 2 refused (bad arguments), 3 too soon (reboot), 1 the job itself failed.
use strict;
use warnings;
use Socket;
use Cwd ();
use POSIX ();

use constant HELPER_DIR   => '/root-helper';
use constant SOCKET_PATH  => HELPER_DIR . '/run/gse-root.sock';
use constant REBOOT_STAMP => HELPER_DIR . '/run/last-reboot';
use constant REBOOT_GAP   => 3600;
use constant LOCK_DENY    => '(WD,AD,WEA,WA,WDAC,WO)';
use constant SID_SYSTEM   => '*S-1-5-18';
use constant SID_ADMINS   => '*S-1-5-32-544';
# Everyone, Authenticated Users, Users, Guests
use constant BROAD_GROUPS => ('*S-1-1-0', '*S-1-5-11', '*S-1-5-32-545', '*S-1-5-32-546');

our %CONF;

sub load_conf {
	my ($file) = @_;
	my %c;
	open(my $fh, '<', $file) or die "no $file\n";
	while (my $line = <$fh>) {
		next if $line =~ /^\s*(#|$)/;
		my ($k, $v) = $line =~ /^\s*(\w+)\s*=\s*(.*?)\s*$/ or next;
		$c{agent_user} = $1 if $k eq 'agent_user' && $v =~ /^([A-Za-z0-9_.-]{1,64})$/;
		$c{home_root}  = $1 if $k eq 'home_root'  && $v =~ m{^(/[^\0\n]+?)/*$};
	}
	close $fh;
	die "agent_user is not set in $file\n" unless $c{agent_user};
	die "home_root is not set in $file\n"  unless $c{home_root};
	return %c;
}

# A path inside a game server folder: <home_root>/<id> or below it. No .., no links or junctions anywhere
# on the way (the real path must be the path asked for). Returns the Cygwin path or dies "refused: ...".
sub game_path {
	my ($path, $want_home) = @_;
	die "refused: a path is required\n" unless defined $path && $path ne '';
	die "refused: the path must be absolute\n" unless $path =~ m{^/};
	die "refused: the path has control characters\n" if $path =~ /[\x00-\x1F\x7F]/;
	die "refused: the path has .. or . parts\n" if $path =~ m{(^|/)\.\.?(/|$)};
	$path =~ s{/+$}{};
	$path =~ s{//+}{/}g;
	my $root = $CONF{home_root};
	my $re = $want_home ? qr{^\Q$root\E/(\d+)$} : qr{^\Q$root\E/(\d+)(/.+)?$};
	die "refused: $path is not " . ($want_home ? 'a game server folder' : 'inside a game server folder') . "\n" unless $path =~ $re;
	die "refused: $path does not exist\n" unless -e $path;
	my $real = Cwd::realpath($path);
	die "refused: $path goes through a link\n" unless defined $real && $real eq $path;
	return $path;
}

sub windows_path {
	my ($path) = @_;
	open(my $fh, '-|', '/usr/bin/cygpath', '-wa', $path) or die "cygpath failed\n";
	my $w = <$fh>;
	close $fh;
	die "cygpath failed for $path\n" unless defined $w;
	$w =~ s/[\r\n]+$//;
	die "cygpath gave an unexpected path for $path\n" unless $w =~ /^[A-Za-z]:\\[^\0\n]*$/;
	return $w;
}

sub run_quiet {
	my (@cmd) = @_;
	my $pid = fork() // return 1;
	if (!$pid) {
		open(STDOUT, '>', '/dev/null'); open(STDERR, '>&', \*STDOUT);
		exec { $cmd[0] } @cmd or POSIX::_exit(127);
	}
	waitpid($pid, 0);
	return $? >> 8;
}

sub icacls  { return run_quiet('/cygdrive/c/Windows/System32/icacls.exe', @_); }
sub takeown { return run_quiet('/cygdrive/c/Windows/System32/takeown.exe', @_); }

# The icacls runs of each job, as argument lists (also used by the tests).
# Files the agent writes carry Cygwin's own entries, owned by the agent's account, which even SYSTEM may not change:
# each job takes ownership first (takeown uses SYSTEM's take-ownership right), then rewrites the entries.
sub lock_commands {
	my ($w, $user) = @_;
	return (['takeown', '/F', $w, '/A'], [$w, '/reset', '/C', '/Q'], [$w, '/setowner', SID_ADMINS, '/C', '/Q'], [$w, '/deny', "$user:" . LOCK_DENY, '/C', '/Q']);
}
sub unlock_commands {
	my ($w, $user) = @_;
	return (['takeown', '/F', $w, '/A'], [$w, '/reset', '/C', '/Q'], [$w, '/setowner', $user, '/C', '/Q']);
}
sub fix_home_commands {
	my ($w, $user, $isolate) = @_;
	my @c = (['takeown', '/F', $w, '/R', '/A', '/D', 'Y'],
		[$w, '/reset', '/T', '/C', '/Q'],
		[$w, '/grant:r', SID_SYSTEM . ':(OI)(CI)F', SID_ADMINS . ':(OI)(CI)F', "$user:(OI)(CI)F", '/C', '/Q']);
	if ($isolate) {
		push @c, [$w, '/inheritance:r', '/C', '/Q'];
		push @c, [$w, '/remove:g', BROAD_GROUPS, '/C', '/Q'];
	}
	return @c;
}

sub run_icacls_list {
	my ($what, @list) = @_;
	my $failed = 0;
	for my $args (@list) {
		my $rc = $args->[0] eq 'takeown' ? takeown(@$args[1 .. $#$args]) : icacls(@$args);
		$failed++ if $rc != 0;
	}
	return $failed ? (1, "$what: $failed command(s) failed") : (0, "$what done");
}

sub job {
	my ($name, @args) = @_;
	$name //= '';
	my $user = $CONF{agent_user};
	if (($name eq 'lock' || $name eq 'unlock') && @args == 1) {
		my $path = game_path($args[0], 0);
		die "refused: $path is not a file\n" unless -f $path;
		my $w = windows_path($path);
		return run_icacls_list("$name $w", $name eq 'lock' ? lock_commands($w, $user) : unlock_commands($w, $user));
	}
	if ($name eq 'fix-home' && (@args == 1 || (@args == 2 && $args[1] eq 'isolate'))) {
		my $path = game_path($args[0], 1);
		die "refused: $path is not a folder\n" unless -d $path;
		my $w = windows_path($path);
		return run_icacls_list("fix-home $w", fix_home_commands($w, $user, @args == 2));
	}
	if ($name eq 'reboot' && !@args) {
		my $last = (stat(REBOOT_STAMP))[9] // 0;
		return (3, 'a reboot was already done in the last hour') if time() - $last < REBOOT_GAP;
		if (open(my $fh, '>', REBOOT_STAMP)) { close $fh; }
		my $rc = run_quiet('/cygdrive/c/Windows/System32/shutdown.exe', '/r', '/t', '10', '/c', 'GSE panel reboot');
		return $rc == 0 ? (0, 'reboot in 10 seconds') : (1, "shutdown failed ($rc)");
	}
	die "refused: unknown job or wrong arguments\n";
}

sub note {
	my ($text) = @_;
	$text =~ s/[\x00-\x1F\x7F]/?/g;
	if (open(my $fh, '>>', HELPER_DIR . '/run/gse-root.log')) {
		print $fh POSIX::strftime('%Y-%m-%d %H:%M:%S ', localtime()), substr($text, 0, 400), "\n";
		close $fh;
	}
}

# One request line -> reply line. Errors from the checks come back as code 2.
sub handle_line {
	my ($line) = @_;
	$line =~ s/\r?\n\z//;
	return "2\trequest too long" if length($line) > 4096;
	my @parts = split /\t/, $line, -1;
	my ($code, $text) = eval { job(@parts) };
	if ($@) {
		(my $err = $@) =~ s/\s+\z//;
		($code, $text) = $err =~ /^refused: (.*)/s ? (2, $1) : (1, $err);
	}
	note(($code == 0 ? 'done' : $code == 2 ? 'refused' : 'failed') . ": " . join(' ', @parts) . " -> $text");
	$text =~ s/[\t\r\n]/ /g;
	return "$code\t$text";
}

sub serve {
	%CONF = load_conf(HELPER_DIR . '/gse-root.conf');
	my $uid = (getpwnam($CONF{agent_user}))[2];
	die "unknown account $CONF{agent_user}\n" unless defined $uid;
	unlink SOCKET_PATH;
	socket(my $srv, PF_UNIX, SOCK_STREAM, 0) or die "socket: $!\n";
	bind($srv, sockaddr_un(SOCKET_PATH)) or die "bind: $!\n";
	# Who may read the socket file decides who can connect (Cygwin keeps the connection secret in it): SYSTEM,
	# Administrators and the agent's account. SO_PEERCRED below checks the account again.
	my $ws = windows_path(SOCKET_PATH);
	icacls($ws, '/inheritance:r', '/C', '/Q');
	icacls($ws, '/grant:r', SID_SYSTEM . ':F', SID_ADMINS . ':F', "$CONF{agent_user}:R", '/C', '/Q');
	listen($srv, 16) or die "listen: $!\n";
	$SIG{CHLD} = 'IGNORE';
	note("started; agent account $CONF{agent_user} (uid $uid)");
	while (accept(my $client, $srv)) {
		my $pid = fork();
		if (defined $pid && $pid == 0) {
			close $srv;
			my $cred = getsockopt($client, SOL_SOCKET, SO_PEERCRED);
			my ($peer_pid, $peer_uid) = defined $cred ? unpack('l L', $cred) : (0, -1);
			if (!defined $peer_uid || $peer_uid != $uid) {
				note("refused: connection from uid " . ($peer_uid // '?') . " (pid $peer_pid)");
				print $client "2\tonly $CONF{agent_user} may use gse-root\n";
				POSIX::_exit(0);
			}
			my $line = <$client>;
			print $client handle_line(defined $line ? $line : ''), "\n";
			close $client;
			POSIX::_exit(0);
		}
		close $client;
	}
	die "accept: $!\n";
}

serve() unless caller;
1;
