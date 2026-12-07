#!/usr/bin/perl
BEGIN { $ENV{PATH} = "/usr/bin:/bin:" . ($ENV{PATH} || ""); }
#
# GSE - Game Server Engine
# Copyright (C) 2008 - 2014 The GSP Development Team
#
#
#
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License
# as published by the Free Software Foundation; either version 2
# of the License, or any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program; if not, write to the Free Software
# Foundation, Inc., 59 Temple Place - Suite 330, Boston, MA  02111-1307, USA.
#

use warnings;
use strict;

use Cwd qw(getcwd abs_path);	 # Fast way to get the current directory
use FindBin qw($Bin);
use lib $Bin;
use FindBin;
use lib $FindBin::Bin;
use GameManager;
use GameManagerWin;   # start/stop/monitor per docs/server-lifecycle.md

# The Windows service (cygrunsrv -p /bin/bash -a agent_service_wrapper.sh) is launched
# without a login shell, so /etc/profile never runs and PATH is whatever the Windows
# service environment provides (typically just system32/etc, with no Cygwin bin dirs).
# Every `cygpath`/`screen`/`tasklist` backtick call below relies on PATH already
# containing those Cygwin bin directories. Without this, cygpath silently returns "",
# which previously produced a screen command with an empty batch path (cmd.exe /c "").
# Prepend the install's own bin directories so these calls resolve regardless of how
# the agent was launched.
{
	my $install_root = abs_path("$Bin/..");
	if(defined($install_root) && $install_root ne "")
	{
		my @bin_dirs = grep { -d $_ } ("$install_root/bin", "$install_root/usr/bin", "$install_root/usr/sbin");
		$ENV{PATH} = join(":", @bin_dirs, ($ENV{PATH} || "")) if(@bin_dirs);
	}
}
use Frontier::Daemon::GSP::Forking;	# Forking XML-RPC server
use File::Copy;				   # Simple file copy functions
use File::Copy::Recursive
  qw(fcopy rcopy dircopy fmove rmove dirmove pathempty pathrmdir)
  ;							   # Used to copy whole directories
use File::Basename; # Used to get the file name or the directory name from a given path
use Crypt::XXTEA;	# Encryption between webpages and agent.
use Cfg::Config;	 # Config file
use Cfg::Preferences;   # Preferences file
use Fcntl qw(:flock O_WRONLY O_CREAT O_EXCL);  # LOCK_* for file locking, O_* for safe log files
use LWP::UserAgent; # Used for fetching URLs
use MIME::Base64;	# Used to ensure data travelling right through the network.
use Getopt::Long;	# Used for command line params.
use Path::Class::File;	# Used to handle files and directories.
use File::Glob qw(bsd_glob GLOB_NOSORT GLOB_NOCASE GLOB_QUOTE);
use File::Path qw(mkpath);
use Archive::Extract;	 # Used to handle archived files.
use File::Find;
use Schedule::Cron; # Used for scheduling tasks
use JSON::PP;
use Digest::SHA qw(hmac_sha256_hex);
use Sys::Hostname qw(hostname);
use File::Spec;
use POSIX ();
use GSE::HomeAcl qw(plan_for_home);
use GSE::FileLock qw(lock_icacls_commands icacls_blocking_denies);
use GSE::FastDlSync ();  # FastDL staging folder and rsync push (same file as the Linux agent)
use GSE::Diagnose ();    # read-only home check, shared with the Linux agent
use GSE::DiagnoseWin ();  # the Windows part of it
use GSE::LockList qw(build_lock_list save_lock_list load_lock_list);
use GSE::Installation ();        # native rsync install, contract v2 (same file as the Linux agent)
use GSE::InstallationAdapter (); # the Windows half of it: ACLs, locks, process termination
use GSE::FtpAccounts qw(ftp_account_command);
use GSE::Container::Runtime;
use GSE::Resource::InventoryWin qw(collect_windows_inventory); # read-only hardware inventory (Phase 2)

# Compression tools
use IO::Compress::Bzip2 qw(bzip2 $Bzip2Error); # Used to compress files to bz2.
use Compress::Zlib; # Used to compress file download buffers to zlib.
use Archive::Tar; # Used to create tar, tgz or tbz archives.
use Archive::Zip qw( :ERROR_CODES :CONSTANTS ); # Used to create zip archives.

# Current location of the agent.
use constant AGENT_RUN_DIR => getcwd();

# Load our config file values
use constant AGENT_KEY	  => $Cfg::Config{key};
use constant AGENT_IP	   => $Cfg::Config{listen_ip};
# One fixed log name on every agent, Linux and Windows alike: the panel reads ./agent_core.log. It is not a setting.
use constant AGENT_LOG_FILE => AGENT_RUN_DIR . '/agent_core.log';
use constant AGENT_PORT	 => $Cfg::Config{listen_port};
# The release tag is written to release_version.txt by the update helper.
# Cfg/Config.pm is per-install and is not replaced by updates, so it is only a fallback.
use constant AGENT_VERSION => do {
	my $vf = AGENT_RUN_DIR . '/release_version.txt';
	my $v = '';
	if (open(my $vfh, '<', $vf)) { local $/; $v = <$vfh>; $v = '' unless defined $v; close($vfh); $v =~ s/\s+//g; }
	$v ne '' ? $v : $Cfg::Config{version};
};
use constant AGENT_PROTOCOL_VERSION => 1;
use constant STEAM_DL_LIMIT => $Cfg::Config{steam_dl_limit};
use constant SCREEN_LOG_LOCAL  => $Cfg::Preferences{screen_log_local};
use constant DELETE_LOGS_AFTER  => $Cfg::Preferences{delete_logs_after};
use constant WINDOWS_HOME_ACL_ISOLATION =>
  defined($Cfg::Preferences{windows_home_acl_isolation}) ? $Cfg::Preferences{windows_home_acl_isolation} : 1;
use constant CONTAINER_RUNTIME_ENABLED =>
  defined($Cfg::Preferences{container_runtime_enabled}) && $Cfg::Preferences{container_runtime_enabled} eq "1" ? 1 : 0;
use constant CONTAINER_RUNTIME =>
  defined($Cfg::Preferences{container_runtime}) && $Cfg::Preferences{container_runtime} ne "" ? $Cfg::Preferences{container_runtime} : "docker";
use constant CONTAINER_RUNTIME_DOCKER_BINARY =>
  defined($Cfg::Preferences{container_runtime_docker_binary}) && $Cfg::Preferences{container_runtime_docker_binary} ne "" ? $Cfg::Preferences{container_runtime_docker_binary} : "docker";
use constant CONTAINER_DATA_ROOT =>
  defined($Cfg::Preferences{container_data_root}) && $Cfg::Preferences{container_data_root} ne "" ? $Cfg::Preferences{container_data_root} : File::Spec->catdir(AGENT_RUN_DIR, "containers");
use constant AGENT_PID_FILE =>
  Path::Class::File->new(AGENT_RUN_DIR, 'agent_core.pid');
use constant AGENT_RSYNC_GENERIC_LOG =>
  Path::Class::File->new(AGENT_RUN_DIR, 'rsync_update_generic.log');
use constant STEAM_LICENSE_OK => "Accept";
use constant STEAM_LICENSE	=> $Cfg::Config{steam_license};
use constant MANUAL_TMP_DIR   => Path::Class::Dir->new(AGENT_RUN_DIR, 'tmp');
use constant SHARED_GAME_TMP_DIR   => Path::Class::Dir->new(AGENT_RUN_DIR, 'shared');
use constant STEAMCMD_CLIENT_DIR => Path::Class::Dir->new(AGENT_RUN_DIR, 'steamcmd');
use constant STEAMCMD_CLIENT_BIN =>
  Path::Class::File->new(STEAMCMD_CLIENT_DIR, 'steamcmd.exe');
use constant SCREEN_LOGS_DIR =>
  Path::Class::Dir->new(AGENT_RUN_DIR, 'screenlogs');
# Install root: the agent may run from AgentScripts (Windows) or from the install folder (Linux).
use constant WD_ROOT_DIR => (AGENT_RUN_DIR =~ m{[/\\]AgentScripts/?$}i) ? Path::Class::Dir->new(AGENT_RUN_DIR)->parent : Path::Class::Dir->new(AGENT_RUN_DIR);
# Windows path of this install's root, the Cygwin root (C:\GSE\Agent for the default install).
# Game homes, backups and the start/stop scripts are found from it, so a second agent
# installed in another folder never touches the first agent's servers.
use constant AGENT_ROOT_WIN => do {
	my $w = ($^O eq 'cygwin') ? eval { Cygwin::posix_to_win_path(WD_ROOT_DIR->stringify) } : undef;
	(defined $w && $w ne '') ? ($w =~ s/[\\\/]+$//r) : 'C:\\GSE\\Agent';
};
use constant GAME_HOMES_WIN => AGENT_ROOT_WIN . '\\home\\gameserver';
use constant GAME_STARTUP_DIR =>
  Path::Class::Dir->new(AGENT_RUN_DIR, 'startups');
use constant SERVER_RUNTIME_DIR =>
	Path::Class::Dir->new(AGENT_RUN_DIR, 'runtime_status');
use constant AGENT_EVENTS_DIR =>
	Path::Class::Dir->new(AGENT_RUN_DIR, 'events');
use constant AGENT_EVENT_QUEUE_FILE =>
	Path::Class::File->new(AGENT_EVENTS_DIR, 'pending-events.jsonl');
use constant AGENT_UPDATE_STATE_FILE =>
	Path::Class::File->new(AGENT_RUN_DIR, 'agent_core_update_state.json');
use constant AGENT_UPDATE_REQUEST_FILE =>
	Path::Class::File->new(AGENT_RUN_DIR, 'agent_core_update_request.json');
use constant AGENT_UPDATE_LOG_FILE =>
	Path::Class::File->new(AGENT_RUN_DIR, 'agent_core_update.log');
use constant SCREENRC_FILE =>
  Path::Class::File->new(AGENT_RUN_DIR, 'screen_config');
use constant SCREENRC_FILE_BK =>
  Path::Class::File->new(AGENT_RUN_DIR, 'screen_config_bk');
use constant SCREEN_TYPE_HOME   => "HOME";
use constant SCREEN_TYPE_UPDATE => "UPDATE";
use constant FD_DIR => Path::Class::Dir->new(AGENT_RUN_DIR, 'FastDownload');
use constant FD_ALIASES_DIR => Path::Class::Dir->new(FD_DIR, 'aliases');
use constant FD_PID_FILE => Path::Class::File->new(FD_DIR, 'fd.pid');
use constant SCHED_PID => Path::Class::File->new(AGENT_RUN_DIR, 'scheduler.pid');
use constant SCHED_TASKS => Path::Class::File->new(AGENT_RUN_DIR, 'scheduler.tasks');
use constant SCHED_LOG_FILE => Path::Class::File->new(AGENT_RUN_DIR, 'scheduler.log');
use constant USER_RUNNING_SCRIPT => getlogin || getpwuid($<) || "gameserver";

my $no_startups	= 0;
my $clear_startups = 0;
my $pidfile_arg = "";
our $log_std_out = 0;

GetOptions(
		   'no-startups'	=> \$no_startups,
		   'clear-startups' => \$clear_startups,
		   'pidfile=s' => \$pidfile_arg,
		   'log-stdout'	 => \$log_std_out
		  );

# Starting the agent as root user is not supported anymore.
if ($< == 0)
{
	print "ERROR: You are trying to start the agent as root user.";
	print "This is not currently supported. If you wish to start the";
	print "you need to create a normal user account for it.";
	exit 1;
}

### Logger function.
### @param line the line that is put to the log file.
sub logger
{
	my $logcmd	 = $_[0];
	my $also_print = 0;

	if (@_ == 2)
	{
		($also_print) = $_[1];
	}

	$logcmd = localtime() . " $logcmd\n";

	if ($log_std_out == 1)
	{
		print "$logcmd";
		return;
	}
	if ($also_print == 1)
	{
		print "$logcmd";
	}

	open(LOGFILE, '>>', AGENT_LOG_FILE)
	  or die("Can't open " . AGENT_LOG_FILE . " - $!");
	flock(LOGFILE, LOCK_EX) or die("Failed to lock log file.");
	seek(LOGFILE, 0, 2) or die("Failed to seek to end of file.");
	print LOGFILE "$logcmd" or die("Failed to write to log file.");
	flock(LOGFILE, LOCK_UN) or die("Failed to unlock log file.");
	close(LOGFILE) or die("Failed to close log file.");
}

sub agent_event_panel_url
{
	return $Cfg::Config{agent_event_url} if(defined($Cfg::Config{agent_event_url}) && $Cfg::Config{agent_event_url} ne "");
	if(defined($Cfg::Config{web_api_url}) && $Cfg::Config{web_api_url} ne "")
	{
		my $url = $Cfg::Config{web_api_url};
		$url =~ s/api\.php(?:\?.*)?$/agent_event_receiver.php/;
		return $url if($url =~ /agent_event_receiver\.php$/);
		$url =~ s/\/+$//;
		return "$url/agent_event_receiver.php";
	}
	return "";
}

sub agent_event_remote_server_id
{
	return $Cfg::Config{remote_server_id} if(defined($Cfg::Config{remote_server_id}) && $Cfg::Config{remote_server_id} =~ /^\d+$/);
	return $Cfg::Config{agent_remote_server_id} if(defined($Cfg::Config{agent_remote_server_id}) && $Cfg::Config{agent_remote_server_id} =~ /^\d+$/);
	return "";
}

sub prepare_server_content_runtime_without_decrypt
{
	my ($home_path) = @_;
	return if(!defined($home_path) || $home_path eq "");
	foreach my $dir (
		game_content_dir($home_path) . "",
		game_content_dir($home_path) . "/hooks",
		game_content_dir($home_path) . "/generated",
		game_content_dir($home_path) . "/runtime"
	)
	{
		mkpath($dir) if(!-d $dir);
	}
	my $pid_file = game_content_dir($home_path) . "/runtime/server_content.pids";
	if(!-e $pid_file && open(my $fh, '>', $pid_file))
	{
		close($fh);
	}
}

sub append_server_content_pid_without_decrypt
{
	my ($pid_file, $pid, $role, $label) = @_;
	return unless(defined($pid_file) && $pid_file ne "" && defined($pid) && $pid =~ /^\d+$/);
	$role = "app" unless(defined($role) && $role =~ /^(watchdog|app|main_server)$/i);
	$label = "" unless(defined($label));
	if(open(my $fh, '>>', $pid_file))
	{
		print $fh "$role $pid $label\n";
		close($fh);
	}
}

sub import_legacy_also_run_pids_without_decrypt
{
	my ($home_path) = @_;
	return if(!defined($home_path) || $home_path eq "");
	prepare_server_content_runtime_without_decrypt($home_path);
	my $pid_file = game_content_dir($home_path) . "/runtime/server_content.pids";
	my %seen;
	foreach my $legacy_pid_file ("$home_path/_alsoRun.pid", bsd_glob("$home_path/*/_alsoRun.pid"))
	{
		next if(!defined($legacy_pid_file) || $legacy_pid_file eq "" || !-f $legacy_pid_file);
		if(open(my $in, '<', $legacy_pid_file))
		{
			while(my $line = <$in>)
			{
				chomp($line);
				my ($pid) = $line =~ /(\d{2,})/;
				next unless(defined($pid) && !$seen{$pid});
				$seen{$pid} = 1;
				append_server_content_pid_without_decrypt($pid_file, $pid, "app", "legacy_alsoRun");
			}
			close($in);
		}
	}
}

sub cleanup_server_content_pid_group_without_decrypt
{
	my ($pid_file, $wanted_role) = @_;
	return if(!-f $pid_file);
	my @remaining;
	my %killed;
	my $in;
	if(!open($in, '<', $pid_file))
	{
		logger "Could not read server content PID file $pid_file: $!";
		return;
	}
	while(my $line = <$in>)
	{
		chomp($line);
		my $original = $line;
		$line =~ s/^\s+|\s+$//g;
		next if($line eq "");
		my ($pid) = $line =~ /(?:^|[^\d])(\d{2,})(?:[^\d]|$)/;
		my $role = ($line =~ /watchdog/i) ? "watchdog" : "app";
		$role = "main_server" if($line =~ /main[_-]?server/i);
		if(defined($pid) && $role eq $wanted_role)
		{
			next if($killed{$pid});
			$killed{$pid} = 1;
			logger "Stopping server-content $role PID $pid from $pid_file.";
			system("cmd /C taskkill /F /T /PID $pid >nul 2>&1");
			next;
		}
		push(@remaining, $original);
	}
	close($in);
	if(open(my $out, '>', $pid_file))
	{
		foreach my $line (@remaining)
		{
			print $out "$line\n";
		}
		close($out);
	}
}

sub cleanup_server_content_hooks_without_decrypt
{
	my ($home_path) = @_;
	return if(!defined($home_path) || $home_path eq "");
	import_legacy_also_run_pids_without_decrypt($home_path);
	my $pid_file = game_content_dir($home_path) . "/runtime/server_content.pids";
	cleanup_server_content_pid_group_without_decrypt($pid_file, "watchdog");
	cleanup_server_content_pid_group_without_decrypt($pid_file, "app");
}

sub new_correlation_id
{
	return time() . "-" . $$ . "-" . int(rand(1000000000));
}

sub new_agent_event_uuid
{
	return "agent-" . new_correlation_id();
}

sub build_agent_event
{
	my ($event_type, $severity, $fields) = @_;
	$fields = {} unless(ref($fields) eq 'HASH');
	my %event = %$fields;
	$event{event_uuid} ||= new_agent_event_uuid();
	$event{timestamp_utc} ||= gmtime() . " UTC";
	$event{event_type} = $event_type;
	$event{severity} = $severity;
	$event{source} = "agent";
	$event{agent_os} ||= "Windows";
	$event{agent_hostname} ||= hostname();
	$event{remote_server_id} ||= agent_event_remote_server_id();
	$event{correlation_id} ||= new_correlation_id();
	foreach my $secret_key (qw(password control_password steam_password encryption_key database_password envVars environment_variables))
	{
		delete $event{$secret_key};
	}
	return \%event;
}

sub agent_event_json
{
	my ($event) = @_;
	return JSON::PP->new->ascii->canonical->encode($event);
}

# Returns 1 when the event needs no more sending (the panel took it, or refused it for good), 0 to keep it queued.
sub send_agent_event
{
	my ($event) = @_;
	my $url = agent_event_panel_url();
	my $remote_server_id = agent_event_remote_server_id();
	return 0 if($url eq "" || $remote_server_id eq "" || AGENT_KEY eq "");
	my $body = agent_event_json($event);
	my $timestamp = time();
	my $signature = "sha256=" . hmac_sha256_hex($timestamp . "." . $body, AGENT_KEY);
	my $ua = LWP::UserAgent->new(timeout => 5, ssl_opts => { verify_hostname => 0, SSL_verify_mode => 0x00 });
	my $response = $ua->post($url,
		'Content-Type' => 'application/json',
		'X-GSP-Agent-Id' => $remote_server_id,
		'X-GSP-Agent-Timestamp' => $timestamp,
		'X-GSP-Agent-Signature' => $signature,
		Content => $body
	);
	return 1 if($response && $response->is_success);
	# HTTP 400: the panel refuses this event itself (a type or field it does not accept). Sending it
	# again cannot help, so it is logged and dropped instead of staying in the queue for ever.
	if($response && $response->code == 400)
	{
		logger "The panel refused agent event " . ($event->{event_type} // '') . ": " . $response->decoded_content;
		return 1;
	}
	return 0;
}

sub append_agent_event_queue
{
	my ($event) = @_;
	mkpath(AGENT_EVENTS_DIR) unless(-d AGENT_EVENTS_DIR);
	if(open(EVENTQ, '>>', AGENT_EVENT_QUEUE_FILE))
	{
		flock(EVENTQ, LOCK_EX);
		print EVENTQ agent_event_json($event) . "\n";
		flock(EVENTQ, LOCK_UN);
		close(EVENTQ);
	}
	if(-e AGENT_EVENT_QUEUE_FILE && -s AGENT_EVENT_QUEUE_FILE > 1048576)
	{
		rename(AGENT_EVENT_QUEUE_FILE, AGENT_EVENT_QUEUE_FILE . "." . time() . ".old");
	}
}

sub flush_agent_event_queue
{
	return 0 unless(-e AGENT_EVENT_QUEUE_FILE);
	open(EVENTQ, '<', AGENT_EVENT_QUEUE_FILE) or return 0;
	my @lines = <EVENTQ>;
	close(EVENTQ);
	my @remaining;
	my $delivered = 0;
	foreach my $line (@lines)
	{
		chomp($line);
		next if($line eq "");
		my $event = eval { JSON::PP->new->decode($line) };
		if($@ || ref($event) ne 'HASH')
		{
			next;
		}
		if(send_agent_event($event))
		{
			$delivered++;
		}
		else
		{
			push(@remaining, $line);
		}
	}
	if(open(EVENTQ, '>', AGENT_EVENT_QUEUE_FILE))
	{
		flock(EVENTQ, LOCK_EX);
		print EVENTQ join("\n", @remaining) . (@remaining ? "\n" : "");
		flock(EVENTQ, LOCK_UN);
		close(EVENTQ);
	}
	return $delivered;
}

sub queue_agent_event
{
	my ($event_type, $severity, $fields) = @_;
	my $event = build_agent_event($event_type, $severity, $fields);
	if(send_agent_event($event))
	{
		flush_agent_event_queue();
		return 1;
	}
	append_agent_event_queue($event);
	return 0;
}

# If for some reason the screenrc file doesn't exist, restore it from the backup copy
# I've seen this happen a few times
if (! -e SCREENRC_FILE)
{
	copy(SCREENRC_FILE_BK,SCREENRC_FILE);
}

# Check the screen logs folder
if (!-d SCREEN_LOGS_DIR && !mkdir SCREEN_LOGS_DIR)
{
	logger "Could not create " . SCREEN_LOGS_DIR . " directory $!.", 1;
	exit -1;
}

# Check the global shared games folder
if (!-d SHARED_GAME_TMP_DIR && !mkdir SHARED_GAME_TMP_DIR)
{
	logger "Could not create " . SHARED_GAME_TMP_DIR . " directory $!.", 1;
	exit -1;
}

# Rotate the log file
if (-e AGENT_LOG_FILE)
{
	if (-e AGENT_LOG_FILE . ".bak")
	{
		unlink(AGENT_LOG_FILE . ".bak");
	}
	logger "Rotating log file";
	move(AGENT_LOG_FILE, AGENT_LOG_FILE . ".bak");
	logger "New log file created";
}

logger "User running agent script is: " . USER_RUNNING_SCRIPT;

# create the directory for startup flags
if (!-e GAME_STARTUP_DIR)
{
	logger "Creating the startups directory " . GAME_STARTUP_DIR . "";
	if (!mkdir GAME_STARTUP_DIR)
	{
		my $message =
			"Failed to create the "
		  . GAME_STARTUP_DIR
		  . " directory - check permissions. Errno: $!";
		logger $message, 1;
		exit 1;
	}
}

if (!-d SERVER_RUNTIME_DIR && !mkdir SERVER_RUNTIME_DIR)
{
	logger "Could not create " . SERVER_RUNTIME_DIR . " directory $!.", 1;
	exit -1;
}

elsif ($clear_startups)
{
	opendir(STARTUPDIR, GAME_STARTUP_DIR);
	while (my $startup_file = readdir(STARTUPDIR))
	{

		# Skip . and ..
		next if $startup_file =~ /^\./;
		$startup_file = Path::Class::File->new(GAME_STARTUP_DIR, $startup_file);
		logger "Removing " . $startup_file . ".";
		unlink($startup_file);
	}
	closedir(STARTUPDIR);
}
# If the directory already existed check if we need to start some games.
# Servers wanted RUNNING are started (or adopted, if their game is still up) by the game
# monitor's first pass (gm_monitor_all). The old startup flags are not replayed: a stale flag
# would start a server whose wanted state is STOPPED.

# Create the pid file
open(PID, '>', AGENT_PID_FILE)
  or die("Can't write to pid file - " . AGENT_PID_FILE . "\n");
print PID "$$\n";
close(PID);
if(defined($pidfile_arg) && $pidfile_arg ne "")
{
	if(open(my $PIDARG, ">", $pidfile_arg))
	{
		print $PIDARG "$$\n";
		close($PIDARG);
	}
	else
	{
		logger "Cannot write requested pidfile $pidfile_arg: $!";
	}
}

logger "Game Server Engine - Agent started - "
  . AGENT_VERSION
  . " - port "
  . AGENT_PORT
  . " - PID $$", 1;

# Log fatal errors and the final exit status so a crash leaves a trace in the agent log.
my $agent_main_pid = $$;
$SIG{__DIE__} = sub { logger("FATAL: $_[0]"); };
END { logger("Agent process exiting, status $?.") if ($$ == $agent_main_pid); }
# Foreground runs (agent_launch.sh foreground) keep the main process serving requests.
my $foreground = (defined($pidfile_arg) && $pidfile_arg =~ /foreground/i) ? 1 : 0;
GameManagerWin::set_window_style($foreground);
# Stop previous scheduler process if exists
scheduler_stop();
# Create new object with default dispatcher for scheduled tasks
my $cron = new Schedule::Cron( \&scheduler_dispatcher, {
                                        nofork => 1,
                                        loglevel => 0,
                                        log => sub { }
                                       } );

$cron->add_entry( "* * * * * *", \&scheduler_read_tasks );
$cron->add_entry( "* * * * * */5", \&gm_monitor_all );   # 5s checks; adaptive interval inside gm_monitor_all
# Run scheduler
if ($foreground) {
	# Run the scheduler in a child so this process keeps serving requests.
	my $sched_pid = fork();
	if (defined $sched_pid && $sched_pid == 0) { $cron->run( {detach=>0, pid_file=>SCHED_PID} ); exit 0; }
} else {
	$cron->run( {detach=>1, pid_file=>SCHED_PID} );
}

if(-e Path::Class::File->new(FD_DIR, 'Settings.pm'))
{
	require "FastDownload/Settings.pm"; # Settings for Fast Download Daemon.
	if(defined($FastDownload::Settings{autostart_on_agent_startup}) && $FastDownload::Settings{autostart_on_agent_startup} eq "1")
	{
		start_fastdl();
	}
}

# Hands the Windows installation adapter what lives in this file: the run directory, the ACL code and the file-lock code.
# Only the files the XML lists are unlocked, never the whole home. take_ownership works inside the management home only.
GSE::InstallationAdapter::configure(
	run_dir => AGENT_RUN_DIR . '',
	prepare_destination => sub { return check_b4_chdir($_[0]) == 0 ? 1 : 0; },
	apply_permissions => sub { take_ownership($_[0]); return 1; },
	unlock_files => sub { apply_lock_list($_[0], $_[1], "unlock"); return 1; },
	lock_files   => sub { apply_lock_list($_[0], $_[1], "lock"); return 1; },
);

my $d = Frontier::Daemon::GSP::Forking->new(
					 methods => {
							 is_screen_running				=> \&is_screen_running,
							 set_desired					=> \&set_desired,
						 server_status					=> \&server_status,
						 force_stop_server				=> \&force_stop_server,
						 universal_start				=> \&universal_start,
				 cpu_count						=> \&cpu_count,
				 rfile_exists					=> \&rfile_exists,
				 quick_chk						=> \&quick_chk,
				 steam_cmd						=> \&steam_cmd,
				 fetch_steam_version			=> \&fetch_steam_version,
				 installed_steam_version		=> \&installed_steam_version,
				 automatic_steam_update			=> \&automatic_steam_update,
				 get_log						=> \&get_log,
				 stop_server					=> \&stop_server,
				 send_rcon_command				=> \&send_rcon_command,
				 dirlist						=> \&dirlist,
				 dirlistfm						=> \&dirlistfm,
				 readfile						=> \&readfile,
				 writefile						=> \&writefile,
				 rebootnow						=> \&rebootnow,
				 what_os						=> \&what_os,
				 start_file_download			=> \&start_file_download,
				 is_file_download_in_progress	=> \&is_file_download_in_progress,
				 uncompress_file				=> \&uncompress_file,
				 discover_ips					=> \&discover_ips,
				 mon_stats						=> \&mon_stats,
				 status_sample						=> \&status_sample,
				 exec							=> \&exec,
				 clone_home						=> \&clone_home,
				 remove_home					=> \&remove_home,
				 start_rsync_install			=> \&start_rsync_install,
				 start_rsync_install_v2			=> \&start_rsync_install_v2,
				 installation_status			=> \&installation_status,
				 installation_cancel			=> \&installation_cancel,
				 rsync_progress					=> \&rsync_progress,
				 restart_server					=> \&restart_server,
				 sudo_exec						=> \&sudo_exec,
				 master_server_update			=> \&master_server_update,
				 secure_path					=> \&secure_path,
				 get_chattr						=> \&get_chattr,
				 ftp_mgr						=> \&ftp_mgr,
				 compress_files					=> \&compress_files,
				 stop_fastdl					=> \&stop_fastdl,
				 restart_fastdl					=> \&restart_fastdl,
				 fastdl_status					=> \&fastdl_status,
				 fastdl_get_aliases				=> \&fastdl_get_aliases,
				 fastdl_add_alias				=> \&fastdl_add_alias,
				 fastdl_sync					=> \&fastdl_sync,
				 fastdl_del_alias				=> \&fastdl_del_alias,
				 fastdl_get_info				=> \&fastdl_get_info,
				 fastdl_create_config			=> \&fastdl_create_config,
				 agent_restart					=> \&agent_restart,
				 component_update				=> \&component_update,
				 agent_self_update				=> \&agent_self_update,
				 agent_release_update			=> \&agent_release_update,
				 agent_update_status			=> \&agent_update_status,
				 agent_version					=> \&agent_version,
				 diag_capabilities			=> \&diag_capabilities,
				 diag_run					=> \&diag_run,
				 lock_additional_files			=> \&lock_additional_files,
				 diagnose_home					=> \&diagnose_home,
				 agent_resource_snapshot			=> \&agent_resource_snapshot,
				 agent_hardware_inventory			=> \&agent_hardware_inventory,
				 container_capabilities			=> \&container_capabilities,
				 container_create				=> \&container_create,
				 container_inspect				=> \&container_inspect,
				 container_start				=> \&container_start,
				 container_stop					=> \&container_stop,
				 container_restart				=> \&container_restart,
				 container_delete				=> \&container_delete,
				 scheduler_add_task				=> \&scheduler_add_task,
				 scheduler_del_task				=> \&scheduler_del_task,
				 scheduler_list_tasks			=> \&scheduler_list_tasks,
				 scheduler_edit_task			=> \&scheduler_edit_task,
				 get_file_part					=> \&get_file_part,
				 stop_update					=> \&stop_update,
				 shell_action					=> \&shell_action,
				 send_steam_guard_code  		=> \&send_steam_guard_code,
				 steam_workshop					=> \&steam_workshop,
				 get_workshop_mods_info			=> \&get_workshop_mods_info,
				restic_job_start			=> \&restic_job_start,
				restic_job_status			=> \&restic_job_status,
				home_switch_slot			=> \&home_switch_slot
			 },
			 debug	 => 4,
			 LocalPort => AGENT_PORT,
			 LocalAddr => AGENT_IP,
			 ReuseAddr => '1'
) or die "Couldn't start GSE Agent: $!";

sub backup_home_log
{
	my ($home_id, $log_file, $console_log_file) = @_;

	my $home_backup_dir = SCREEN_LOGS_DIR . "/home_id_" . $home_id;

	if( ! -e $home_backup_dir )
	{
		if( ! mkdir $home_backup_dir )
		{
			logger "Can not create a backup directory at $home_backup_dir.";
			return 1;
		}
	}

	my ($sec,$min,$hour,$mday,$mon,$year,$wday,$yday,$isdst) = localtime(time);

	my $backup_file_name =  $mday . $mon . $year . '_' . $hour . 'h' . $min . 'm' . $sec . "s.log";

	my $output_path = $home_backup_dir . "/" . $backup_file_name;

	# Used for deleting log files older than DELETE_LOGS_AFTER
	my @file_list;
	my @find_dirs; # directories to search
	my $now = time(); # get current time
	my $days;
	if((DELETE_LOGS_AFTER =~ /^[+-]?\d+$/) && (DELETE_LOGS_AFTER > 0)){
		$days = DELETE_LOGS_AFTER; # how many days old
	}else{
		$days = 30; # how many days old
	}
	my $seconds_per_day = 60*60*24; # seconds in a day
	my $AGE = $days*$seconds_per_day; # age in seconds
	push (@find_dirs, $home_backup_dir);

	# Create local copy of log file backup in the log_backups folder and current user home directory if SCREEN_LOG_LOCAL = 1
	if(SCREEN_LOG_LOCAL == 1)
	{
		# Create local backups folder
		my $local_log_folder = Path::Class::Dir->new("logs_backup");

		if(!-e $local_log_folder){
			mkdir($local_log_folder);
		}

		# Add full path to @find_dirs so that log files older than DELETE_LOGS_AFTER are deleted
		my $fullpath_to_local_logs = Path::Class::Dir->new(getcwd(), "logs_backup");
		push (@find_dirs, $fullpath_to_local_logs);

		my $log_local = $local_log_folder . "/" . $backup_file_name;

		# Delete the local log file if it already exists
		if(-e $log_local){
			unlink $log_local;
		}

		# If the log file contains UPDATE in the filename, do not allow users to see it since it will contain steam credentials
		# Will return -1 for not existing
		my $isUpdate = index($log_file,SCREEN_TYPE_UPDATE);

		if($isUpdate == -1){
			copy($log_file,$log_local);
		}
	}

	# Delete all files in @find_dirs older than DELETE_LOGS_AFTER days
	find ( sub {
		my $file = $File::Find::name;
		if ( -f $file ) {
			push (@file_list, $file);
		}
	}, @find_dirs);

	# Include the custom console path - and also do a size check on it
	if(defined $console_log_file && $console_log_file ne ""){
		my $path_to_console_file = $console_log_file;
		if( -f $path_to_console_file){
			push (@file_list, $path_to_console_file);

			# Backup and delete this specific file as well if it's over 20MB
			my @stats = stat($path_to_console_file);
			if($stats[7] >= 20971520){
				if(SCREEN_LOG_LOCAL == 1){
					# Copy it to local log folder as well
					my $local_log_folder = Path::Class::Dir->new("logs_backup");
					my $log_local = $local_log_folder . "/" . $backup_file_name . "_console_log";
					copy($path_to_console_file, $log_local);
				}
				# Copy it to the main log folder as well
				move($path_to_console_file,$output_path . "_console_log");
			}
		}
	}

	for my $file (@file_list) {
		if( -f $file ){
			my @stats = stat($file);
			if ($now-$stats[9] > $AGE) {
				unlink $file;
			}
		}
	}

	move($log_file,$output_path);

	return 0;
}

sub create_screen_id
{
	my ($screen_type, $home_id) = @_;
	return sprintf("SCREEN_%s_%09d", $screen_type, $home_id);
}

sub create_screen_cmd
{
	my ($screen_id, $exec_cmd) = @_;
	$exec_cmd = replace_Env_Vars($screen_id, "", "", $exec_cmd);
	return
	  sprintf('screen -d -m -t "%1$s" -c ' . SCREENRC_FILE . ' -S %1$s %2$s',
			  $screen_id, $exec_cmd);

}

sub game_content_dir {
	my ($home_path) = @_;
	my $new = "$home_path/_game_content";
	my $old = "$home_path/_gsp_content";
	return (!-d $new && -d $old) ? $old : $new;
}

sub replace_Env_Vars{
	# This function replaces constants from environment variables set in the XML
	my ($screen_id, $homeid, $homepath, $exec_cmd, $game_key, $management_homepath) = @_;
	# Accept legacy {GSP_*} token names from older panel templates.
	if (defined $exec_cmd) {
		$exec_cmd =~ s/\{GSP_(HOME_[A-Z_]*)\}/"{GAME_$1}"/ge;
		$exec_cmd =~ s/\{GSP_([A-Z_]+)\}/{$1}/g;
	}

	# Handle steam specific replacements
	if(defined $screen_id && $screen_id ne ""){
		my $screen_id_for_txt_update = substr ($screen_id, rindex($screen_id, '_') + 1);
		my $steamInsFile = $screen_id_for_txt_update . "_install.txt";
		my $steamCMDPath = STEAMCMD_CLIENT_DIR;
		my $fullPath = Path::Class::File->new($steamCMDPath, $steamInsFile);

		my $windows_steamCMDPath= clean(`cygpath -wa $steamCMDPath`);
		$windows_steamCMDPath =~ s#/#\\#g;

		# If the install file exists, the game can be auto updated, else it will be ignored by the game for improper syntax
		# To generate the install file, the "Install/Update via Steam" button must be clicked on at least once!
		if(-e $fullPath){
			$exec_cmd =~ s/{STEAM_CMD_DIR}/$windows_steamCMDPath/g;
			$exec_cmd =~ s/{STEAMCMD_INSTALL_FILE}/$steamInsFile/g;
		}
	}

	# Handle home directory replacement
	if(defined $homepath && $homepath ne ""){
		$exec_cmd =~ s/{GAME_HOME_DIR}/$homepath/g;
	}

	# Handle windows directory replacement
	if(defined $homepath && $homepath ne ""){
		my $windows_home_path = clean(`cygpath -wa "$homepath"`);
		$exec_cmd =~ s/{GAME_HOME_DIR_WINDOWS}/$windows_home_path/g;
	}

	# Under the game-key payload contract, legacy HOME variables continue to
	# point at game_root. New management-home variables expose the parent home.
	if(defined $management_homepath && $management_homepath ne ""){
		$exec_cmd =~ s/{MANAGEMENT_HOME_DIR}/$management_homepath/g;
		my $windows_management_home_path = clean(`cygpath -wa "$management_homepath"`);
		$exec_cmd =~ s/{MANAGEMENT_HOME_DIR_WINDOWS}/$windows_management_home_path/g;
	}

	# Handle global game shared directory replacement
	if(defined $game_key && $game_key ne ""){
		my $readable_game_key = lc(substr($game_key, 0, rindex($game_key,"_")));
		my $shared_path = Path::Class::Dir->new(SHARED_GAME_TMP_DIR, $readable_game_key);
		# Create the folder if it doesn't exist
		if (!-d $shared_path && !mkdir $shared_path)
		{
			logger "Could not create " . $shared_path . " directory $!.", 1;
		}

		$exec_cmd =~ s/{GAME_SHARED_DIR}/$shared_path/g;
	}

	return $exec_cmd;
}

# Validates the XML game_key before it can become a game payload directory.
sub validate_game_key_without_decrypt
{
	my ($game_key) = @_;
	return (0, "game_key is required") unless(defined($game_key));
	return (0, "game_key is required") if($game_key eq "");
	return (0, "game_key must not contain leading or trailing whitespace") if($game_key =~ /^\s|\s$/);
	return (0, "game_key must be one path segment") if($game_key =~ m![/\\]!);
	return (0, "game_key must not contain a Windows drive or stream prefix") if($game_key =~ /:/);
	return (0, "game_key must not contain control characters") if($game_key =~ /[\x00-\x1f\x7f]/);
	return (0, "game_key must not contain traversal") if($game_key eq "." || $game_key eq ".." || $game_key =~ /\.\./);
	return (0, "game_key must not end with a dot or space") if($game_key =~ /[. ]$/);

	my $reserved_check = $game_key;
	$reserved_check =~ s/[. ].*$//;
	return (0, "game_key uses a reserved Windows device name")
		if($reserved_check =~ /^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])$/i);

	return (1, "");
}

# Normalizes a path for containment checks without following nonexistent leaf paths.
sub normalize_lifecycle_path_for_compare_without_decrypt
{
	my ($path) = @_;
	$path = "" unless(defined($path));
	$path = File::Spec->canonpath($path);
	$path =~ s/\\/\//g;
	$path =~ s{^/cygdrive/([A-Za-z])(?=/|\z)}{lc($1).":"}e;
	$path =~ s{/+}{/}g;
	$path =~ s{/\z}{};
	return lc($path);
}

# Returns true only when the resolved child path stays beneath the parent path.
sub lifecycle_path_is_inside_without_decrypt
{
	my ($parent, $child) = @_;
	my $parent_norm = normalize_lifecycle_path_for_compare_without_decrypt($parent);
	my $child_norm = normalize_lifecycle_path_for_compare_without_decrypt($child);
	return 0 if($parent_norm eq "" || $child_norm eq "");
	return 1 if($child_norm eq $parent_norm);
	return index($child_norm, "$parent_norm/") == 0 ? 1 : 0;
}

# Resolves the game root, management_home/gamefiles, after checking the game key. Refuses a game root
# that escapes the home, including an existing symlinked gamefiles folder that points elsewhere.
sub resolve_game_payload_root_without_decrypt
{
	my ($management_home, $game_key) = @_;
	my ($valid, $message) = validate_game_key_without_decrypt($game_key);
	return (undef, $message) unless($valid);
	return (undef, "management_home is required") unless(defined($management_home) && $management_home ne "");

	my $management_abs = abs_path($management_home);
	return (undef, "management_home does not exist: $management_home") unless(defined($management_abs) && $management_abs ne "");

	my $candidate = File::Spec->catdir($management_abs, "gamefiles");
	my $candidate_compare = -e $candidate ? abs_path($candidate) : File::Spec->rel2abs($candidate);
	$candidate_compare = File::Spec->canonpath($candidate) unless(defined($candidate_compare) && $candidate_compare ne "");
	return (undef, "game_key escapes management_home") unless(lifecycle_path_is_inside_without_decrypt($management_abs, $candidate_compare));

	return ($candidate, "");
}

# Temporary compatibility for existing install/update RPCs: later Panel phases
# must send game_key so the agent can resolve the payload root from management_home.
sub resolve_payload_root_for_current_rpc_without_decrypt
{
	my ($management_home, $game_key, $operation) = @_;
	if(defined($game_key) && $game_key ne "")
	{
		return resolve_game_payload_root_without_decrypt($management_home, $game_key);
	}
	$operation = "RPC" unless(defined($operation) && $operation ne "");
	logger "$operation did not provide game_key; using supplied path as the payload root for temporary Panel compatibility.";
	return ($management_home, "");
}

sub encode_list
{
	my $encoded_content = '';
	if(@_)
	{
		foreach my $line (@_)
		{
			$encoded_content .= encode_base64($line, "") . '\n';
		}
	}
	return $encoded_content;
}

sub decrypt_param
{
	my ($param) = @_;
	$param = decode_base64($param);
	$param = Crypt::XXTEA::decrypt($param, AGENT_KEY);
	$param = decode_base64($param);
	return $param;
}

sub decrypt_params
{
	my @params;
	foreach my $param (@_)
	{
		$param = &decrypt_param($param);
		push(@params, $param);
	}
	return @params;
}

# Reports the explicit container boundary without changing legacy lifecycle routing.
sub container_capabilities
{
	return container_bad_encryption_response_without_decrypt()
		unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return container_capabilities_without_decrypt();
}

# Handles explicit container create requests through the opt-in runtime boundary.
sub container_create
{
	return container_lifecycle_rpc("create", @_);
}

# Handles explicit container inspect requests through the opt-in runtime boundary.
sub container_inspect
{
	return container_lifecycle_rpc("inspect", @_);
}

# Handles explicit container start requests through the opt-in runtime boundary.
sub container_start
{
	return container_lifecycle_rpc("start", @_);
}

# Handles explicit container stop requests through the opt-in runtime boundary.
sub container_stop
{
	return container_lifecycle_rpc("stop", @_);
}

# Handles explicit container restart requests through the opt-in runtime boundary.
sub container_restart
{
	return container_lifecycle_rpc("restart", @_);
}

# Handles explicit container delete requests through the opt-in runtime boundary.
sub container_delete
{
	return container_lifecycle_rpc("delete", @_);
}

# Builds the capability document the Panel can read before enabling container mode.
sub container_capabilities_without_decrypt
{
	return {
		contract => GSE::Container::Models::CONTRACT_VERSION(),
		success => JSON::PP::true(),
		status => "ok",
		message => "Container runtime boundary is installed. Legacy game-process RPCs remain unchanged.",
		configuration => {
			enabled => CONTAINER_RUNTIME_ENABLED ? JSON::PP::true() : JSON::PP::false(),
			runtime => CONTAINER_RUNTIME,
			docker_binary => CONTAINER_RUNTIME_DOCKER_BINARY,
			data_root => CONTAINER_DATA_ROOT
		},
		operations => [
			"container_capabilities",
			"container_create",
			"container_inspect",
			"container_start",
			"container_stop",
			"container_restart",
			"container_delete"
		],
		features => {
			stable_names => JSON::PP::true(),
			ownership_labels => JSON::PP::true(),
			cpu_limits => JSON::PP::true(),
			hard_memory_limits => JSON::PP::true(),
			optional_burst_memory => JSON::PP::true(),
			persistent_volume_mapping => JSON::PP::true(),
			assigned_tcp_udp_port_publishing => JSON::PP::true(),
			structured_results => JSON::PP::true(),
			idempotent_lifecycle_where_observable => JSON::PP::true(),
			logs => JSON::PP::false(),
			console_exec => JSON::PP::false(),
			scoped_files => JSON::PP::false(),
			backup_restore_points => JSON::PP::false(),
			health_monitoring => JSON::PP::false()
		},
		proof_gates => {
			live_docker_poc => JSON::PP::false(),
			steamcmd_outbound_networking => JSON::PP::false(),
			resource_enforcement => JSON::PP::false(),
			port_allocation_enforcement => JSON::PP::false(),
			storage_quota_enforcement => JSON::PP::false()
		},
		compatibility => {
			default_for_legacy_game_records => JSON::PP::false(),
			legacy_lifecycle_rpcs_unchanged => JSON::PP::true(),
			requires_explicit_panel_container_mode => JSON::PP::true()
		}
	};
}

# Runs one explicit container RPC after decrypting and validating the request envelope.
sub container_lifecycle_rpc
{
	my ($operation, @encrypted_params) = @_;
	return container_bad_encryption_response_without_decrypt()
		unless(decrypt_param(pop(@encrypted_params)) eq "Encryption checking OK");
	return container_failure_without_decrypt(
		status => "unsupported",
		code => "container_runtime_disabled",
		category => "unsupported",
		message => "Container runtime is disabled on this agent. Set container_runtime_enabled=1 only after the host passes the Docker proof-of-concept gates.",
		retryable => 0
	) unless(CONTAINER_RUNTIME_ENABLED);
	return container_failure_without_decrypt(
		status => "unsupported",
		code => "unsupported_runtime",
		category => "unsupported",
		message => "Only the docker container runtime adapter is available in this migration slice.",
		retryable => 0
	) unless(CONTAINER_RUNTIME eq "docker");

	my ($payload) = decrypt_params(@encrypted_params);
	my ($request, $request_error) = container_decode_request_without_decrypt($payload);
	return $request_error unless($request);
	return container_failure_without_decrypt(
		status => "validation_failed",
		code => "invalid_contract",
		category => "validation",
		message => "Container request contract must be " . GSE::Container::Models::CONTRACT_VERSION() . ".",
		retryable => 0
	) unless(defined($request->{contract}) && $request->{contract} eq GSE::Container::Models::CONTRACT_VERSION());

	my $runtime = container_runtime_adapter_without_decrypt();
	my $result;
	my $ok = eval {
		if($operation eq "create")
		{
			$result = $runtime->create($request);
		}
		elsif($operation eq "inspect")
		{
			$result = $runtime->inspect($request);
		}
		elsif($operation eq "start")
		{
			$result = $runtime->start($request);
		}
		elsif($operation eq "stop")
		{
			$result = $runtime->stop($request);
		}
		elsif($operation eq "restart")
		{
			$result = $runtime->restart($request);
		}
		elsif($operation eq "delete")
		{
			$result = $runtime->delete($request);
		}
		else
		{
			$result = container_failure_without_decrypt(
				status => "unsupported",
				code => "unsupported_operation",
				category => "unsupported",
				message => "Unsupported container operation.",
				retryable => 0
			);
		}
		1;
	};
	return $result if($ok);
	logger "Container $operation RPC failed unexpectedly: $@";
	return container_failure_without_decrypt(
		status => "failed",
		code => "internal_error",
		category => "internal",
		message => "Container operation failed inside the agent boundary.",
		retryable => 0
	);
}

# Creates the currently supported Docker-backed container runtime adapter.
sub container_runtime_adapter_without_decrypt
{
	return GSE::Container::DockerRuntime->new(
		docker_binary => CONTAINER_RUNTIME_DOCKER_BINARY,
		data_root => CONTAINER_DATA_ROOT
	);
}

# Decodes the JSON request body carried by the encrypted XML-RPC compatibility wrapper.
sub container_decode_request_without_decrypt
{
	my ($payload) = @_;
	return (undef, container_failure_without_decrypt(
		status => "validation_failed",
		code => "invalid_contract",
		category => "validation",
		message => "Container request payload must be a JSON object.",
		retryable => 0
	)) unless(defined($payload) && $payload ne "");
	my $request = eval { JSON::PP->new->decode($payload) };
	return (undef, container_failure_without_decrypt(
		status => "validation_failed",
		code => "invalid_contract",
		category => "validation",
		message => "Container request payload is not valid JSON.",
		retryable => 0
	)) if($@ || ref($request) ne "HASH");
	return ($request, undef);
}

# Builds a structured container failure for transport-level and integration errors.
sub container_failure_without_decrypt
{
	my (%args) = @_;
	return GSE::Container::Result->failure(%args);
}

# Returns the standard bad-encryption response for container RPCs.
sub container_bad_encryption_response_without_decrypt
{
	return container_failure_without_decrypt(
		status => "bad_encryption",
		code => "bad_encryption",
		category => "authorization",
		message => "Bad Encryption Key",
		retryable => 0
	);
}

sub check_steam_cmd_client
{
	if (STEAM_LICENSE ne STEAM_LICENSE_OK)
	{
		logger "Steam license not accepted, stopping Steam client check.";
		return 0;
	}
	if (!-d STEAMCMD_CLIENT_DIR)
	{
		logger "SteamCMD is not installed at " . STEAMCMD_CLIENT_DIR . ". Steam-specific operations require a prepared SteamCMD directory.", 1;
		return -1;
	}
	if (!-w STEAMCMD_CLIENT_DIR)
	{
		logger "Steam client dir '"
		  . STEAMCMD_CLIENT_DIR
		  . "' not writable. Unable to get Steam client.";
		return -1;
	}
	if (!-f STEAMCMD_CLIENT_BIN)
	{
		my $steam_client_url = "https://media.steampowered.com/installer/steamcmd.zip";
		logger "SteamCMD executable is missing at " . STEAMCMD_CLIENT_BIN . ". Current GSE Windows Agent payloads bundle the offline bootstrap at this path; repair the agent from a complete payload or restore steamcmd.exe from $steam_client_url before running Steam-specific operations.", 1;
		return -1;
	}
	if (!-x STEAMCMD_CLIENT_BIN)
	{
		if ( ! chmod 0755, STEAMCMD_CLIENT_BIN )
		{
			logger "Unable to apply execution permission to ".STEAMCMD_CLIENT_BIN.".";
		}
	}
	return 1;
}

sub is_screen_running
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($screen_type, $home_id) = decrypt_params(@_);
	return is_screen_running_without_decrypt($screen_type, $home_id);
}

sub is_screen_running_without_decrypt
{
	my ($screen_type, $home_id) = @_;
	if ($screen_type eq SCREEN_TYPE_HOME) {
		# Game servers are not in screen any more: the game manager status file + live PID decide.
		return log_server_is_running($screen_type, $home_id) ? 1 : 0;
	}

	my $screen_id = create_screen_id($screen_type, $home_id);

	my $is_running = `screen -list | grep $screen_id`;

	if ($is_running =~ /^\s*$/)
	{
		return 0;
	}
	else
	{
		return 1;
	}
}

our %GM_WINDOW;     # epoch of the last start/stop per server: drives the check interval
our %GM_LAST_TICK;  # epoch of the last check per server
sub gm {
	our $GM;
	$GM ||= GameManager->new(
		state_dir       => GAME_STARTUP_DIR,
		dir_for         => sub { my ($gid) = @_; return GAME_HOMES_WIN . "\\$gid"; },
		agent_dir       => AGENT_ROOT_WIN,
		now             => sub { time() },
		pid_alive       => \&GameManagerWin::pid_alive,
		pid_executable_matches => \&GameManagerWin::pid_executable_matches,
		port_listening  => \&GameManagerWin::port_listening,
		port_owner_pids => \&GameManagerWin::port_owner_pids,
		pid_path        => \&GameManagerWin::pid_exe_path,
		child_pids      => \&GameManagerWin::child_pids,
		kill_pid        => \&GameManagerWin::kill_pid,
		launch          => sub { my ($cmd, $wd, $opt) = @_; return GameManagerWin::launch($cmd, $wd, $opt); },
		pre_start_check => \&start_blocked_reason,
		log             => sub { logger($_[0]); },
		report_event    => \&queue_agent_event,   # state changes go to the panel as agent events
		startup_timeout => 300,   # 5 minutes from launch; a server's start_timeout overrides it
		restart_limit   => 5,
		restart_window  => 1800,
	);
	return $GM;
}

# The panel only reads the status file: one quick reply, no process or port checks here.
sub gm_status_reply {
	my ($home_id) = @_;
	$home_id =~ s/[^0-9]//g;
	my $st = gm()->read_state($home_id);
	my $s  = $st->{state};
	return {
		status => GameManager::panel_status_for($s), state => $s,
		ready => ($s eq 'RUNNING' && $st->{process_running} && $st->{port_listening} ? 1 : 0),
		process_running => ($st->{process_running} ? 1 : 0),
		session_running => ($st->{session_running} ? 1 : 0),
		game_port_listening => ($st->{port_listening} ? 1 : 0),
		query_port_listening => 0, rcon_port_listening => 0,
		desired_state => $st->{desired}, desired => $st->{desired}, updated_at => ($st->{updated_at} || $st->{ts}),
		reason => $st->{reason}, pid => $st->{pid}, last_error => $st->{reason},
		ip => '', port => '', query_port => '', rcon_port => '', query_info => '',
	};
}

# Scheduler job, every 30 seconds: bring every server with a status file in line with its state.
sub gm_monitor_all {
	# Every home is checked on every scheduler invocation.
	my $now = time();
	opendir(my $dh, GAME_HOMES_WIN) or return;
	my @ids = map { (/^(\d+)$/ && -e GAME_HOMES_WIN . "\\$_\\status") ? $_ : () } readdir($dh);
	closedir $dh;
	for my $id (sort @ids) {
		# A server still STARTING after an agent restart is checked on the fast schedule too.
		$GM_WINDOW{$id} = $now if (!defined $GM_WINDOW{$id} && gm()->read_state($id)->{state} eq 'STARTING');
		eval { gm()->tick($id); 1 } or logger("Monitor error for HOME ID:$id: $@");
		my $home_win = GAME_HOMES_WIN . "\\$id";
		eval { gm()->ensure_bot($id, GameManager::read_bot_config("$home_win\\_alsoRun.cmd"), $home_win); 1 } or logger("Bot monitor error for HOME ID:$id: $@");
	}
}

sub server_status
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return server_status_without_decrypt(decrypt_params(@_));
}

sub set_desired
{
	chomp(@_);
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($home_id, $desired) = decrypt_params(@_);
	return gm()->set_desired($home_id, $desired);
}

sub server_status_without_decrypt
{
	my ($home_id, $server_ip, $server_port, $query_port, $rcon_port, $startup_timeout, $state_hint) = @_;
	return gm_status_reply($home_id);
}

# Universal startup function
sub universal_start
{
	chomp(@_);
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return universal_start_without_decrypt(decrypt_params(@_));
}

# Split to two parts because of internal calls.
sub universal_start_without_decrypt
{
	logger "Start request received by agent (universal_start).";
	my (
		$home_id, $home_path, $server_exe, $run_dir, $startup_cmd,
		$server_port, $server_ip, $cpu,	$nice, $preStart, $envVars, $game_key, $console_log
	   ) = @_;
	my $management_home = $home_path;
	my $mgmt_win = clean(`cygpath -wa "$management_home"`); chomp($mgmt_win);
	# cygpath prints nothing when it cannot run (a service PATH without the Cygwin bin folder).
	# A start with an empty folder would launch "\gamefiles\<exe>", so it is refused.
	if($mgmt_win eq "")
	{
		logger "Cannot convert the server folder [ $management_home ] to a Windows path (cygpath gave nothing); start refused.";
		return -10;
	}
	my $exe_base = defined($server_exe) ? $server_exe : "";
	$exe_base =~ s{.*[\\/]}{};
	$GM_WINDOW{$home_id} = time();
	# Fix permissions before the game manager launches the game (see take_ownership).
	take_ownership($management_home);

	# Startup flag: the panel checks startups/<ip>-<port> (rfile_exists) to know the server was started here,
	# for example to stop it before its home is deleted. Stop removes it. It is not replayed at agent start.
	my $startup_file = Path::Class::File->new(GAME_STARTUP_DIR, "$server_ip-$server_port");
	if (open(my $STARTUP, '>', $startup_file))
	{
		print $STARTUP "$home_id,$home_path,$server_exe,$run_dir,,$server_port,$server_ip,$cpu,$nice,,,$game_key,$console_log";
		close($STARTUP);
	}

	my $gm_result = gm()->start($home_id, command => "\"$mgmt_win\\gamefiles\\$exe_base\" $startup_cmd", workdir => "$mgmt_win\\gamefiles", port => $server_port);
	logger "Start for HOME ID:$home_id returned " . ($gm_result->{ok} ? "started" : "not started: $gm_result->{reason}") . ".";
	return $gm_result->{ok} ? 1 : -14;
}

# Returns the number of CPUs available.
sub cpu_count
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	if (!-e "/proc/cpuinfo")
	{
		return "ERROR - Missing /proc/cpuinfo";
	}

	open(CPUINFO, '<', "/proc/cpuinfo")
	  or return "ERROR - Cannot open /proc/cpuinfo";

	my $cpu_count = 0;

	while (<CPUINFO>)
	{
		chomp;
		next if $_ !~ /^processor/;
		$cpu_count++;
	}
	close(CPUINFO);
	return "$cpu_count";
}

### File exists check ####
# Simple a way to check if a file exists using the remote agent
#
# @return 0 when file exists.
# @return 1 when file does not exist.
sub rfile_exists
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	chdir AGENT_RUN_DIR;
	my $checkFile = decrypt_param(@_);

	if (-e $checkFile)
	{
		return 0;
	}
	else
	{
		return 1;
	}
}

##### Quick check to verify agent is up and running
# Used to quickly see if the agent is online, and if the keys match.
# The message that is sent to the agent must be hello, if not then
# it is intrepret as encryption key missmatch.
#
# @return 1 when encrypted message is not 'hello'
# @return 0 when check is ok.
sub quick_chk
{
	my $dec_check = &decrypt_param(@_);
	if ($dec_check ne 'hello')
	{
		logger "ERROR - Encryption key mismatch! Returning 1 to asker.";
		return 1;
	}
	return 0;
}

# A log may be read only when it is a regular file (not a symlink) whose real path stays
# inside the server's management home or the agent's screen-log folder.
sub log_file_is_safe_without_decrypt
{
	my ($log_file, $home_path) = @_;
	return (0, "log path is empty") unless(defined($log_file) && $log_file ne "");
	return (0, "log path contains a control character") if($log_file =~ /[\x00-\x1f\x7f]/);
	return (0, "log path is a symlink") if(-l $log_file);
	return (0, "log path is not a regular file") unless(-f $log_file);
	my $real = Cwd::abs_path($log_file);
	return (0, "log path cannot be resolved") unless(defined($real) && $real ne "");
	foreach my $root ($home_path, "" . SCREEN_LOGS_DIR)
	{
		next unless(defined($root) && $root ne "");
		my $root_real = Cwd::abs_path($root);
		next unless(defined($root_real) && $root_real ne "" && $root_real ne "/");
		return (1, "") if(index(lc($real), lc("$root_real/")) == 0);
	}
	return (0, "log path is outside the server folder");
}

# Returns the last lines of a log without a shell.
sub read_log_tail_without_decrypt
{
	my ($log_file, $lines) = @_;
	open(my $fh, '<', $log_file) or return ();
	my @tail;
	while(my $line = <$fh>)
	{
		push(@tail, $line);
		shift(@tail) if(@tail > $lines);
	}
	close($fh);
	return @tail;
}

sub log_path_has_wildcards
{
	my ($path) = @_;
	return defined($path) && $path =~ /[*?\[]/ ? 1 : 0;
}

sub wildcard_pattern_to_regex
{
	my ($pattern) = @_;
	return undef unless defined($pattern);

	my $regex = '';
	my @chars = split(//, $pattern);
	my $in_class = 0;
	for (my $i = 0; $i <= $#chars; $i++)
	{
		my $c = $chars[$i];
		if (!$in_class)
		{
			if ($c eq '*')
			{
				$regex .= '[^/]*';
			}
			elsif ($c eq '?')
			{
				$regex .= '[^/]';
			}
			elsif ($c eq '[')
			{
				$in_class = 1;
				$regex .= '[';
			}
			else
			{
				$regex .= quotemeta($c);
			}
		}
		else
		{
			if ($c eq ']')
			{
				$in_class = 0;
				$regex .= ']';
			}
			else
			{
				$regex .= $c;
			}
		}
	}

	return undef if $in_class;
	return qr/^$regex\z/i;
}

sub resolve_latest_log_match
{
	my ($home_path, $pattern) = @_;
	return undef if !defined($home_path) || !defined($pattern) || $pattern eq "";

	$pattern =~ s{\\}{/}g;
	$pattern =~ s{^\./+}{};
	return undef if $pattern =~ /\0/;
	return undef if $pattern =~ m{^/};
	return undef if $pattern =~ m{^[A-Za-z]:};
	return undef if $pattern =~ m{(^|/)\.\.(?:/|$)};

	my $home_abs = abs_path($home_path);
	return undef unless defined($home_abs);
	my $regex = wildcard_pattern_to_regex($pattern);
	return undef unless defined($regex);
	my $glob_pattern = $pattern;
	$glob_pattern =~ s/\[([^\]]+)\]/\*/g;
	# Escape glob characters in the home path itself; the pattern is matched case-insensitively.
	my $home_glob = $home_path;
	$home_glob =~ s/([\\*?\[\]{}~])/\\$1/g;
	my @matches = bsd_glob("$home_glob/$glob_pattern", GLOB_NOSORT | GLOB_NOCASE | GLOB_QUOTE);
	my @candidates = ();
	foreach my $candidate (@matches)
	{
		next unless -f $candidate;
		my $candidate_abs = abs_path($candidate);
		next unless defined($candidate_abs);
		next unless $candidate_abs eq $home_abs || index($candidate_abs, "$home_abs/") == 0;
		my $candidate_rel = $candidate_abs;
		$candidate_rel =~ s{\\}{/}g;
		my $home_norm = $home_abs;
		$home_norm =~ s{\\}{/}g;
		$candidate_rel =~ s/^\Q$home_norm\E\/?//;
		next unless $candidate_rel =~ $regex;
		my $mtime = (stat($candidate_abs))[9] || 0;
		push(@candidates, [ $candidate_abs, $mtime ]);
	}

	return undef unless scalar(@candidates) > 0;
	@candidates = sort { $b->[1] <=> $a->[1] || $b->[0] cmp $a->[0] } @candidates;
	return $candidates[0]->[0];
}

### Return -10 If home path is not found.
### Return -9  If log type was invalid.
### Return -8  If log file was not found.
### 0 reserved for connection problems.
### Return 1;content If log found and screen running.
### Return 2;content If log found but screen is not running.
# Is the game server up? The game manager is the source of truth (status file + live PID).
# Screen is only a fallback for non-game screens.
sub log_server_is_running
{
	my ($screen_type, $home_id) = @_;
	if ($screen_type eq SCREEN_TYPE_HOME) {
		my $st = gm()->read_state($home_id);
		return 1 if (($st->{state} eq 'RUNNING' || $st->{state} eq 'STARTING')
			&& $st->{pid} && GameManagerWin::pid_alive($st->{pid}));
		return 0;
	}
	return is_screen_running_without_decrypt($screen_type, $home_id) == 1 ? 1 : 0;
}

sub get_log
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($screen_type, $home_id, $home_path, $nb_of_lines, $log_file) = decrypt_params(@_);
	my $log_request_wildcard = 0;

	if (!chdir $home_path)
	{
		logger "Can't change to server's install path [ $home_path ].";
		return -10;
	}

	if (   ($screen_type eq SCREEN_TYPE_UPDATE)
		&& ($screen_type eq SCREEN_TYPE_HOME))
	{
		logger "Invalid screen type '$screen_type'.";
		return -9;
	}

	if(!$log_file)
	{
		my $screen_id = create_screen_id($screen_type, $home_id);
		$log_file = Path::Class::File->new(SCREEN_LOGS_DIR, "screenlog.$screen_id");
	}
	else
	{
		if (log_path_has_wildcards($log_file))
		{
			$log_request_wildcard = 1;
			my $resolved_log_file = resolve_latest_log_match($home_path, $log_file);
			if (!defined($resolved_log_file))
			{
				logger "No log files matched wildcard pattern '$log_file' in '$home_path'.";
				return "-8;" . encode("No log files matched pattern: $log_file");
			}
			logger "Wildcard log '$log_file' resolved to '$resolved_log_file'.";
			$log_file = Path::Class::File->new($resolved_log_file);
		}
		else
		{
			$log_file = Path::Class::File->new($home_path, $log_file);
		}
	}

	# The log lives in a folder the customer can write to, so it is never followed through
	# a symlink, never read from outside the server folder and never passed to a shell.
	$nb_of_lines = 100 unless(defined($nb_of_lines) && $nb_of_lines =~ /^\d+\z/ && $nb_of_lines > 0);
	$nb_of_lines = 5000 if($nb_of_lines > 5000);

	# Regenerate the log file if it doesn't exist
	unless ( -e $log_file || -l $log_file )
	{
		if ($log_request_wildcard)
		{
			logger "Wildcard log file does not resolve to an existing file: " . $log_file;
			return -8;
		}

		if (sysopen(my $newlog, "$log_file", O_WRONLY | O_CREAT | O_EXCL, 0644))
		{
			logger "Log file missing, regenerating: " . $log_file;
			print $newlog "Log file missing, started new log\n";
			close($newlog);
		}
		else
		{
			logger "Cannot regenerate log file in " . $log_file . " : $!";
			return -8;
		}
	}

	my ($log_safe, $log_error) = log_file_is_safe_without_decrypt("$log_file", $home_path);
	if(!$log_safe)
	{
		logger "Refusing to read log $log_file for HOME ID:$home_id: $log_error";
		return -8;
	}

	# Return a few lines of output to the web browser
	my(@modedlines) = read_log_tail_without_decrypt("$log_file", $nb_of_lines);

	# Create local copy of current log file if SCREEN_LOG_LOCAL = 1
	# (only the lines already read; never copied through a symlink).
	if(SCREEN_LOG_LOCAL == 1 && $screen_type eq SCREEN_TYPE_HOME)
	{
		my $log_local = Path::Class::File->new($home_path, "LOG_$screen_type.txt");
		unlink "$log_local" if( -e "$log_local" || -l "$log_local" );
		if (sysopen(my $local_fh, "$log_local", O_WRONLY | O_CREAT | O_EXCL, 0644))
		{
			print $local_fh @modedlines;
			close($local_fh);
		}
	}

	my $linecount = 0;

	foreach my $line (@modedlines) {
		#Remove unwanted characters (https://superuser.com/questions/99128/removing-the-escape-characters-from-gnu-screens-screenlog-n)
		$line =~ s/\x1b[[()=][;?0-9]*[0-9A-Za-z]?//g;
		$line =~ s/\r//g;
		$line =~ s/\007//g;
		#Text replacements to remove the Steam user login from steamcmd logs for security reasons.
		$line =~ s/login .*//g;
		$line =~ s/Logging .*//g;
		$line =~ s/set_steam_guard_code.*//g;
		$line =~ s/force_install_dir.*//g;
		#Text replacements to remove empty lines.
		$line =~ s/^ +//g;
		$line =~ s/^\t+//g;
		$line =~ s/^\e+//g;
		#Remove � from console output when master server update is running.
		$line =~ s/�//g;
		$modedlines[$linecount]=$line;
		$linecount++;
	}

	my $encoded_content = encode_list(@modedlines);
	chdir AGENT_RUN_DIR;
	if( log_server_is_running($screen_type, $home_id) )
	{
		return "1;" . $encoded_content;
	}
	else
	{
		return "2;" . $encoded_content;
	}
}

# stop server function
sub stop_server
{
	chomp(@_);
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return stop_server_without_decrypt(decrypt_params(@_));
}

##### Stop server without decrypt
### Return 1 when error occurred on decryption.
### Return 0 on success
sub stop_server_without_decrypt
{
	my ($home_id, $server_ip, $server_port, $control_protocol,
		$control_password, $control_type, $home_path) = @_;
	logger "Stop request received for HOME ID:$home_id.";
	$GM_WINDOW{$home_id} = time();
	# The game manager reports the stop (or a port still in use) to the panel as an agent event.
	my $stop = gm()->stop($home_id);
	unlink(Path::Class::File->new(GAME_STARTUP_DIR, "$server_ip-$server_port")) if(defined($server_ip) && defined($server_port));
	return 0 if($stop->{ok});
	logger "Server $server_ip:$server_port could not be fully stopped: " . ($stop->{reason} || "port $server_port still in use");
	return 1;
}

sub force_stop_server
{
	return component_update_response(success => 0, status => 'bad_encryption', message => 'Bad Encryption Key')
		unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($home_id, $server_ip, $server_port, $home_path) = decrypt_params(@_);
	return force_stop_server_without_decrypt($home_id, $server_ip, $server_port, $home_path);
}

sub force_stop_server_without_decrypt
{
	my ($home_id, $server_ip, $server_port, $home_path) = @_;
	if(!defined($home_id) || $home_id !~ /^[0-9]+$/ || !defined($server_port) || $server_port !~ /^[0-9]+$/ || $server_port < 1 || $server_port > 65535)
	{
		return component_update_response(success => 0, status => 'invalid_target', message => 'Invalid force-stop target.', home_id => $home_id || '', ip => $server_ip || '', port => $server_port || '');
	}

	logger "Force stop requested for HOME ID:$home_id $server_ip:$server_port.";
	$GM_WINDOW{$home_id} = time();
	# The game manager's hard stop: desired STOPPED (so its check does not start the game again), then the
	# launcher tree, the game, the port owners and the bot. It reports the stop to the panel as an agent event.
	my $stop = gm()->force_stop($home_id);
	cleanup_server_content_hooks_without_decrypt($home_path) if(defined($home_path) && -d $home_path);
	unlink(Path::Class::File->new(GAME_STARTUP_DIR, "$server_ip-$server_port")) if(defined($server_ip));
	my $state = gm()->read_state($home_id);
	my $success = $stop->{ok} ? 1 : 0;
	my $message = $success ? 'Force Stop completed. The game server was not restarted.'
		: 'Force Stop could not fully stop the server: ' . ($state->{reason} || "port $server_port still in use") . '.';
	return component_update_response(
		success => $success,
		status => $success ? 'STOPPED' : 'cleanup_failed',
		message => $message,
		home_id => $home_id,
		ip => $server_ip,
		port => $server_port,
		session_running => ($state->{session_running} ? 1 : 0),
		process_running => ($state->{process_running} ? 1 : 0),
		port_listening => ($state->{port_listening} ? 1 : 0),
		remaining_pids => ($state->{pid} || ''),
		log_hint => AGENT_LOG_FILE
	);
}

##### Send RCON command
### Return 0 when error occurred on decryption.
### Return 1 on success
sub send_rcon_command
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($home_id, $server_ip, $server_port, $control_protocol,
		$control_password, $control_type, $rconCommand) = decrypt_params(@_);

	# legacy console
	if ($control_protocol eq "lcon")
	{
		my $screen_id = create_screen_id(SCREEN_TYPE_HOME, $home_id);
		system('screen -S '.$screen_id.' -p 0 -X stuff "'.$rconCommand.'$(printf \\\\r)"');
		logger "Sending legacy console command to ".$screen_id.": \n$rconCommand \n .";
		if ($? == 0)
		{
			my(@modedlines) = "$rconCommand";
			my $encoded_content = encode_list(@modedlines);
			return "1;" . $encoded_content;
		}
		return 0;
	}

	# Some validation checks for the variables.
	if ($server_ip =~ /^\s*$/ || $server_port < 0 || $server_port > 65535)
	{
		logger("Invalid IP:Port given $server_ip:$server_port.");
		return 0;
	}

	if ($control_password !~ /^\s*$/)
	{
		if ($control_protocol eq "rcon")
		{
			use KKrcon::KKrcon;
			my $rcon = new KKrcon(
								  Password => $control_password,
								  Host	 => $server_ip,
								  Port	 => $server_port,
								  Type	 => $control_type
								 );

			logger "Sending RCON command to $server_ip:$server_port: \n$rconCommand \n  .";

			my(@modedlines) = $rcon->execute($rconCommand);
			my $encoded_content = encode_list(@modedlines);
			return "1;" . $encoded_content;
		}
		elsif ($control_protocol eq "rcon2")
		{
			use KKrcon::HL2;
			my $rcon2 = new HL2(
								  hostname => $server_ip,
								  port	 => $server_port,
								  password => $control_password,
								  timeout  => 2
								 );

			logger "Sending RCON command to $server_ip:$server_port: \n $rconCommand \n  .";

			my(@modedlines) = $rcon2->run($rconCommand);
			my $encoded_content = encode_list(@modedlines);
			return "1;" . $encoded_content;
		}
		elsif ($control_protocol eq "armabe")
		{
			use ArmaBE::ArmaBE;
			my $armabe = new ArmaBE(
								  hostname => $server_ip,
								  port	 => $server_port, # Uses server port for now (Arma 2), Arma 3 BE uses a different, user definable port
								  password => $control_password,
								  timeout  => 2
								 );

			logger "Sending RCON command via ArmaBE module to $server_ip:$server_port: \n $rconCommand \n  .";

			my(@modedlines) = $armabe->run($rconCommand);
			my $encoded_content = encode_list(@modedlines);
			return "1;" . $encoded_content;
		}
	}
	else
	{
		logger "Control protocol PASSWORD NOT SET.";
		return -10;
	}
}

##### Returns a directory listing
### @return List of directories if everything OK.
### @return 0 If the directory is not found.
### @return -1 If cannot open the directory.
sub dirlist
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($datadir) = &decrypt_param(@_);
	logger "Asked for dirlist of $datadir directory.";
	if (!-d $datadir)
	{
		logger "ERROR - Directory [ $datadir ] not found!";
		return -1;
	}
	if (!opendir(DIR, $datadir))
	{
		logger "ERROR - Can't open $datadir: $!";
		return -2;
	}
	my @dirlist = readdir(DIR);
	closedir(DIR);
	return join(";", @dirlist);
}

##### Returns a directory listing with extra info the filemanager
### @return List of directories if everything OK.
### @return 1 If the directory is empty.
### @return -1 If the directory is not found.
### @return -2 If cannot open the directory.
sub dirlistfm
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my $datadir = &decrypt_param(@_);

	logger "Asked for dirlist of $datadir directory.";

	if (!-d $datadir)
	{
		logger "ERROR - Directory [ $datadir ] not found!";
		return -1;
	}

	if (!opendir(DIR, $datadir))
	{
		logger "ERROR - Can't open $datadir: $!";
		return -2;
	}

	my %dirfiles = ();

	my (
		$dev,  $ino,   $mode,  $nlink, $uid,	 $gid, $rdev,
		$size, $atime, $mtime, $ctime, $blksize, $blocks
	   );

	my $count = 0;

	chdir($datadir);

	while (readdir(DIR))
	{
		#skip the . and .. special dirs
		next if $_ eq '.';
		next if $_ eq '..';
		#print "Dir list is" . $_."\n";
		#Stat the file to get ownership and size
		(
		 $dev,  $ino,   $mode,  $nlink, $uid,	 $gid, $rdev,
		 $size, $atime, $mtime, $ctime, $blksize, $blocks
		) = stat($_);

		if(defined $uid)
		{
			$uid = getpwuid($uid);
		}
		else
		{
			$uid = '';
		}

		if(defined $gid)
		{
			$gid = getgrgid($gid);
		}
		else
		{
			$gid = '';
		}

		#This if else logic determines what it is, File, Directory, other
		if (-T $_)
		{
			# print "File\n";
			$dirfiles{'files'}{$count}{'filename'}	= encode_base64($_);
			$dirfiles{'files'}{$count}{'size'}		= $size;
			$dirfiles{'files'}{$count}{'user'}		= $uid;
			$dirfiles{'files'}{$count}{'group'}		= $gid;
		}
		elsif (-d $_)
		{
			# print "Dir\n";
			$dirfiles{'directorys'}{$count}{'filename'}	= encode_base64($_);
			$dirfiles{'directorys'}{$count}{'size'}		= $size;
			$dirfiles{'directorys'}{$count}{'user'}		= $uid;
			$dirfiles{'directorys'}{$count}{'group'}	= $gid;
		}
		elsif (-B $_)
		{
			#print "File\n";
			$dirfiles{'binarys'}{$count}{'filename'}	= encode_base64($_);
			$dirfiles{'binarys'}{$count}{'size'}		= $size;
			$dirfiles{'binarys'}{$count}{'user'}		= $uid;
			$dirfiles{'binarys'}{$count}{'group'}		= $gid;
		}
		else
		{
			#print "Unknown\n"
			#will be listed as common files;
			$dirfiles{'files'}{$count}{'filename'}	= encode_base64($_);
			$dirfiles{'files'}{$count}{'size'}		= $size;
			$dirfiles{'files'}{$count}{'user'}		= $uid;
			$dirfiles{'files'}{$count}{'group'}		= $gid;
		}
		$count++;
	}
	closedir(DIR);

	if ($count eq 0)
	{
		logger "Empty directory $datadir.";
		return 1;
	}

	chdir AGENT_RUN_DIR;
	#Now we return it to the webpage, as array
	return {%dirfiles};
}

###### Returns the contents of a text file
sub readfile
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	chdir AGENT_RUN_DIR;
	my $userfile = &decrypt_param(@_);

	unless ( -e $userfile )
	{
		if (open(BLANK, '>', $userfile))
		{
			close(BLANK);
		}
	}

	if (!open(USERFILE, '<', $userfile))
	{
		logger "ERROR - Can't open file $userfile for reading.";
		return -1;
	}

	my ($wholefile, $buf);

	while (read(USERFILE, $buf, 60 * 57))
	{
		$wholefile .= encode_base64($buf);
	}
	close(USERFILE);

	if(!defined $wholefile)
	{
		return "1; ";
	}

	return "1;" . $wholefile;
}

###### Backs up file, then writes data to new file
### @return 1 On success
### @return 0 In case of a failure
sub writefile
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	chdir AGENT_RUN_DIR;
	# $writefile = file we're editing, $filedata = the contents were writing to it
	my ($writefile, $filedata) = &decrypt_params(@_);
	if (!-e $writefile)
	{
		open FILE, ">", $writefile;
	}
	else
	{
		# backup the existing file
		logger
		  "Backing up file $writefile to $writefile.bak before writing new databefore writing new data.";
		if (!copy("$writefile", "$writefile.bak"))
		{
			logger
			  "ERROR - Failed to backup $writefile to $writefile.bak. Error: $!";
			return 0;
		}
	}
	if (!-w $writefile)
	{
		logger "ERROR - File [ $writefile ] is not writeable!";
		return 0;
	}
	if (!open(WRITER, '>', $writefile))
	{
		logger "ERROR - Failed to open $writefile for writing.";
		return 0;
	}
	$filedata = decode_base64($filedata);
	$filedata =~ s/\r//g;
	print WRITER "$filedata";
	close(WRITER);
	logger "Wrote $writefile successfully!";
	return 1;
}

###### Reboots the server remotely through panel
### @return 1 On success
### @return 0 In case of a failure
sub rebootnow
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	system('shutdown -r -t 10');
	logger "Scheduled system reboot to occur in 10 seconds successfully!";
	return 1;
}

# Determine the os of the agent machine.
sub what_os
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	logger "Asking for OS type";
	my $ret = system('which uname >/dev/null 2>&1');
	if ($ret eq 0)
	{
		my $os = `\$(which uname) -a`;
		chomp $os;
		logger "OS is $os";
		return "$os";
	}
	else
	{
		logger "Cannot determine OS..that is odd";
		return "Unknown";
	}
}

### @return PID of the download process if started succesfully.
### @return -1 If could not create temporary download directory.
### @return -2 If could not create destination directory.
### @return -3 If resources unavailable.
sub start_file_download
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($url, $destination, $filename, $action, $post_script) = &decrypt_params(@_);
	logger
	  "Starting to download URL $url. Destination: $destination - Filename: $filename";

	if (!-e $destination)
	{
		logger "Creating destination directory.";
		if (!mkpath $destination )
		{
			logger "Could not create destination '$destination' directory : $!";
			return -2;
		}
	}

	my $download_file_path = Path::Class::File->new($destination, "$filename");

	my $pid = fork();
	if (not defined $pid)
	{
		logger "Could not allocate resources for download.";
		return -3;
	}

	# Only the forked child goes here.
	elsif ($pid == 0)
	{
		my $ua = LWP::UserAgent->new( ssl_opts => { verify_hostname => 0,
													SSL_verify_mode => 0x00 } );
		$ua->agent('Mozilla/5.0');
		my $response = $ua->get($url, ':content_file' => "$download_file_path");

		if ($response->is_success)
		{
			logger "Successfully fetched $url and stored it to $download_file_path. Retval: ".$response->status_line;

			if (!-e $download_file_path)
			{
				logger "File $download_file_path does not exist.";
				exit(0);
			}

			if ($action eq "uncompress")
			{
				logger "Starting file uncompress as ordered.";
				uncompress_file_without_decrypt($download_file_path,
												$destination);
			}
		}
		else
		{
			logger
			  "Unable to fetch $url, or save to $download_file_path. Retval: ".$response->status_line;
			exit(0);
		}

		# Child process must exit.
		exit(0);
	}
	else
	{
		if ($post_script ne "")
		{
			logger "Running postscript commands.";
			my @postcmdlines = split /[\r\n]+/, $post_script;
			my $postcmdfile = $destination."/".'postinstall.sh';
			open  FILE, '>', $postcmdfile;
			print FILE "cd $destination\n";
			print FILE "while kill -0 $pid >/dev/null 2>&1\n";
			print FILE "do\n";
			print FILE "	sleep 1\n";
			print FILE "done\n";
			foreach my $line (@postcmdlines) {
				print FILE "$line\n";
			}
			print FILE "rm -f $destination/postinstall.sh\n";
			close FILE;
			chmod 0755, $postcmdfile;
			my $screen_id = create_screen_id("post_script", $pid);
			my $cli_bin = create_screen_cmd($screen_id, "bash $postcmdfile");
			system($cli_bin);
		}
		logger "Download process for $download_file_path has pid number $pid.";
		return "$pid";
	}
}

sub check_b4_chdir
{
	my ( $path ) = @_;

	if (!-e $path)
	{
		logger "$path does not exist yet. Trying to create it...";

		eval { mkpath($path); 1 } or logger "Error creating $path with Perl mkpath command. Errno: $! - Trying again with sudo...";

		if (!-e $path)
		{
			sudo_exec_without_decrypt('mkdir -p ' . $path);
		}

		if (!-e $path)
		{
			return -1;
		}
	}

	if (!chdir $path)
	{
		logger "Unable to change dir to '$path'.";
		return -1;
	}

	return 0;
}

sub create_bash_scripts
{
	my ( $home_path, $bash_scripts_path, $precmd, $postcmd, @installcmds ) = @_;

	$home_path         =~ s/('+)/'\"$1\"'/g;
	$bash_scripts_path =~ s/('+)/'\"$1\"'/g;

	my @precmdlines = split /[\r\n]+/, $precmd;
	my $precmdfile = 'preinstall.sh';
	open  FILE, '>', $precmdfile;
	print FILE "cd '$home_path'\n";
	foreach my $line (@precmdlines) {
		print FILE "$line\n";
	}
	close FILE;
	chmod 0755, $precmdfile;

	my @postcmdlines = split /[\r\n]+/, $postcmd;
	my $postcmdfile = 'postinstall.sh';
	open  FILE, '>', $postcmdfile;
	print FILE "cd '$home_path'\n";
	foreach my $line (@postcmdlines) {
		print FILE "$line\n";
	}
	print FILE "cd '$bash_scripts_path'\n".
			   "rm -f preinstall.sh\n".
			   "rm -f postinstall.sh\n".
			   "rm -f runinstall.sh\n";
	close FILE;
	chmod 0755, $postcmdfile;

	my $installfile = 'runinstall.sh';
	open  FILE, '>', $installfile;
	print FILE "#!/bin/bash\n".
			   "cd '$bash_scripts_path'\n".
			   "./$precmdfile\n";
	foreach my $installcmd (@installcmds)
	{
		print FILE "$installcmd\n";
	}
	print FILE "wait ".'${!}'."\n".
			   "cd '$bash_scripts_path'\n".
			   "./$postcmdfile\n";
	close FILE;
	chmod 0755, $installfile;

	return $installfile;
}

#### Run the rsync update ####
### @return 1 If update started
### @return 0 In error case.
sub start_rsync_install
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($home_id, $home_path, $url, $exec_folder_path, $exec_path, $precmd, $postcmd, $game_key) = decrypt_params(@_);

	if ( check_b4_chdir($home_path) != 0)
	{
		return 0;
	}
	my ($payload_root, $payload_error) = resolve_payload_root_for_current_rpc_without_decrypt($home_path, $game_key, "start_rsync_install");
	if(!defined($payload_root) || $payload_root eq "")
	{
		logger "Invalid rsync payload root for HOME ID:$home_id: $payload_error.";
		return 0;
	}
	if ( check_b4_chdir($payload_root) != 0)
	{
		return 0;
	}

	my $bash_scripts_path = MANUAL_TMP_DIR . "/home_id_" . $home_id;

	if ( check_b4_chdir($bash_scripts_path) != 0)
	{
		return 0;
	}

	# Rsync install require the rsync binary to exist in the system
	# to enable this functionality.
	my $rsync_binary = Path::Class::File->new("/usr/bin", "rsync");

	if (!-f $rsync_binary)
		{
			logger "Failed to start rsync update from "
			  . $url
			  . " to $payload_root. Error: Rsync client not installed.";
			return 0;
		}

	my $screen_id = create_screen_id(SCREEN_TYPE_UPDATE, $home_id);

	my $log_file = Path::Class::File->new(SCREEN_LOGS_DIR, "screenlog.$screen_id");

	backup_home_log( $home_id, $log_file );

	my $path	= $payload_root;
	$path		=~ s/('+)/'\"$1\"'/g;
	my @installcmds = ("/usr/bin/rsync --log-file='" . AGENT_RSYNC_GENERIC_LOG . "' --archive --compress --copy-links --update --verbose rsync://$url '$path'",
					   "cd '$path'",
					   "find -iname \\\*.exe -exec chmod -f +x {} \\\;",
					   "find -iname \\\*.bat -exec chmod -f +x {} \\\;");

	# Fix permissions
	my $ownerShipResults = take_ownership($home_path, "str");
	if(defined $ownerShipResults && $ownerShipResults ne ""){
		$postcmd .= "\n" . $ownerShipResults;
	}

		my $installfile = create_bash_scripts( $payload_root, $bash_scripts_path, $precmd, $postcmd, @installcmds );

	my $screen_cmd = create_screen_cmd($screen_id, "./$installfile");
	logger "Running rsync update: /usr/bin/rsync --log-file='" . AGENT_RSYNC_GENERIC_LOG . "' --archive --compress --copy-links --update --verbose rsync://$url '$payload_root'";
	system($screen_cmd);

	chdir AGENT_RUN_DIR;
	return 1;
}

#### Native rsync install, contract v2 (same text in the Linux and the Windows agent) ####
### Arguments, in this order: home_id, management_home, game_key, rsync_source, exec_folder_path, exec_path,
### precmd, postcmd, files_to_lock_unlock, protected_files, install_mode (each encrypted), then the encryption check.
### @return 1 If the installation was accepted (it is not finished: read installation_status).
### @return 0 If it was rejected (the reason is in installation_status, field last_rejection, and in the agent log).
### @return -1 If the worker could not be started.
sub start_rsync_install_v2
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return 0 unless(@_ == 11);
	my @names = qw(home_id management_home game_key rsync_source exec_folder_path exec_path precmd postcmd files_to_lock_unlock protected_files install_mode);
	my %request;
	@request{@names} = decrypt_params(@_);
	my ($job, $code, $message) = GSE::Installation::accept_job(%request);
	if(!$job)
	{
		logger "Rejected rsync install v2 for home " . (defined $request{home_id} ? $request{home_id} : '?') . ": $code: $message";
		return 0;
	}
	return GSE::Installation::start_job($job) ? 1 : -1;
}

# The state of one installation: the one named by installation_id, or the latest of the home when it is empty.
sub installation_status
{
	return component_update_response(success => 0, status => 'bad_encryption', message => 'Bad Encryption Key')
		unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($home_id, $installation_id) = decrypt_params(@_);
	my ($record, $error) = GSE::Installation::read_status($home_id, $installation_id);
	return component_update_response(success => 0, status => 'not_found', message => $error) unless($record);
	return component_update_response(success => 1, status => 'ok', GSE::Installation::status_fields($record));
}

# Stops one installation (not stop_update, which sends Ctrl+C to a screen). Game servers are not touched.
sub installation_cancel
{
	return component_update_response(success => 0, status => 'bad_encryption', message => 'Bad Encryption Key')
		unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($home_id, $installation_id) = decrypt_params(@_);
	my ($outcome, $record, $error) = GSE::Installation::cancel_job($home_id, $installation_id);
	my %fields = $record ? GSE::Installation::status_fields($record) : ();
	return component_update_response(%fields, success => ($outcome eq 'cancelled' || $outcome eq 'cancelling') ? 1 : 0, status => $outcome,
		message => defined $error ? $error : '');
}

### @return PID of the download process if started succesfully.
### @return -1 If could not create temporary download directory.
### @return -2 If could not create destination directory.
### @return -3 If resources unavailable.
sub master_server_update
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($home_id,$home_path,$ms_home_id,$ms_home_path,$exec_folder_path,$exec_path,$precmd,$postcmd,$game_key,$ms_game_key) = decrypt_params(@_);

	if ( check_b4_chdir($home_path) != 0)
	{
		return 0;
	}
	my ($payload_root, $payload_error) = resolve_payload_root_for_current_rpc_without_decrypt($home_path, $game_key, "master_server_update");
	if(!defined($payload_root) || $payload_root eq "")
	{
		logger "Invalid master-server target payload root for HOME ID:$home_id: $payload_error.";
		return 0;
	}
	my ($source_payload_root, $source_error) = resolve_payload_root_for_current_rpc_without_decrypt($ms_home_path, $ms_game_key, "master_server_update source");
	if(!defined($source_payload_root) || $source_payload_root eq "")
	{
		logger "Invalid master-server source payload root for HOME ID:$ms_home_id: $source_error.";
		return 0;
	}
	if ( check_b4_chdir($payload_root) != 0)
	{
		return 0;
	}

	my $bash_scripts_path = MANUAL_TMP_DIR . "/home_id_" . $home_id;

	if ( check_b4_chdir($bash_scripts_path) != 0)
	{
		return 0;
	}

	my $screen_id = create_screen_id(SCREEN_TYPE_UPDATE, $home_id);

	my $log_file = Path::Class::File->new(SCREEN_LOGS_DIR, "screenlog.$screen_id");

	backup_home_log( $home_id, $log_file );

	my $my_home_path = $payload_root;
	$my_home_path =~ s/('+)/'\"$1\"'/g;
	$source_payload_root =~ s/('+)/'\"$1\"'/g;

	my @installcmds = ("cp -vuRf  '$source_payload_root'/* '$my_home_path'");
	my $installfile = create_bash_scripts( $payload_root, $bash_scripts_path, $precmd, $postcmd, @installcmds );

	my $screen_cmd = create_screen_cmd($screen_id, "./$installfile");
	logger "Running master server update from home ID $home_id to home ID $ms_home_id";
	system($screen_cmd);

	chdir AGENT_RUN_DIR;
	return 1;
}

sub steam_cmd
{
	chomp(@_);
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return steam_cmd_without_decrypt(decrypt_params(@_));
}

#### Run the steam client ####
### @return 1 If update started
### @return 0 In error case.
sub steam_cmd_without_decrypt
{
	my ($home_id, $home_path, $mod, $modname, $betaname, $betapwd, $user, $pass, $guard, $exec_folder_path, $exec_path, $precmd, $postcmd, $cfg_os, $filesToLockUnlock, $arch_bits, $game_key, $mode) = @_;
	# mode: '' (default, same as before), 'validate' or 'reinstall'.
	$mode = '' unless(defined $mode);

	# Creates home path if it doesn't exist
	if ( check_b4_chdir($home_path) != 0)
	{
		return 0;
	}
	my ($payload_root, $payload_error) = resolve_payload_root_for_current_rpc_without_decrypt($home_path, $game_key, "steam_cmd");
	if(!defined($payload_root) || $payload_root eq "")
	{
		logger "Invalid Steam payload root for HOME ID:$home_id: $payload_error.";
		return 0;
	}
	if ( check_b4_chdir($payload_root) != 0)
	{
		return 0;
	}
	if ( check_steam_cmd_client() == -1 )
	{
		logger "SteamCMD is unavailable; cannot run Steam update for home ID $home_id.", 1;
		return 0;
	}

    # Changes into root steamcmd GSP directory
	if ( check_b4_chdir(STEAMCMD_CLIENT_DIR) != 0)
	{
		return 0;
	}

	my $screen_id = create_screen_id(SCREEN_TYPE_UPDATE, $home_id);
	my $screen_id_for_txt_update = substr ($screen_id, rindex($screen_id, '_') + 1);
	my $steam_binary = Path::Class::File->new(STEAMCMD_CLIENT_DIR, "steamcmd.exe");
	my $installSteamFile = $screen_id_for_txt_update . "_install.txt";

	my $windows_payload_root = clean(`cygpath -wa "$payload_root"`);

	my $installtxt = Path::Class::File->new($installSteamFile);

	open  FILE, '>', $installtxt;
	print FILE "\@ShutdownOnFailedCommand 1\n";
	print FILE "\@NoPromptForPassword 1\n";

	# Handle requested SteamCMD architecture
	if(defined $arch_bits && $arch_bits ne ""){
		print FILE "\@sSteamCmdForcePlatformBitness " . $arch_bits . "\n";
	}

	if(defined STEAM_DL_LIMIT && STEAM_DL_LIMIT ne "" && is_integer(STEAM_DL_LIMIT) && STEAM_DL_LIMIT > 0){
		print FILE "set_download_throttle " . STEAM_DL_LIMIT . "\n";
	}

	print FILE "force_install_dir \"$windows_payload_root\"\n";

	if($guard ne '')
	{
		print FILE "set_steam_guard_code $guard\n";
	}
	if($user ne '' && $user ne 'anonymous')
	{
		print FILE "login $user $pass\n";
	}
	else
	{
		print FILE "login anonymous\n";
	}

	my $vsuf = ($mode eq "validate") ? " validate" : "";
	if($modname ne "")
	{
		print FILE "app_set_config $mod mod $modname\n";
		print FILE "app_update $mod mod $modname" . ($mode eq "reinstall" ? "" : " validate") . "\n";
	}

	if($betaname ne "" && $betapwd ne "")
	{
		print FILE "app_update $mod -beta $betaname -betapassword $betapwd$vsuf\n";
	}
	elsif($betaname ne "" && $betapwd eq "")
	{
		print FILE "app_update $mod -beta $betaname$vsuf\n";
	}
	else
	{
		print FILE "app_update $mod$vsuf\n";
	}

	print FILE "exit\n";
	close FILE;

    my $bash_scripts_path = MANUAL_TMP_DIR . "/home_id_" . $home_id;

	if ( check_b4_chdir($bash_scripts_path) != 0)
	{
		return 0;
	}

	my $log_file = Path::Class::File->new(SCREEN_LOGS_DIR, "screenlog.$screen_id");
	backup_home_log( $home_id, $log_file );

	my $postcmd_mod = $postcmd;

	# Locked files cannot be replaced, so unlock them before the update. The Panel locks them again at the next start.
	if(defined $filesToLockUnlock && $filesToLockUnlock ne ""){
		apply_lock_list($home_path, $filesToLockUnlock, "unlock");
	}

	# Fix permissions
	my $ownerShipResults = take_ownership($home_path, "str");
	if(defined $ownerShipResults && $ownerShipResults ne ""){
		$postcmd_mod .= "\n" . $ownerShipResults;
	}

	my @installcmds = ("$steam_binary +runscript $installtxt +exit; rm -f '$installtxt'");
	my $installfile = create_bash_scripts( $payload_root, $bash_scripts_path, $precmd, $postcmd_mod, @installcmds );

	my $screen_cmd = create_screen_cmd($screen_id, "./$installfile");
	logger "Running steam update: $steam_binary +runscript $installtxt +exit";
	system($screen_cmd);

	return 1;
}

sub fetch_steam_version
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($appId, $pureOutput) = &decrypt_params(@_);
	my $ua = LWP::UserAgent->new;

	# Windows steam_cmd is bugged. So we cannot use the following until it's fixed.
	# https://github.com/ValveSoftware/Source-1-Games/issues/1929
	#my $steam_binary = Path::Class::File->new(STEAMCMD_CLIENT_DIR, "steamcmd.exe");
	#my $steam_options = "+login anonymous +app_info_update 1 +app_info_print \"$appId\" +quit";
	#my $grep = $pureOutput != "0" ? "" : '| grep -EA 1000 "^\s+\"branches\"$" | grep -EA 5 "^\s+\"public\"$" | grep -m 1 -EB 10 "^\s+}$" | grep -E "^\s+\"buildid\"\s+" | tr \'[:blank:]"\' \' \' | tr -s \' \' | cut -d\' \' -f3';

	#my $response = `$steam_binary $steam_options $grep`;

	logger "Getting latest version info for AppId $appId";

	$ua->agent('GSE Windows Agent v/' . AGENT_VERSION);
	$ua->timeout(10);

	my $response = $ua->get("http://gsp-panel.local/supported_games/api.php?appid=$appId&action=getBuildId");

	if ($response->is_success)
	{
		my $content = $response->decoded_content;

		if ($content =~ /^\d+\z/)
		{
			return $content;
		} else {
			return -9;
		}
	} else {
		return -10;
	}
}

sub installed_steam_version
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($game_home, $mod, $pureOutput) = &decrypt_params(@_);
	my $appFile = $game_home."/steamapps/appmanifest_$mod.acf";
	my $grep = $pureOutput != "0" ? "" : '| grep buildid | tr \'[:blank:]"\' \' \' | tr -s \' \' | cut -d\' \' -f3';

	if ( ! -f $appFile)
	{
		return "-10";
	}

	return `cat $appFile $grep`;
}

sub automatic_steam_update
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($home_id, $game_home, $server_ip, $server_port, $exec_path, $exec_folder_path,
		$control_protocol, $control_password, $control_type,
		$appId, $modname, $betaname, $betapwd, $user, $pass, $guard, $precmd, $postcmd, $cfg_os, $filesToLockUnlock,
		$startup_cmd, $cpu, $nice, $preStart, $envVars, $game_key, $arch_bits, $console_log) = &decrypt_params(@_);

	# Is the server currently running? if it is, we'll try to start it after updating.
	my $isServerRunning = is_screen_running_without_decrypt(SCREEN_TYPE_HOME, $home_id) == 1 ? 1 : 0;

	# Check if an update is already happening.
	if (is_screen_running_without_decrypt(SCREEN_TYPE_UPDATE, $home_id) == 1)
	{
		logger("Update already running for server $home_id, unable to start automatic update.");
		return -10;
	}

	# Stop the server if it's running.
	if ($isServerRunning == 1)
	{
		logger("Stopping server $home_id for automatic update.");

		if (stop_server_without_decrypt($home_id, $server_ip, $server_port, $control_protocol, $control_password, $control_type, $game_home) != 0)
		{
			logger("Failed to stop server $home_id for automatic update. Exiting update procedure.");
			return -9
		}

	}

	# steam_cmd: Returns 0 if the update failed, in which case, don't try starting the server - because we may have an incomplete or corrupt installation.
	if (steam_cmd_without_decrypt($home_id, $game_home, $appId, $modname, $betaname, $betapwd, $user, $pass, $guard, $exec_folder_path, $exec_path, $precmd, $postcmd, $cfg_os, $filesToLockUnlock, $arch_bits, $game_key) == 0)
	{
		logger("Failed to start steam_cmd for server $home_id.");
		return -8;

	} else {

		if ($isServerRunning == 1)
		{
			while (1)
			{
				# If the update screen for $home_id isn't running, attempt to start the server.
				if (is_screen_running_without_decrypt(SCREEN_TYPE_UPDATE, $home_id) == 0)
				{

					if (universal_start_without_decrypt($home_id, $game_home, $exec_path, $exec_folder_path, $startup_cmd, $server_port, $server_ip, $cpu, $nice, $preStart, $envVars, $game_key, $console_log) != 1)
					{
						logger("Failed to start server $home_id after automatic update.");
						return -7;
					} else {
						logger("Starting server $home_id after automatic update.");
						return 1;
					}

					last;
				}

				sleep 5;
			}

		} else {
			# Update was started, but server wasn't initially running.
			return 2;
		}

	}

}

sub rsync_progress
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($running_home) = &decrypt_param(@_);
	logger "User requested progress on rsync job on home $running_home.";
	if (-r $running_home)
	{
		$running_home =~ s/('+)/'"$1"'/g;
		my $progress = `du -sk '$running_home'`;
		chomp($progress);
		my ($bytes, $junk) = split(/\s+/, $progress);
		logger("Found $bytes and $junk");
		return $bytes;
	}
	return "0";
}

sub is_file_download_in_progress
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($pid) = &decrypt_param(@_);
	logger "User requested if download is in progress with pid $pid.";
	my @pids = `ps -ef`;
	@pids = grep(/$pid/, @pids);
	logger "Number of pids for file download: @pids";
	if (@pids > '0')
	{
		return 1;
	}
	return 0;
}

### \return 1 If file is uncompressed succesfully.
### \return 0 If file does not exist.
### \return -1 If file could not be uncompressed.
sub uncompress_file
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return uncompress_file_without_decrypt(decrypt_params(@_));
}

sub uncompress_file_without_decrypt
{

	# File must include full path.
	my ($file, $destination) = @_;

	logger "Uncompression called for file $file to dir $destination.";

	if (!-e $file)
	{
		logger "File $file could not be found for uncompression.";
		return 0;
	}

	if (!-e $destination)
	{
		mkpath($destination, {error => \my $err});
		if (@$err)
		{
			logger "Failed to create destination dir $destination.";
			return 0;
		}
	}

	my $ae = Archive::Extract->new(archive => $file);

	if (!$ae)
	{
		logger "Could not create archive instance for file $file.";
		return -1;
	}

	my $ok = $ae->extract(to => $destination);

	if (!$ok)
	{
		logger "File $file could not be uncompressed.";
		return -1;
	}

	system("chmod -Rf 755 $destination");
	system("cd $destination && find -iname \\\*.exe -exec chmod -f +x {} \\\;");
	system("cd $destination && find -iname \\\*.bat -exec chmod -f +x {} \\\;");

	logger "File uncompressed/extracted successfully.";
	return 1;
}

### \return 1 If files are compressed succesfully.
### \return -1 If files could not be compressed.
sub compress_files
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return compress_files_without_decrypt(decrypt_params(@_));
}

sub compress_files_without_decrypt
{
	my ($files,$destination,$archive_name,$archive_type) = @_;

	if (!-e $destination)
	{
		logger "compress_files: Destination path ( $destination ) could not be found.";
		return -1;
	}

	chdir $destination;
	my @items = split /\Q\n/, $files;
	my @inventory;
	if($archive_type eq "zip")
	{
		logger $archive_type." compression called, destination archive is: $destination$archive_name.$archive_type";
		my $zip = Archive::Zip->new();
		foreach my $item (@items) {
			if(-e $item)
			{
				if (-f $item)
				{
					$zip->addFile( $item );
				}
				elsif (-d $item)
				{
					$zip->addTree( $item, $item );
				}
			}
		}
		# Save the file
		unless ( $zip->writeToFileNamed($archive_name.'.zip') == AZ_OK ) {
			logger "Write Error at $destination/$archive_name.$archive_type";
			return -1
		}
		logger $archive_type." archive $destination$archive_name.$archive_type created successfully";
		return 1;
	}
	elsif($archive_type eq "tbz")
	{
		logger $archive_type." compression called, destination archive is: $destination$archive_name.$archive_type";
		my $tar = Archive::Tar->new;
		foreach my $item (@items) {
			if(-e $item)
			{
				if (-f $item)
				{
					$tar->add_files( $item );
				}
				elsif (-d $item)
				{
					@inventory = ();
					find (sub { push @inventory, $File::Find::name }, $item);
					$tar->add_files( @inventory );
				}
			}
		}
		# Save the file
		unless ( $tar->write("$archive_name.$archive_type", COMPRESS_BZIP) ) {
			logger "Write Error at $destination/$archive_name.$archive_type";
			return -1
		}
		logger $archive_type." archive $destination$archive_name.$archive_type created successfully";
		return 1;
	}
	elsif($archive_type eq "tgz")
	{
		logger $archive_type." compression called, destination archive is: $destination$archive_name.$archive_type";
		my $tar = Archive::Tar->new;
		foreach my $item (@items) {
			if(-e $item)
			{
				if (-f $item)
				{
					$tar->add_files( $item );
				}
				elsif (-d $item)
				{
					@inventory = ();
					find (sub { push @inventory, $File::Find::name }, $item);
					$tar->add_files( @inventory );
				}
			}
		}
		# Save the file
		unless ( $tar->write("$archive_name.$archive_type", COMPRESS_GZIP) ) {
			logger "Write Error at $destination/$archive_name.$archive_type";
			return -1
		}
		logger $archive_type." archive $destination$archive_name.$archive_type created successfully";
		return 1;
	}
	elsif($archive_type eq "tar")
	{
		logger $archive_type." compression called, destination archive is: $destination$archive_name.$archive_type";
		my $tar = Archive::Tar->new;
		foreach my $item (@items) {
			if(-e $item)
			{
				if (-f $item)
				{
					$tar->add_files( $item );
				}
				elsif (-d $item)
				{
					@inventory = ();
					find (sub { push @inventory, $File::Find::name }, $item);
					$tar->add_files( @inventory );
				}
			}
		}
		# Save the file
		unless ( $tar->write("$archive_name.$archive_type") ) {
			logger "Write Error at $destination/$archive_name.$archive_type";
			return -1
		}
		logger $archive_type." archive $destination$archive_name.$archive_type created successfully";
		return 1;
	}
	elsif($archive_type eq "bz2")
	{
		logger $archive_type." compression called.";
		foreach my $item (@items) {
			if(-e $item)
			{
				if (-f $item)
				{
					bzip2 $item => "$item.bz2";
				}
				elsif (-d $item)
				{
					@inventory = ();
					find (sub { push @inventory, $File::Find::name }, $item);
					foreach my $relative_item (@inventory) {
						bzip2 $relative_item => "$relative_item.bz2";
					}
				}
			}
		}
		logger $archive_type." archives created successfully at $destination";
		return 1;
	}
}

sub discover_ips
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($check) = decrypt_params(@_);

	if ($check ne "chk")
	{
		logger "Invalid parameter '$check' given for discover_ips function.";
		return "";
	}

	# Every IPv4 address players can reach a game on. ipconfig lists one block per adapter: a
	# header line ("Ethernet adapter Ethernet:"), then its Description, then its IPv4 Address.
	# Virtual adapters are left out (VPN tunnels such as WireGuard, Hyper-V and Docker switches,
	# loopback, TAP, Tailscale, ZeroTier), and so are link-local 169.254 addresses. The panel
	# offers every address returned here for game servers, so a VPN address here meant games bound to it.
	my @ips;
	my $skip_adapter = 0;
	foreach my $line (`ipconfig /all`)
	{
		if ($line =~ /^\S.*adapter .*:\s*$/i)
		{
			$skip_adapter = 0;
			next;
		}
		if ($line =~ /Description[ .]*: (.*)$/i && $1 =~ /WireGuard|Hyper-V|vEthernet|Loopback|TAP-|Tailscale|ZeroTier|Docker/i)
		{
			$skip_adapter = 1;
			next;
		}
		next if ($skip_adapter);
		if ($line =~ /IPv4 Address[ .]*: (\d+\.\d+\.\d+\.\d+)/i && $1 !~ /^(127|169\.254)\./)
		{
			push @ips, $1;
		}
	}
	logger "Found IPs: @ips";
	return join(",", @ips);
}

# ---------------------------------------------------------------------------
# status_sample: one reading for the panel's status history (modules/status_history/README.md).
# Machine totals are cumulative counters, so the panel works out rates and percentages from the
# change between samples. Per-process CPU is measured over a one-second window and is a share of
# the whole machine (all cores). Cygwin's /proc/stat provides the machine counters; process data
# comes from Get-Process, network totals from netstat -e, storage from the drive that holds the homes.
# ---------------------------------------------------------------------------
sub status_read_cpu_totals
{
	my ($total, $idle, $cores) = (0, 0, 0);
	open(my $fh, '<', '/proc/stat') or return (0, 0, 0);
	while (my $line = <$fh>)
	{
		if ($line =~ /^cpu\s+(.*)$/)
		{
			my @f = split /\s+/, $1;
			my $last = $#f < 7 ? $#f : 7;
			foreach my $i (0 .. $last) { $total += $f[$i] || 0; }
			$idle = ($f[3] || 0) + ($f[4] || 0);
		}
		elsif ($line =~ /^cpu\d+\s/)
		{
			$cores++;
		}
	}
	close($fh);
	$cores = $ENV{NUMBER_OF_PROCESSORS} || 1 unless ($cores);
	return ($total, $idle, $cores);
}

# Cumulative CPU seconds, working set (bytes) and name for every process, from Get-Process.
sub status_win_proc_snapshot
{
	# The backticks below run through Cygwin's sh, so $_ must be written \$_ or sh replaces it
	# before PowerShell sees it (the same as the listener check in this file).
	# Win32_Process gives the parent of each process, which the per-server figures need.
	# KernelModeTime and UserModeTime are in units of 100 ns; dividing by 10000000 gives seconds.
	# The seventh field is the full path of the program file (empty when Windows hides it).
	# The sixth field is the creation time in 100 ns ticks. With the PID it names one process for good,
	# because Windows reuses PIDs. It is empty when Windows reports no creation time.
	my $ps = q{powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Get-CimInstance Win32_Process | ForEach-Object { '{0}|{1}|{2}|{3}|{4}|{5}|{6}' -f \$_.ProcessId, \$_.ParentProcessId, \$_.Name, ((\$_.KernelModeTime + \$_.UserModeTime) / 10000000), \$_.WorkingSetSize, \$(if (\$_.CreationDate) { \$_.CreationDate.ToUniversalTime().Ticks } else { '' }), \$_.ExecutablePath }" 2>/dev/null};
	my $out = `$ps`;
	return status_win_parse_processes($out);
}

# Text lines "pid|parent|name|cpu_seconds|working_set|start_ticks|program_path" -> (\%cpu, \%ws, \%name, \%parent, \%born, \%path).
# A process without a start time is left out of %born, so it never counts as a known identity.
sub status_win_parse_processes
{
	my ($out) = @_;
	my (%cpu, %ws, %name, %parent, %born, %path);
	foreach my $line (split(/\r?\n/, defined $out ? $out : ''))
	{
		my @f = split(/\|/, $line, 7);
		# PID 0 is the System Idle Process: its "CPU time" is idle time, not work.
		next unless (@f >= 5 && $f[0] =~ /^\d+$/ && $f[0] > 0);
		$parent{$f[0]} = $f[1] + 0;
		$name{$f[0]}   = $f[2];
		$name{$f[0]}   =~ s/\.exe$//i;
		$cpu{$f[0]}    = $f[3] + 0;
		$ws{$f[0]}     = $f[4] + 0;
		$born{$f[0]}   = $f[5] if (defined $f[5] && $f[5] =~ /^\d+$/);
		$path{$f[0]}   = $f[6] if (defined $f[6] && $f[6] =~ /\S/);
	}
	return (\%cpu, \%ws, \%name, \%parent, \%born, \%path);
}

# CPU time of every thread of the given processes: pid => { tid => 100 ns ticks }.
# Source: Win32_PerfRawData_PerfProc_Thread, whose PercentProcessorTime is a running total in 100 ns units.
# Only the given PIDs are asked for, because the class lists every thread on the machine.
sub status_win_thread_snapshot
{
	my (@pids) = grep { /^\d+$/ } @_;
	return {} unless @pids;
	my $filter = join(' OR ', map { "IDProcess=$_" } @pids);
	my $ps = qq{powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Get-CimInstance Win32_PerfRawData_PerfProc_Thread -Filter '$filter' | ForEach-Object { '{0}|{1}|{2}' -f \\\$_.IDProcess, \\\$_.IDThread, \\\$_.PercentProcessorTime }" 2>/dev/null};
	return status_win_parse_threads(scalar `$ps`);
}

# Text lines "pid|tid|ticks" -> { pid => { tid => ticks } }.
sub status_win_parse_threads
{
	my ($out) = @_;
	my %ticks;
	foreach my $line (split(/\r?\n/, defined $out ? $out : ''))
	{
		next unless ($line =~ /^(\d+)\|(\d+)\|(\d+)\s*$/);
		$ticks{$1}{$2} = $3 + 0;
	}
	return \%ticks;
}

# The busiest thread of a server over the window, in cores (1.000 = one core fully busy); undef when
# unknown. The set of threads must be the same at both ends: a thread that started or ended in the
# window would make the figure wrong. Same rule as the Linux agent. $core_ticks is the number of
# 100 ns ticks one core gives in the window.
sub status_main_thread_cores
{
	my ($pids, $threads1, $threads2, $core_ticks) = @_;
	return undef unless ($core_ticks > 0);
	my $busiest;
	foreach my $pid (@$pids)
	{
		my $after = $threads2->{$pid} || {};
		return undef unless keys(%$after) && join(",", sort keys %$after) eq join(",", sort keys %{ $threads1->{$pid} || {} });
		foreach my $tid (keys %$after)
		{
			my $d = $after->{$tid} - $threads1->{$pid}{$tid};
			return undef if $d < 0;
			$busiest = $d if !defined $busiest || $d > $busiest;
		}
	}
	return @$pids ? undef : 0 unless defined $busiest;
	my $cores = $busiest / $core_ticks;
	return $cores > 1 ? 1 : $cores;
}

sub pid_union
{
	my %seen;
	return sort { $a <=> $b } grep { defined $_ && !$seen{$_}++ } @_;
}

# Raw usage of one server over the window: elapsed and cpu_seconds. A process is identified by PID plus
# its start time. A changed process tree, a missing start time, a reused PID or a counter that went
# backwards leaves the metric out (unknown). Windows process I/O counters include pipe and network
# traffic, so no I/O is reported here; the panel bounds storage with the volume figures instead.
sub process_window
{
	my ($first, $last, $first_detail, $last_detail, $elapsed) = @_;
	my @before = pid_union(@$first);
	my @after = pid_union(@$last);
	return {} unless @before && "@before" eq "@after" && $elapsed > 0;
	foreach my $pid (@after)
	{
		return {} unless defined $first_detail->{$pid}{born} && defined $last_detail->{$pid}{born}
			&& $first_detail->{$pid}{born} eq $last_detail->{$pid}{born};
	}
	my %out = (elapsed => $elapsed);
	my $sum = 0;
	foreach my $pid (@after)
	{
		my ($old, $new) = ($first_detail->{$pid}{cpu_seconds}, $last_detail->{$pid}{cpu_seconds});
		if (!defined $old || !defined $new || $new < $old) { undef $sum; last; }
		$sum += $new - $old;
	}
	$out{cpu_seconds} = $sum if defined $sum;
	return \%out;
}

sub status_top_five
{
	my ($hash, $name, $scale) = @_;
	my @rows = sort { $b->[1] <=> $a->[1] } grep { $_->[1] > 0 } map { [$_, $hash->{$_}] } keys %$hash;
	my @out;
	foreach my $row (@rows[0 .. ($#rows < 4 ? $#rows : 4)])
	{
		last unless defined $row;
		my $pid = $row->[0];
		my $label = defined $name->{$pid} ? $name->{$pid} : '?';
		$label =~ s/[|\r\n]//g;
		push @out, sprintf("%d|%s|%s", $pid, substr($label, 0, 60), $scale ? sprintf("%.2f", $row->[1] * $scale) : $row->[1]);
	}
	return @out;
}

sub status_read_netstat_bytes
{
	my $out = `netstat -e 2>nul`;
	return (0, 0) unless (defined $out && $out =~ /^Bytes\s+(\d+)\s+(\d+)/m);
	return ($1, $2);
}

# One reading of the game drive: its volume serial number and the cumulative disk counters.
# Counters come from Win32_PerfRawData_PerfDisk_LogicalDisk, which are running totals:
#   bytes read, bytes written, reads, writes, average-time ticks, transfers behind that average, ticks per second.
# Text line: "serial|read_bytes|write_bytes|read_ops|write_ops|lat_ticks|lat_transfers|ticks_per_second".
# Empty when Windows cannot give the counters (some hosts have broken performance counters).
sub status_win_volume_snapshot
{
	my ($drive) = @_;
	return {} unless (defined $drive && $drive =~ /^[A-Za-z]:$/);
	my $ps = qq{powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "\\\$l = Get-CimInstance Win32_LogicalDisk -Filter 'DeviceID=\\"$drive\\"'; \\\$p = Get-CimInstance Win32_PerfRawData_PerfDisk_LogicalDisk -Filter 'Name=\\"$drive\\"'; if (\\\$l -and \\\$p) { '{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}' -f \\\$l.VolumeSerialNumber, \\\$p.DiskReadBytesPersec, \\\$p.DiskWriteBytesPersec, \\\$p.DiskReadsPersec, \\\$p.DiskWritesPersec, \\\$p.AvgDisksecPerTransfer, \\\$p.AvgDisksecPerTransfer_Base, \\\$p.Frequency_PerfTime }" 2>/dev/null};
	return status_win_parse_volume(scalar `$ps`);
}

# Text of status_win_volume_snapshot -> { serial, read_bytes, write_bytes, read_ops, write_ops, lat_ticks, lat_transfers, freq }.
# Anything that is not exactly eight fields with a plain serial and plain numbers gives an empty hash.
sub status_win_parse_volume
{
	my ($out) = @_;
	return {} unless defined $out;
	my ($line) = grep { /\S/ } split(/\r?\n/, $out);
	return {} unless defined $line;
	my @f = split(/\|/, $line, -1);
	return {} unless (@f == 8 && $f[0] =~ /^[0-9A-Fa-f]{1,16}$/);
	foreach my $n (@f[1 .. 7]) { return {} unless $n =~ /^\d+$/; }
	my %v;
	@v{qw(serial read_bytes write_bytes read_ops write_ops lat_ticks lat_transfers freq)} = (uc $f[0], map { $_ + 0 } @f[1 .. 7]);
	return \%v;
}

# Rates over a window from two volume snapshots. A key is left out when it cannot be trusted:
# the drive changed, a counter went backwards (reset or wrapped), or there was no time.
sub status_win_volume_rates
{
	my ($a, $b, $elapsed) = @_;
	return {} unless ($elapsed > 0 && ref $a eq 'HASH' && ref $b eq 'HASH' && $a->{serial} && defined $b->{serial}
		&& $a->{serial} eq $b->{serial} && $a->{freq} && $a->{freq} == $b->{freq});
	my %d;
	foreach my $k (qw(read_bytes write_bytes read_ops write_ops lat_ticks lat_transfers))
	{
		return {} unless defined $a->{$k} && defined $b->{$k} && $b->{$k} >= $a->{$k};
		$d{$k} = $b->{$k} - $a->{$k};
	}
	my %rate = (read_bps => $d{read_bytes} / $elapsed, write_bps => $d{write_bytes} / $elapsed,
		iops => ($d{read_ops} + $d{write_ops}) / $elapsed);
	$rate{latency_ms} = 1000 * ($d{lat_ticks} / $a->{freq}) / $d{lat_transfers} if $d{lat_transfers} > 0;
	return \%rate;
}

# The machine-level report the panel places servers with ("resource_host" in status_sample).
# Windows has no cgroup, so what the agent can truthfully report is what this Windows (physical or
# virtual machine) sees. Whatever a guest cannot see is stated in "limits", and is part of the host
# fingerprint, so a change invalidates the calibration. Returns undef whenever a figure the panel
# depends on is not known, and the panel then keeps the host closed. Nothing is guessed or set to 0.
# Arguments: inventory (InventoryWin), drive, game_root, os_cpus, cpu totals before and after, volume rates and serial.
sub status_win_host
{
	my (%a) = @_;
	my $inv = $a{inventory};
	return undef unless (ref $inv eq 'HASH' && ref $inv->{cpu} eq 'HASH' && ref $inv->{memory} eq 'HASH' && ($inv->{platform} || '') eq 'windows');
	my $logical = $inv->{cpu}{logical_cpus_allowed};
	my $vol = (ref $inv->{storage} eq 'HASH' && ref $inv->{storage}{game_volume} eq 'HASH') ? $inv->{storage}{game_volume} : {};
	my $rates = $a{rates} || {};
	return undef unless (defined $logical && $logical > 0 && defined $inv->{cpu}{model} && defined $inv->{kernel}
		&& defined $inv->{cpu}{hypervisor_flag} && defined $a{serial} && $a{serial} ne '' && defined $a{game_root}
		&& defined $a{drive} && defined $vol->{mount} && uc($vol->{mount}) eq uc($a{drive})
		&& defined $vol->{total_bytes} && defined $vol->{available_bytes} && defined $inv->{memory}{total_mib});

	my %host = (version => 2, platform => 'windows', game_root => $a{game_root}, inventory => $inv,
		volume => uc($a{drive}) . '-' . $a{serial}, disk_total => $vol->{total_bytes} + 0, disk_available => $vol->{available_bytes} + 0,
		mem_total => $inv->{memory}{total_mib} * 1048576);
	$host{mem_available} = $inv->{memory}{available_mib} * 1048576 if defined $inv->{memory}{available_mib};
	$host{$_} = $rates->{$_} foreach grep { defined $rates->{$_} } qw(read_bps write_bps iops latency_ms);

	# Busy CPUs from /proc/stat, only if Cygwin sees the same number of CPUs as Windows does.
	my ($total1, $idle1, $total2, $idle2) = @a{qw(total1 idle1 total2 idle2)};
	if (defined $total1 && defined $total2 && defined $idle1 && defined $idle2 && $a{os_cpus} && $a{os_cpus} == $logical
		&& $total2 > $total1 && $idle2 >= $idle1)
	{
		$host{busy_cpus} = $logical * (1 - ($idle2 - $idle1) / ($total2 - $total1));
	}

	# Known limits. The agent applies none; the hypervisor's own limits cannot be seen from inside.
	$host{limits} = {
		source => 'windows_visible_capacity',
		virtualization => $inv->{cpu}{hypervisor_flag} ? 'hypervisor_present' : 'none',
		logical_cpus => $logical + 0,
		agent_applied_caps => 'none',
		host_side_cpu_memory_limits => $inv->{cpu}{hypervisor_flag} ? 'not_visible_from_guest' : 'none',
		cpu_steal => 'not_reported',
		process_io => 'not_reported',
	};
	return \%host;
}

# Text of "df -kP <folder>" -> (total bytes, used bytes). (0, 0) when the line cannot be read.
sub status_parse_df
{
	my ($text) = @_;
	return (0, 0) unless defined $text;
	foreach my $line (reverse split(/\r?\n/, $text))
	{
		# Name, 1K blocks, used, available, percent, mount point. The name may hold spaces, so count from the right.
		next unless $line =~ /^(.*?)\s+(\d+)\s+(\d+)\s+(\d+)\s+\d+%\s+/;
		return ($2 * 1024, $3 * 1024);
	}
	return (0, 0);
}

# Text of "fsutil volume diskfree X:" -> (total bytes, used bytes). (0, 0) when a line is missing.
# Numbers may have comma digit groups: "Total bytes : 549,081,575,424 (511.4 GB)".
sub status_parse_fsutil
{
	my ($text) = @_;
	return (0, 0) unless defined $text;
	my ($total, $free);
	foreach my $line (split(/\r?\n/, $text))
	{
		if ($line =~ /^\s*Total free bytes\s*:\s*([\d,]+)/i) { ($free = $1) =~ s/,//g; }
		elsif ($line =~ /^\s*Total bytes\s*:\s*([\d,]+)/i) { ($total = $1) =~ s/,//g; }
	}
	return (0, 0) unless (defined $total && defined $free && $total > 0 && $free <= $total);
	return ($total + 0, $total - $free);
}

# Disk size of the drive that holds a Windows path -> (total bytes, used bytes, error text).
# The error text is empty when it worked. Tries Windows fsutil first, then df, then "dir" (free space only,
# so it can explain the problem but never gives a total).
sub status_win_disk
{
	my ($win_path) = @_;
	local $SIG{CHLD} = 'DEFAULT';
	return (0, 0, 'no drive letter in game path') unless (defined $win_path && $win_path =~ /^([A-Za-z]):/);
	my $drive = uc($1) . ':';
	my @errors;

	my $sysroot = $ENV{SYSTEMROOT} || 'C:\\Windows';
	my $sysroot_posix = Cygwin::win_to_posix_path($sysroot);
	$sysroot_posix = '/cygdrive/c/Windows' unless (defined $sysroot_posix && $sysroot_posix ne '');
	my $out = `"$sysroot_posix/System32/fsutil.exe" volume diskfree $drive 2>&1`;
	my $code = $? >> 8;
	my ($total, $used) = status_parse_fsutil($out);
	return ($total, $used, '') if $total > 0;
	push @errors, "fsutil exit $code: " . status_first_line($out);

	my $games_posix = Cygwin::win_to_posix_path($win_path);
	$out = `df -kP "$games_posix" 2>&1`;
	$code = $? >> 8;
	($total, $used) = status_parse_df($out);
	return ($total, $used, '') if $total > 0;
	push @errors, "df exit $code: " . status_first_line($out);

	$out = `cmd /c dir $drive\\ 2>&1`;
	$code = $? >> 8;
	my $free = ($out =~ /([\d,.]+)\s+bytes free/i) ? $1 : 'unknown';
	push @errors, "dir exit $code, free $free, total unknown";
	return (0, 0, substr(join('; ', @errors), 0, 200));
}

# First line of some command output, without newlines, for short error messages.
sub status_first_line
{
	my ($text) = @_;
	return '' unless defined $text;
	my ($line) = grep { /\S/ } split(/\r?\n/, $text);
	$line = '' unless defined $line;
	$line =~ s/[\r\n]+//g;
	return $line;
}

# Process ids whose program file is inside a folder. A launcher can start the real game outside its own
# process tree (it exits, or the game detaches), so the folder is the second way to find the game.
# $paths is pid => full path of the program file. Windows paths ignore case and use either slash.
sub status_pids_under_dir
{
	my ($dir, $paths, $ignore_case) = @_;
	return () unless (defined $dir && $dir ne '' && ref $paths eq 'HASH');
	my $prefix = $dir;
	$prefix =~ s{\\}{/}g;
	$prefix =~ s{/+$}{};
	$prefix = lc $prefix if $ignore_case;
	my @found;
	foreach my $pid (keys %$paths)
	{
		my $path = $paths->{$pid};
		next unless defined $path;
		$path =~ s{\\}{/}g;
		$path = lc $path if $ignore_case;
		push @found, $pid if index($path, "$prefix/") == 0;
	}
	return sort { $a <=> $b } @found;
}

# The game key of a server (for example "arma2oa_win32"), from the startup file written when it was started.
# Empty when there is none. A startup file is "<home id>,<path>,<exe>,<run dir>,,<port>,<ip>,<cpu>,<nice>,,,<game key>,<log>".
sub status_game_key
{
	my ($startup_dir, $home_id) = @_;
	opendir(my $dh, $startup_dir) or return '';
	my @files = grep { !/^\./ && -f "$startup_dir/$_" } readdir($dh);
	closedir($dh);
	foreach my $file (@files)
	{
		open(my $fh, '<', "$startup_dir/$file") or next;
		my $line = <$fh>;
		close($fh);
		next unless defined $line;
		my @f = split(/,/, $line, 13);
		return $f[11] if (@f >= 12 && $f[0] eq $home_id && $f[11] =~ /^[\w.-]+$/);
	}
	return '';
}

sub status_sample
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($status_sample) = decrypt_params(@_);
	if (!defined $status_sample || $status_sample ne "status_sample")
	{
		logger("Invalid parameter '" . (defined $status_sample ? $status_sample : '') . "' given for status_sample function.");
		return -1;
	}

	require Time::HiRes;
	my ($total1, $idle1, $cores) = status_read_cpu_totals();
	my ($game_drive) = (GAME_HOMES_WIN =~ /^([A-Za-z]:)/);
	# The drive counters are timed on their own, because this PowerShell call takes a moment too.
	my $va0 = Time::HiRes::time();
	my $volume_a = status_win_volume_snapshot($game_drive);
	my $va1 = Time::HiRes::time();

	# Two process snapshots one second apart. Each is timed from before to after the call, and the
	# midpoint stands for the moment it was read, so the Get-Process run time does not skew the window.
	my $t0 = Time::HiRes::time();
	my ($cpu_a, $ws_a, $name_a, $parent_a, $born_a, $path_a) = status_win_proc_snapshot();
	# The busiest-thread figure needs the thread times of the game processes at both ends of the window.
	# The processes of a server are looked up first, then only their threads are read.
	my $running_a = status_running_homes($ws_a, $parent_a, $path_a);
	my @game_pids = map { @{ $_->{pids} } } values %$running_a;
	my $threads_a = status_win_thread_snapshot(@game_pids);
	my $t1 = Time::HiRes::time();
	Time::HiRes::usleep(1000000);
	my $t2 = Time::HiRes::time();
	my ($cpu_b, $ws_b, $name_b, $parent_b, $born_b, $path_b) = status_win_proc_snapshot();
	my $running_b = status_running_homes($ws_b, $parent_b, $path_b);
	my $threads_b = status_win_thread_snapshot(@game_pids);
	my $t3 = Time::HiRes::time();
	my $elapsed = (($t2 + $t3) / 2) - (($t0 + $t1) / 2);
	my ($total2, $idle2) = status_read_cpu_totals();
	my $vb0 = Time::HiRes::time();
	my $volume_b = status_win_volume_snapshot($game_drive);
	my $vb1 = Time::HiRes::time();

	my $machine_seconds = $elapsed * ($cores || 1);
	my %cpu_delta;
	if ($machine_seconds > 0)
	{
		foreach my $pid (keys %$cpu_b)
		{
			next unless exists $cpu_a->{$pid};
			my $d = $cpu_b->{$pid} - $cpu_a->{$pid};
			$cpu_delta{$pid} = $d if $d > 0;
		}
	}
	my $cpu_scale = $machine_seconds > 0 ? 100 / $machine_seconds : 0;
	my @top_cpu = status_top_five(\%cpu_delta, $name_b, $cpu_scale);
	my @top_ram = status_top_five($ws_b, $name_b, 0);
	# 100 ns ticks one core gives in the window.
	my $core_ticks = $elapsed * 10000000;
	my %detail_a = status_win_cpu_detail($cpu_a, $born_a);
	my %detail_b = status_win_cpu_detail($cpu_b, $born_b);
	my @homes = status_home_lines($running_b, $running_a, \%cpu_delta, $cpu_scale, $ws_b,
		$threads_a, $threads_b, $core_ticks, \%detail_a, \%detail_b, $elapsed);

	my $uptime = 0;
	if (open(my $fh, '<', '/proc/uptime')) { my $l = <$fh>; close($fh); $uptime = (defined $l && $l =~ /^(\d+)/) ? $1 : 0; }

	my ($rx, $tx) = status_read_netstat_bytes();

	my %mem;
	if (open(my $fh, '<', '/proc/meminfo'))
	{
		while (my $line = <$fh>) { $mem{$1} = $2 if ($line =~ /^(\w+):\s+(\d+)\s+kB/); }
		close($fh);
	}
	my $mem_total = ($mem{MemTotal} || 0) * 1024;
	my $mem_avail = defined $mem{MemAvailable}
		? $mem{MemAvailable} * 1024
		: (($mem{MemFree} || 0) + ($mem{Buffers} || 0) + ($mem{Cached} || 0)) * 1024;
	my $mem_used = $mem_total - $mem_avail;
	$mem_used = 0 if $mem_used < 0;

	# Storage: the drive that holds the game homes (fsutil first, df as fallback; see status_win_disk).
	my ($disk_total, $disk_used, $disk_error) = status_win_disk(GAME_HOMES_WIN);
	if ($disk_total == 0)
	{
		# Also tell the service err log, at most once an hour.
		our $disk_error_logged;
		if (!$disk_error_logged || time() - $disk_error_logged >= 3600)
		{
			print STDERR "disk_error=$disk_error\n";
			$disk_error_logged = time();
		}
	}

	# Inventory is read last so its free memory and free disk space are current. Any failure leaves
	# the host report out, which keeps this machine closed for placement.
	my $inventory = eval { collect_windows_inventory(game_path => GAME_HOMES_WIN, run_ps => \&GameManagerWin::run_ps) };
	my $volume_rates = status_win_volume_rates($volume_a, $volume_b, (($vb0 + $vb1) / 2) - (($va0 + $va1) / 2));
	my $host = defined $game_drive ? status_win_host(inventory => $inventory, drive => $game_drive, game_root => GAME_HOMES_WIN,
		serial => $volume_b->{serial}, rates => $volume_rates, os_cpus => $cores,
		total1 => $total1, idle1 => $idle1, total2 => $total2, idle2 => $idle2) : undef;

	my $out = "1;\n";
	$out .= "resource_host=" . encode_json($host) . "\n" if $host;
	$out .= "cores=$cores\n";
	$out .= "uptime=$uptime\n";
	$out .= "load1=\n";
	$out .= "cpu_total=$total2\n";
	$out .= "cpu_idle=$idle2\n";
	$out .= "net_rx=$rx\n";
	$out .= "net_tx=$tx\n";
	$out .= "mem_total=$mem_total\n";
	$out .= "mem_used=$mem_used\n";
	$out .= "disk_total=$disk_total\n";
	$out .= "disk_used=$disk_used\n";
	$out .= "disk_error=$disk_error\n" if $disk_total == 0;
	my $baseline = status_baseline();
	$out .= "baseline=$baseline\n" if $baseline ne '';
	for my $i (1 .. scalar(@top_cpu)) { $out .= "proc_cpu.$i=$top_cpu[$i - 1]\n"; }
	for my $i (1 .. scalar(@top_ram)) { $out .= "proc_ram.$i=$top_ram[$i - 1]\n"; }
	$out .= "$_\n" foreach @homes;
	return $out;
}

# Every game server that has a status file: home id => { dir, state, pids }.
# pids are the game process and the bot (BEC) with all their children, plus any process running a program
# from the server's own folder (the real game when a launcher started it outside its tree).
# Empty when the server is stopped.
sub status_running_homes
{
	my ($ws, $parent, $paths) = @_;
	my %running;
	opendir(my $dh, GAME_HOMES_WIN) or return \%running;
	my @ids = sort { $a <=> $b } grep { /^\d+$/ && -e GAME_HOMES_WIN . "\\$_\\status" } readdir($dh);
	closedir($dh);
	foreach my $id (@ids)
	{
		my $state = gm()->read_state($id);
		my $bot = gm()->read_state("$id-bot");
		my @tree = (status_pid_tree($state->{pid}, $ws, $parent), status_pid_tree($bot->{pid}, $ws, $parent));
		# Only while the server is running; a stopped server has no process to find.
		my @in_folder = $state->{pid} ? status_pids_under_dir(GAME_HOMES_WIN . "\\$id", $paths, 1) : ();
		foreach my $pid (@in_folder) { push @tree, status_pid_tree($pid, $ws, $parent); }
		$running{$id} = {
			dir   => Cygwin::win_to_posix_path(GAME_HOMES_WIN . "\\$id"),
			state => $state->{state},
			pids  => [ pid_union(@tree) ],
		};
	}
	return \%running;
}

# Per-process readings for process_window: pid => { born (start ticks), cpu_seconds }.
# A process with no start time has no entry, so process_window treats it as unknown.
sub status_win_cpu_detail
{
	my ($cpu, $born) = @_;
	my %detail;
	foreach my $pid (keys %$born)
	{
		next unless exists $cpu->{$pid};
		$detail{$pid} = { born => $born->{$pid}, cpu_seconds => $cpu->{$pid} };
	}
	return %detail;
}

# Two lines per game server with a status file, the same as the Linux agent:
#   home.<id>=<state>|<cpu percent of the machine>|<RAM bytes>|<disk bytes>|<when the disk was measured>|<main thread cores>
#   usage.<id>=<json>   raw telemetry for the same window, never percentages (see PANEL_INTEGRATION.md)
# CPU and RAM add up the game process and the bot (BEC) with all their child processes.
# Nothing is invented: a figure that could not be read for the whole window is left out.
sub status_home_lines
{
	my ($running, $first_running, $cpu_delta, $cpu_scale, $ws, $threads1, $threads2, $core_ticks, $first_detail, $last_detail, $elapsed) = @_;
	my @lines;
	foreach my $id (sort { $a <=> $b } keys %$running)
	{
		my $home = $running->{$id};
		my ($cpu, $ram) = (0, 0);
		foreach my $pid (@{ $home->{pids} })
		{
			$cpu += ($cpu_delta->{$pid} || 0) * $cpu_scale;
			$ram += $ws->{$pid} || 0;
		}
		my $main = status_main_thread_cores($home->{pids}, $threads1, $threads2, $core_ticks);
		my ($disk, $disk_at) = status_home_disk($home->{dir});
		my $raw = process_window($first_running->{$id}{pids} || [], $home->{pids}, $first_detail, $last_detail, $elapsed);
		$raw->{thread_rate} = $main if defined $main && defined $raw->{cpu_seconds};
		$raw->{version} = 2;
		$raw->{home_id} = $id + 0;
		my $game_key = status_game_key(GAME_STARTUP_DIR, $id);
		$raw->{game_key} = $game_key if $game_key ne '';
		$raw->{backend} = 'native';
		# The panel reads storage from the volume figures when this is not linux_storage_bytes.
		$raw->{io_kind} = 'windows_process_transfer_not_reported';
		my $build = status_install_build($home->{dir});
		$raw->{build} = $build if defined $build;
		push @lines, "usage.$id=" . encode_json($raw);
		push @lines, sprintf("home.%d=%s|%.2f|%d|%s|%s|%s", $id, $home->{state}, $cpu, $ram, $disk, $disk_at,
			defined $main ? sprintf("%.3f", $main) : '');
	}
	return @lines;
}

# A process and all its children, only if the process is running now. Empty for a stopped server.
sub status_pid_tree
{
	my ($root, $ws, $parent) = @_;
	return () unless (defined $root && $root =~ /^\d+$/ && $root > 0 && exists $ws->{$root});
	my @tree = ($root);
	for (my $i = 0; $i < @tree; $i++)
	{
		my $pid = $tree[$i];
		push @tree, grep { $parent->{$_} == $pid && $_ != $pid } keys %$parent;
	}
	return @tree;
}

# The installed Steam build of a server as "<appid>:<buildid>", read from the appmanifest files in the
# home (the same as the Linux agent). Undef unless exactly one build is found, so the panel never
# groups different builds together by guesswork.
sub status_install_build
{
	my ($home) = @_;
	opendir(my $dh, $home) or return undef;
	my @dirs = ($home, map { "$home/$_" } grep { /^[\w.-]+$/ && !/^\./ && -d "$home/$_" && !-l "$home/$_" } readdir $dh);
	closedir $dh;
	my @builds;
	foreach my $dir (@dirs)
	{
		my $steam = "$dir/steamapps";
		next if -l $steam;
		opendir(my $apps, $steam) or next;
		foreach my $file (grep { /^appmanifest_\d+\.acf$/ } readdir $apps)
		{
			next unless -f "$steam/$file" && !-l "$steam/$file";
			open(my $fh, '<', "$steam/$file") or next;
			my $buf;
			read($fh, $buf, 65536);
			close $fh;
			my ($app) = $file =~ /(\d+)/;
			push @builds, "$app:$1" if $buf =~ /"buildid"\s+"(\d+)"/;
		}
		closedir $apps;
	}
	return @builds == 1 ? $builds[0] : undef;
}

# Size of a game server folder, from the disk-usage file in it ("<epoch> <bytes>").
# Measuring a big folder takes a while, so it runs in the background at most once an hour
# and this returns the last result. Empty values until the first measurement is done.
# How often a game folder's size is measured, and how often the server baseline runs.
use constant STATUS_DISK_EVERY     => 86400;
use constant STATUS_BASELINE_EVERY => 86400;

# Number of logical CPUs from /proc/cpuinfo (Cygwin's sysconf has no core count), at least 1.
sub status_core_count
{
    my $n = 0;
    if (open(my $fh, '<', '/proc/cpuinfo')) { while (<$fh>) { $n++ if /^processor\s*:/; } close($fh); }
    return $n || 1;
}

# True when the machine is too busy for background disk work: the 1-minute load (Cygwin's
# /proc/loadavg) is above the number of cores times $share.
sub status_machine_busy
{
    my ($share) = @_;
    my $cores = status_core_count();
    open(my $fh, '<', '/proc/loadavg') or return 0;
    my $line = <$fh>;
    close($fh);
    return 0 unless defined $line && $line =~ /^(\S+)/;
    return $1 > $cores * $share ? 1 : 0;
}

# When a game was last installed or updated (epoch, 0 when unknown): the newest SteamCMD app
# manifest of the server, which SteamCMD rewrites on every update. A few stat calls, no walk.
sub status_home_installed_at
{
    my ($home_dir) = @_;
    my $newest = 0;
    foreach my $file (glob("'$home_dir/gamefiles/steamapps/appmanifest_'*.acf"), glob("'$home_dir/steamapps/appmanifest_'*.acf")) {
        my $mtime = (stat($file))[9] || 0;
        $newest = $mtime if $mtime > $newest;
    }
    return $newest;
}

# Size of a game folder in bytes and when it was measured (epoch). Measured at most once a day
# per game and again after an update, one folder at a time for the whole machine, in the
# background at the lowest priority (Cygwin nice 19 = Windows idle priority class), and not
# started while the machine is busy. Returns the cached value meanwhile.
sub status_home_disk
{
	my ($home_dir) = @_;
	my $cache = "$home_dir/disk-usage";
	my ($at, $bytes) = ('', '');
	if (open(my $fh, '<', $cache))
	{
		my $line = <$fh>;
		close($fh);
		($at, $bytes) = ($1, $2) if (defined $line && $line =~ /^(\d+) (\d+)/);
	}
	return ($bytes, $at) if $at ne '' && time() - $at < STATUS_DISK_EVERY && status_home_installed_at($home_dir) <= $at;
	return ($bytes, $at) if status_machine_busy(1);
	# One measurement at a time on the whole machine (the marker is dropped after an hour in case it was left behind).
	my $running = AGENT_RUN_DIR . '/disk-usage.running';
	return ($bytes, $at) if -e $running && (time() - (stat($running))[9]) < 3600;
	system("touch '$running' && ( b=\$(nice -n 19 du -sb '$home_dir' 2>/dev/null | cut -f1); [ -n \"\$b\" ] && echo \"\$(date +%s) \$b\" > '$cache'; rm -f '$running' ) >/dev/null 2>&1 &");
	return ($bytes, $at);
}

# The server baseline, measured once a day at a quiet moment in the background at the lowest
# priority: disk write speed and fsync latency on the game drive, a single-thread CPU score and
# the CPU model. Returns the last result as JSON text ('' before the first one).
sub status_baseline
{
	my $file = AGENT_RUN_DIR . '/baseline.json';
	my $last = '';
	if (open(my $fh, '<', $file)) { local $/; $last = <$fh>; $last = '' unless defined $last; close($fh); chomp $last; }
	my $age = -f $file ? time() - (stat($file))[9] : STATUS_BASELINE_EVERY;
	return $last if $age < STATUS_BASELINE_EVERY;
	return $last if status_machine_busy($age < STATUS_BASELINE_EVERY + 6 * 3600 ? 0.25 : 0.5);
	my $running = AGENT_RUN_DIR . '/baseline.running';
	return $last if -e $running && (time() - (stat($running))[9]) < 3600;
	open(my $mark, '>', $running) or return $last;
	close($mark);
	my $pid = fork();
	if (defined $pid && !$pid)
	{
		open(STDIN, '<', '/dev/null');
		open(STDOUT, '>', '/dev/null');
		open(STDERR, '>', '/dev/null');
		POSIX::nice(19);
		my $volume = `cygpath -u '@{[GAME_HOMES_WIN]}' 2>/dev/null`;
		chomp $volume;
		my $result = status_measure_baseline($volume ne '' ? $volume : GAME_HOMES_WIN);
		if ($result && open(my $fh, '>', "$file.tmp"))
		{
			print $fh JSON::PP->new->canonical->encode($result) . "\n";
			rename("$file.tmp", $file) if close($fh);
		}
		unlink($running);
		POSIX::_exit(0);
	}
	unlink($running) unless defined $pid;
	return $last;
}

# The measurements themselves (also called by the tests). Writes and removes one 8 MB file.
sub status_measure_baseline
{
    my ($volume) = @_;
    require Time::HiRes;
    require IO::Handle;
    my %r = (measured_at => time(), volume => $volume);
    if (open(my $fh, '<', '/proc/cpuinfo')) {
        while (my $line = <$fh>) { if ($line =~ /^model name\s*:\s*(.+?)\s*$/) { $r{cpu_model} = $1; last; } }
        close($fh);
    }
    $r{cores} = status_core_count();
    # CPU: SHA-256 rounds over 64 KB in one second on one thread.
    my $block = 'x' x 65536;
    my ($n, $t0) = (0, Time::HiRes::time());
    while (Time::HiRes::time() - $t0 < 1) { Digest::SHA::sha256($block) for 1 .. 16; $n += 16; }
    $r{cpu_score} = int($n * 64 / (Time::HiRes::time() - $t0));    # KB hashed per second
    # Disk: 8 MB written and flushed, then 32 flushed 4 KB writes for the latency.
    my $path = "$volume/.gse-baseline.$$";
    if (sysopen(my $fh, $path, O_WRONLY | O_CREAT | O_EXCL, 0600)) {
        my $mb = 'b' x 1048576;
        my $t = Time::HiRes::time();
        my $ok = 1;
        for (1 .. 8) { $ok = 0 unless syswrite($fh, $mb) == 1048576; }
        $ok = 0 unless IO::Handle::sync($fh);
        my $dt = Time::HiRes::time() - $t;
        $r{disk_write_mb_s} = sprintf('%.1f', 8 / $dt) + 0 if $ok && $dt > 0;
        my @lat;
        my $small = 'c' x 4096;
        for (1 .. 32) {
            $t = Time::HiRes::time();
            last unless syswrite($fh, $small) == 4096 && IO::Handle::sync($fh);
            push @lat, Time::HiRes::time() - $t;
        }
        if (@lat) {
            @lat = sort { $a <=> $b } @lat;
            my $sum = 0; $sum += $_ for @lat;
            $r{fsync_ms_avg} = sprintf('%.2f', 1000 * $sum / @lat) + 0;
            $r{fsync_ms_p95} = sprintf('%.2f', 1000 * $lat[int(0.95 * $#lat)]) + 0;
        }
        close($fh);
        unlink($path);
    } else {
        $r{error} = "cannot write to $volume";
    }
    return \%r;
}

### Return -1 In case of invalid param
### Return 1;content in case of success
sub mon_stats
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($mon_stats) = decrypt_params(@_);
	if ($mon_stats ne "mon_stats")
	{
		logger "Invalid parameter '$mon_stats' given for $mon_stats function.";
		return -1;
	}

	my @disk			= `df -hP -x tmpfs`;
	my $encoded_content = encode_list(@disk);
	my @uptime		  = `net stats srv`;
	$encoded_content .= encode_list(@uptime);
	return "1;$encoded_content";
}

# ---------------------------------------------------------------------------
# restic job runner for the panel's self-service backup / restore (Cygwin agent).
#
# Secrets (RESTIC_REPOSITORY, RESTIC_PASSWORD) arrive XXTEA-encrypted like every
# other RPC parameter and reach restic only through its environment. They never
# appear in argv, in the job log, or in any file on disk.
#
# argv is checked against an allowlist of exact shapes, one per operation the
# panel needs. Anything else is refused. Backup paths must sit under the game
# home root.
#
# A job runs detached from the RPC request (double fork: the supervisor is
# re-parented to init, so the agent never has to reap it). Its state stays in the
# job directory until the panel reads it. A job whose supervisor is gone and that
# has no recorded result is reported as 'lost'.
# ---------------------------------------------------------------------------
use constant RESTIC_JOB_ROOT    => ($ENV{RESTIC_JOB_ROOT} || '/restic-jobs');
use constant RESTIC_HOME_ROOT   => GAME_HOMES_WIN;
use constant RESTIC_OUTPUT_TAIL => 65536;

# A sub, not a file-scope hash: the RPC daemon serves requests before the
# file-scope statements below its start have run, so a hash assigned there is empty.
sub restic_env_key_ok
{
	my ($k) = @_;
	return ($k eq "RESTIC_REPOSITORY" || $k eq "RESTIC_PASSWORD") ? 1 : 0;
}

sub restic_job_id_ok
{
	my ($job_id) = @_;
	return (defined $job_id && $job_id =~ /^[a-f0-9]{32}\z/) ? 1 : 0;
}

sub restic_job_dir
{
	my ($job_id) = @_;
	return RESTIC_JOB_ROOT . "/$job_id";
}

sub restic_job_slurp
{
	my ($path) = @_;
	open(my $fh, '<', $path) or return undef;
	local $/;
	my $data = <$fh>;
	close($fh);
	return $data;
}

sub restic_job_write_file
{
	my ($path, $data) = @_;
	open(my $fh, '>', "$path.tmp") or return 0;
	print $fh $data;
	close($fh);
	return rename("$path.tmp", $path) ? 1 : 0;
}

sub restic_bin_path
{
	return $ENV{RESTIC_BIN} if ($ENV{RESTIC_BIN} && -f $ENV{RESTIC_BIN} && -x $ENV{RESTIC_BIN});
	foreach my $candidate ('/usr/bin/restic', '/usr/local/bin/restic', '/bin/restic.exe')
	{
		return $candidate if (-f $candidate && -x $candidate);
	}
	return undef;
}

# Paths restic may touch: a game server folder (<home root>\<digits>) or a path inside one.
# restic.exe is native Windows, so these are real Windows paths; no Cygwin paths and no '.' or '..' segments.
sub restic_arg_home_path_ok
{
	my ($path) = @_;
	return 0 unless (defined $path && length($path) <= 4096);
	my $root = RESTIC_HOME_ROOT;
	return 0 unless ($path =~ /\A\Q$root\E\\[0-9]{1,10}(?:\\[^\\\/:*?"<>|\x00-\x1f]+)*\z/);
	foreach my $seg (split /\\/, $path) { return 0 if ($seg eq '.' || $seg eq '..'); }
	return 1;
}

# The only restic invocations the panel uses. The repository is never an argument:
# it comes from RESTIC_REPOSITORY.
sub restic_job_argv_ok
{
	my ($argv) = @_;
	return 0 unless (ref($argv) eq 'ARRAY' && @$argv >= 2 && $argv->[0] eq 'restic');
	foreach my $arg (@$argv)
	{
		return 0 if (!defined($arg) || ref($arg) || $arg =~ /\x00/);
	}
	# Optional upload cap: restic --limit-upload <KiB/s> backup ... (flag must come before the subcommand).
	my @list = @$argv;
	if (@list >= 3 && $list[1] eq '--limit-upload')
	{
		return 0 unless ($list[2] =~ /^[0-9]{1,5}\z/ && $list[2] >= 256 && $list[2] <= 8192);
		splice(@list, 1, 2);
	}
	return 0 unless (@list >= 2);
	my ($sub, @args) = @list[1 .. $#list];

	if ($sub eq 'init')
	{
		return (@args == 0) ? 1 : 0;
	}
	if ($sub eq 'cat')
	{
		return (@args == 1 && $args[0] eq 'config') ? 1 : 0;
	}
	if ($sub eq 'backup')
	{
		# backup <game folder> --exclude <game folder>\restic-restore --tag <kind> --tag home-N --json
		# The exclude keeps restore staging out of the next backup.
		return (@args == 8
			&& restic_arg_home_path_ok($args[0])
			&& $args[1] eq '--exclude' && $args[2] eq $args[0] . '\restic-restore'
			&& $args[3] eq '--tag' && ($args[4] eq 'baseline' || $args[4] eq 'customer' || $args[4] eq 'switch')
			&& $args[5] eq '--tag' && $args[6] =~ /^home-[0-9]{1,10}\z/
			&& $args[7] eq '--json') ? 1 : 0;
	}
	if ($sub eq 'restore')
	{
		# In place: restore <snapshot>:/C/GSE/.../<id> --target C:\GSE\...\<id> --delete
		# restic names a Windows path inside a snapshot as /<drive>/<folders with slashes>.
		# Puts the folder back exactly as it was in the snapshot (files added since are removed).
		if (@args == 4 && $args[0] =~ /^([a-f0-9]{8,64}):(.+)\z/s)
		{
			my $src = $2;
			my $target = $args[2];
			return 0 unless ($args[1] eq '--target' && $args[3] eq '--delete'
				&& restic_arg_home_path_ok($target) && $target =~ /\\[0-9]{1,10}\z/);
			my $want = $target;
			$want =~ s/^([A-Za-z]):/\/$1/;
			$want =~ s/\\/\//g;
			return ($src eq $want) ? 1 : 0;
		}
		return 0;
	}
	if ($sub eq 'forget')
	{
		return 0 unless (@args >= 2 && $args[0] eq '--prune');
		foreach my $id (@args[1 .. $#args])
		{
			return 0 unless ($id =~ /^[a-f0-9]{8,64}\z/);
		}
		return 1;
	}
	return 0;
}

sub restic_job_env_ok
{
	my ($env) = @_;
	return 0 unless (ref($env) eq 'HASH');
	foreach my $key (keys %$env)
	{
		return 0 unless (restic_env_key_ok($key) && defined($env->{$key}) && !ref($env->{$key}));
	}
	return (defined $env->{RESTIC_REPOSITORY} && defined $env->{RESTIC_PASSWORD}) ? 1 : 0;
}

# The result the supervisor wrote, or undef while the job has not finished.
sub restic_job_result
{
	my ($dir) = @_;
	my $raw = restic_job_slurp("$dir/status.json");
	return undef unless defined $raw;
	my $parsed = eval { JSON::PP->new->decode($raw) };
	return (ref($parsed) eq 'HASH' && defined $parsed->{exit}) ? $parsed : undef;
}

sub restic_supervisor_alive
{
	my ($dir) = @_;
	my $pid = restic_job_slurp("$dir/supervisor.pid");
	return 0 unless (defined $pid && $pid =~ /^(\d+)\s*$/);
	return kill(0, $1) ? 1 : 0;
}

sub restic_job_output_tail
{
	my ($dir) = @_;
	my $path = "$dir/output.log";
	return '' unless -f $path;
	my $size = -s $path;
	my $from = ($size > RESTIC_OUTPUT_TAIL) ? $size - RESTIC_OUTPUT_TAIL : 0;
	open(my $fh, '<', $path) or return '';
	seek($fh, $from, 0);
	local $/;
	my $tail = <$fh>;
	close($fh);
	return defined $tail ? $tail : '';
}

# Runs in the forked supervisor: detach, record own pid, run restic, record the result.
sub restic_run_supervisor
{
	my ($dir, $bin, $argv, $env) = @_;
	POSIX::setsid();
	$SIG{CHLD} = 'DEFAULT';
	restic_job_write_file("$dir/supervisor.pid", "$$\n");
	open(STDIN,  '<', '/dev/null');
	open(STDOUT, '>', '/dev/null');
	open(STDERR, '>&', \*STDOUT);
	POSIX::close($_) for (3 .. 255);

	my $worker = fork();
	POSIX::_exit(1) unless defined $worker;
	if ($worker == 0)
	{
		open(STDIN,  '<', '/dev/null');
		open(STDOUT, '>>', "$dir/output.log");
		open(STDERR, '>&', \*STDOUT);
		$SIG{CHLD} = 'DEFAULT';
		delete $ENV{$_} for grep { /^RESTIC_/ } keys %ENV;
		$ENV{$_} = $env->{$_} for keys %$env;
		exec { $bin } @$argv or POSIX::_exit(127);
	}
	waitpid($worker, 0);
	my $code = ($? & 127) ? 128 + ($? & 127) : ($? >> 8);
	restic_job_write_file("$dir/status.json",
		JSON::PP->new->canonical->encode({ state => 'done', exit => $code + 0, finished => time() }));
	POSIX::_exit(0);
}

# ---------------------------------------------------------------------------
# Game switch: the old game folder is moved aside while the new game installs,
# so the old files stay on disk until the new install has worked.
# home_switch_slot(action, home_id, check)
#   space   -> ok;<free KiB on the game disk>;<KiB used by the game folder>
#   park    -> moves <root>\<id> to <root>\switch-old-<id>
#   unpark  -> removes whatever is in <root>\<id> and moves the parked folder back
#   discard -> deletes the parked folder
#   status  -> ok;<game folder exists 0|1>;<parked folder exists 0|1>
# The game server must be stopped: Windows refuses to move a folder with open files.
# ---------------------------------------------------------------------------
sub home_switch_paths
{
	my ($home_id) = @_;
	return () unless (defined $home_id && $home_id =~ /^[1-9][0-9]{0,9}\z/);
	my $root = Cygwin::win_to_posix_path(GAME_HOMES_WIN);
	return ("$root/$home_id", "$root/switch-old-$home_id", $root);
}

sub home_switch_rm_rf
{
	my ($path) = @_;
	return 1 unless -e $path;
	File::Path::remove_tree($path);
	return -e $path ? 0 : 1;
}

sub home_switch_slot
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($action, $home_id) = decrypt_params(@_);
	my ($home, $parked, $root) = home_switch_paths($home_id);
	return "1;" . encode_list('error', 'bad_home_id') unless defined $home;
	$action = '' unless defined $action;

	if ($action eq 'status')
	{
		return "1;" . encode_list('ok', (-d $home ? 1 : 0), (-d $parked ? 1 : 0));
	}
	if ($action eq 'space')
	{
		my @df = `df -Pk -- '$root' 2>/dev/null`;
		my $free = (@df >= 2 && $df[1] =~ /^\S+\s+\d+\s+\d+\s+(\d+)\s/) ? $1 : -1;
		my $used = 0;
		if (-d $home)
		{
			my $du = `du -sk -- '$home' 2>/dev/null`;
			$used = ($du =~ /^(\d+)/) ? $1 : -1;
		}
		return "1;" . encode_list('ok', $free, $used);
	}
	if ($action eq 'park')
	{
		return "1;" . encode_list('error', 'already_parked') if -e $parked;
		return "1;" . encode_list('error', 'no_game_folder') unless -d $home;
		rename($home, $parked) or return "1;" . encode_list('error', "rename_failed: $!");
		# A fresh server folder, as on a new server: the management home and its gamefiles folder.
		if (!mkdir($home) || !mkdir("$home/gamefiles"))
		{
			rmdir("$home/gamefiles");
			rmdir($home);
			rename($parked, $home);
			return "1;" . encode_list('error', "cannot_create_empty_folder: $!");
		}
		logger "Game switch: parked $home as $parked";
		return "1;" . encode_list('ok');
	}
	if ($action eq 'unpark')
	{
		return "1;" . encode_list('error', 'nothing_parked') unless -d $parked;
		home_switch_rm_rf($home) or return "1;" . encode_list('error', 'cannot_clear_new_folder');
		rename($parked, $home) or return "1;" . encode_list('error', "rename_failed: $!");
		logger "Game switch: moved $parked back to $home";
		return "1;" . encode_list('ok');
	}
	if ($action eq 'discard')
	{
		home_switch_rm_rf($parked) or return "1;" . encode_list('error', 'delete_failed');
		logger "Game switch: deleted $parked";
		return "1;" . encode_list('ok');
	}
	return "1;" . encode_list('error', 'bad_action');
}

# restic_job_start(job_id, argv_json, env_json, check)
# Returns "1;" + encode_list(state, ...). state: started | exists | error
sub restic_job_start
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($job_id, $argv_json, $env_json) = decrypt_params(@_);

	return "1;" . encode_list('error', 'bad_job_id') unless restic_job_id_ok($job_id);
	my $argv = eval { JSON::PP->new->utf8->decode($argv_json) };
	return "1;" . encode_list('error', 'bad_argv') unless restic_job_argv_ok($argv);
	my $env = eval { JSON::PP->new->utf8->decode($env_json) };
	return "1;" . encode_list('error', 'bad_env') unless restic_job_env_ok($env);
	my $bin = restic_bin_path();
	return "1;" . encode_list('error', 'no_restic') unless defined $bin;

	utf8::encode($_) for @$argv;
	utf8::encode($_) for values %$env;

	mkpath(RESTIC_JOB_ROOT, 0, 0700) unless -d RESTIC_JOB_ROOT;
	return "1;" . encode_list('error', 'job_root') unless -d RESTIC_JOB_ROOT;

	my $dir = restic_job_dir($job_id);
	# mkdir is the claim: only one start can create the job directory.
	if (!mkdir($dir, 0700))
	{
		return "1;" . encode_list(-e $dir ? 'exists' : 'error');
	}

	my $launcher = fork();
	if (!defined $launcher)
	{
		rmdir($dir);
		return "1;" . encode_list('error', 'fork');
	}
	if ($launcher == 0)
	{
		# Second fork: the supervisor is re-parented to init, so the agent never has to reap it.
		my $supervisor = fork();
		POSIX::_exit(1) unless defined $supervisor;
		restic_run_supervisor($dir, $bin, $argv, $env) if ($supervisor == 0);
		POSIX::_exit(0);
	}
	waitpid($launcher, 0);

	# Answer only once the supervisor has recorded itself, so the panel never polls
	# a job the agent cannot yet see.
	for (1 .. 100)
	{
		last if -e "$dir/supervisor.pid";
		select(undef, undef, undef, 0.05);
	}
	if (!-e "$dir/supervisor.pid")
	{
		# The supervisor never started. Clear the directory so the panel can retry under a new job id.
		File::Path::remove_tree($dir);
		return "1;" . encode_list('error', 'no_supervisor');
	}
	return "1;" . encode_list('started');
}

# restic_job_status(job_id, check)
# Returns "1;" + encode_list(state, exit_code, output_tail). state: running | done | lost | missing
sub restic_job_status
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($job_id) = decrypt_params(@_);
	return "1;" . encode_list('error', 'bad_job_id') unless restic_job_id_ok($job_id);

	my $dir = restic_job_dir($job_id);
	return "1;" . encode_list('missing') unless -d $dir;

	my $result = restic_job_result($dir);
	if (!defined $result && !restic_supervisor_alive($dir))
	{
		# The supervisor may have written its result just after the first read.
		$result = restic_job_result($dir);
	}
	if (defined $result)
	{
		return "1;" . encode_list('done', $result->{exit}, restic_job_output_tail($dir));
	}
	my $state = restic_supervisor_alive($dir) ? 'running' : 'lost';
	return "1;" . encode_list($state, '', restic_job_output_tail($dir));
}


sub exec
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($command) = decrypt_params(@_);
	my @cmdret		   = `$command 2>/dev/null`;
	my $encoded_content = encode_list(@cmdret);
	return "1;$encoded_content";
}

# used in conjunction with the clone_home feature in the web panel
# this actually does the file copies
sub clone_home
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($source_home, $dest_home, $owner) = decrypt_params(@_);
	my ($time_start, $time_stop, $time_diff);
	logger "Copying from $source_home to $dest_home...";

	# check size of source_home, make sure we have space to copy
	if (!-e $source_home)
	{
		logger "ERROR - $source_home does not exist";
		return 0;
	}
	logger "Game home $source_home exists...copy will proceed";

	# start the copy, and a timer
	$time_start = time();
	if (!dircopy("$source_home", "$dest_home"))
	{
		$time_stop = time();
		$time_diff = $time_stop - $time_start;
		logger
		  "Error occured after $time_diff seconds during copy of $source_home to $dest_home - $!";
		return 0;
	}
	else
	{
		$time_stop = time();
		$time_diff = $time_stop - $time_start;
		logger
		  "Home clone completed successfully to $dest_home in $time_diff seconds";
		return 1;
	}
}

# used to delete the game home from the file system when it's removed from the panel
sub remove_home
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($home_path_del) = decrypt_params(@_);

	if (!-e $home_path_del)
	{
		logger "ERROR - $home_path_del does not exist...nothing to do";
		return 0;
	}

	sleep 1 while ( !pathrmdir("$home_path_del") );

	logger "Deletetion of $home_path_del successful!";
	return 1;
}

sub restart_server
{
	chomp(@_);
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return restart_server_without_decrypt(decrypt_params(@_));
}

### Restart the server
## return -2 CANT STOP
## return -1  CANT START (no startup file found that mach the home_id, port and ip)
## return 1 Restart OK
sub restart_server_without_decrypt
{
    my ($home_id, $server_ip, $server_port, $control_protocol,
        $control_password, $control_type, $home_path, $server_exe, $run_dir,
        $cmd, $cpu, $nice, $preStart, $envVars, $game_key, $console_log, $restart_reason) = @_;
	$restart_reason = "panel_restart" unless(defined($restart_reason) && $restart_reason ne "");
	my $correlation_id = new_correlation_id();
	my $restart_started_event = $restart_reason eq "scheduled_restart" ? "scheduled_restart_started" : "automatic_restart_started";
	my $restart_success_event = $restart_reason eq "scheduled_restart" ? "scheduled_restart_succeeded" : "automatic_restart_succeeded";
	my $restart_failed_event = $restart_reason eq "scheduled_restart" ? "scheduled_restart_failed" : "automatic_restart_failed";
	my $report_restart_events = ($restart_reason eq "scheduled_restart" || $restart_reason eq "automatic_restart") ? 1 : 0;
	queue_agent_event($restart_started_event, "info", {
		home_id => $home_id,
		ip => $server_ip,
		game_port => $server_port,
		restart_reason => $restart_reason,
		correlation_id => $correlation_id,
		message => "Restart operation started."
	}) if($report_restart_events);

    if (stop_server_without_decrypt($home_id, $server_ip,
                                    $server_port, $control_protocol,
                                    $control_password, $control_type, $home_path) == 0)
    {
        # Stop has confirmed the port is free; GameManager frees it again before launch. No wait:
        # a 60 second wait outlived the panel's request, and the start was then never run.
        if (universal_start_without_decrypt($home_id, $home_path, $server_exe, $run_dir,
                                            $cmd, $server_port, $server_ip, $cpu, $nice, $preStart, $envVars, $game_key, $console_log) == 1)
        {
			queue_agent_event($restart_success_event, "info", {
				home_id => $home_id,
				game_home_path => $home_path,
				ip => $server_ip,
				game_port => $server_port,
				restart_reason => $restart_reason,
				correlation_id => $correlation_id,
				message => "Restart command completed; status polling will confirm process and port readiness."
			}) if($report_restart_events);
            return 1;
        }
        else
        {
			queue_agent_event($restart_failed_event, "error", {
				home_id => $home_id,
				game_home_path => $home_path,
				ip => $server_ip,
				game_port => $server_port,
				restart_reason => $restart_reason,
				correlation_id => $correlation_id,
				message => "Restart failed because the server start path returned an error."
			}) if($report_restart_events);
            return -1;
        }
    }
    else
    {
		queue_agent_event($restart_failed_event, "error", {
			home_id => $home_id,
			ip => $server_ip,
			game_port => $server_port,
			restart_reason => $restart_reason,
			correlation_id => $correlation_id,
			message => "Restart failed because the server could not be stopped."
		}) if($report_restart_events);
        return -2;
    }
}
sub sudo_exec
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my $sudo_exec = &decrypt_param(@_);
	return sudo_exec_without_decrypt($sudo_exec);
}

sub sudo_exec_without_decrypt
{
	my ($command) = @_;
	my @cmdret = `$command`;
	if ($? == 0)
	{
		return "1;".encode_list(@cmdret);
	}
	return 0;
}

sub secure_path
{
	return "1;";
}

sub get_chattr
{
	return "1;";
}

sub ftp_mgr
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($action, $login, $password, $home_path) = decrypt_params(@_);

	# Pure-FTPd virtual users: one password file and one database, both under /etc/ftp (C:\\GSE\\Agent\\etc\\ftp).
	my $pwf = '/etc/ftp/pureftpd.passwd';
	my $pdb = '/etc/ftp/pureftpd.pdb';
	my $uid = `id -u`; chomp $uid;
	my $gid = `id -g`; chomp $gid;
	my $cmd = ftp_account_command(
		action      => $action,
		login       => $login,
		password    => $password,
		home_path   => $home_path,
		passwd_file => $pwf,
		db_file     => $pdb,
		uid         => $uid,
		gid         => $gid,
	);
	return "ERROR: unknown FTP action '$action'" unless defined $cmd;

	my $out = `$cmd 2>&1`;
	my $rc = $? >> 8;
	return $rc == 0 ? $out : "ERROR: $out";
}

sub start_fastdl
{
	if(-e Path::Class::File->new(FD_DIR, 'Settings.pm'))
	{
		system('CYGWIN="${CYGWIN} nodosfilewarning"; export CYGWIN; perl FastDownload/ForkedDaemon.pm &');
		sleep(1);
		return 1;
	}
	else
	{
		return -2;
	}
}

sub stop_fastdl
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return stop_fastdl_without_decrypt();
}

sub stop_fastdl_without_decrypt
{
	my $pid;
	open(PIDFILE, '<', FD_PID_FILE)
	  || logger "Error reading pid file $!",1;
	while (<PIDFILE>)
	{
		$pid = $_;
		chomp $pid;
	}
	close(PIDFILE);
	my $cnt = kill 9, $pid;
	if ($cnt == 1)
	{
		logger "Fast Download Daemon Stopped.",1;
		return 1;
	}
	else
	{
		logger "Fast Download Daemon with pid $pid can not be stopped.",1;
		return -1;
	}
}

sub take_ownership{
	# Gives SYSTEM, Administrators, the account running the agent and any account that already has full control of the
	# home (for example the account the FTP service runs as) full control of it. With windows_home_acl_isolation on it
	# also takes the broad groups (Everyone, Users, ...) off. The commands and why they are in this order are in
	# GSE::HomeAcl. With $action "str" the commands are returned as text (for install scripts) instead of being run.
	my ($home_path, $action) = @_;

	return 1 unless (defined $home_path && $home_path ne "" && -e "$home_path");
	my $windows_home_path = clean(`cygpath -wa $home_path`);
	return 1 if $windows_home_path eq "";

	my @commands = plan_for_home(
		path         => $windows_home_path,
		running_user => USER_RUNNING_SCRIPT,
		isolate      => (WINDOWS_HOME_ACL_ISOLATION eq "1" ? 1 : 0),
	);

	if(defined $action && $action eq "str"){
		return join("", map { $_ . " >/dev/null 2>&1\n" } @commands);
	}

	logger "Fixing permissions of $windows_home_path (agent running as " . USER_RUNNING_SCRIPT . ")";
	foreach my $command (@commands){
		my $status = system($command . " >/dev/null 2>&1");
		logger "Permissions command failed with exit code " . ($status >> 8) . ": $command" if($status != 0);
	}

	return 1;
}

sub clean {
    my $text = shift;
    $text =~ s/\n//g;
    $text =~ s/\r//g;
    $text = trim($text);
    return $text;
}

sub trim {
	my $s = shift;
	$s =~ s/^\s+|\s+$//g;
	return $s
};

sub restart_fastdl
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return restart_fastdl_without_decrypt();
}

sub restart_fastdl_without_decrypt
{
	if((fastdl_status_without_decrypt() == -1) || (stop_fastdl_without_decrypt() == 1))
	{
		if(start_fastdl() == 1)
		{
			# Success
			return 1;
		}
		# Cant start
		return -2;
	}
	# Cant stop
	return -3;
}

sub fastdl_status
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return fastdl_status_without_decrypt();
}

sub fastdl_status_without_decrypt
{
	my $pid;
	if(!open(PIDFILE, '<', FD_PID_FILE))
	{
		logger "Error reading pid file $!";
		return -1;
	}
	while (<PIDFILE>)
	{
		$pid = $_;
		chomp $pid;
	}
	close(PIDFILE);
	my $cnt = kill 0, $pid;
	if ($cnt == 1)
	{
		return 1;
	}
	else
	{
		return -1;
	}
}

sub fastdl_get_aliases
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my %aliases;
	my $i;
	my @file_lines;
	if(-d FD_ALIASES_DIR)
	{
		if( !opendir(ALIASES, FD_ALIASES_DIR) )
		{
			logger "Error openning aliases directory " . FD_ALIASES_DIR . ", $!";
		}
		else
		{
			while (my $alias = readdir(ALIASES))
			{
				# Skip . and ..
				next if $alias =~ /^\./;
				if( !open(ALIAS, '<', Path::Class::Dir->new(FD_ALIASES_DIR, $alias)) )
				{
					logger "Error reading alias '$alias', $!";
				}
				else
				{
					$i = 0;
					@file_lines = ();
					while (<ALIAS>)
					{
						chomp $_;
						$file_lines[$i] = $_;
						$i++;
					}
					close(ALIAS);
					$aliases{$alias}{home}                  = $file_lines[0];
					$aliases{$alias}{match_file_extension}  = $file_lines[1];
					$aliases{$alias}{match_client_ip}       = $file_lines[2];
				}
			}
			closedir(ALIASES);
		}
	}
	else
	{
		logger "Aliases directory '" . FD_ALIASES_DIR . "' does not exist or is inaccessible.";
	}
	return {%aliases};
}

sub fastdl_del_alias
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	foreach my $alias (decrypt_params(@_))
	{
		unlink Path::Class::File->new(FD_ALIASES_DIR, $alias);
	}
	return restart_fastdl_without_decrypt();
}

sub fastdl_add_alias
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($alias,$home,$match_file_extension,$match_client_ip) = decrypt_params(@_);
	return fastdl_add_alias_without_decrypt($alias,$home,$match_file_extension,$match_client_ip);
}

sub fastdl_add_alias_without_decrypt
{
	my ($alias,$home,$match_file_extension,$match_client_ip) = @_;
	if(!-e FD_ALIASES_DIR)
	{
		if(!mkdir FD_ALIASES_DIR)
		{
			logger "ERROR - Failed to create " . FD_ALIASES_DIR . " directory.";
			return -1;
		}
	}
	my $alias_path = Path::Class::File->new(FD_ALIASES_DIR, $alias);
	if (!open(ALIAS, '>', $alias_path))
	{
		logger "ERROR - Failed to open ".$alias_path." for writing.";
		return -1;
	}
	else
	{
		print ALIAS "$home\n";
		print ALIAS "$match_file_extension\n";
		print ALIAS "$match_client_ip";
		close(ALIAS);
		return restart_fastdl_without_decrypt();
	}
}

# Builds the FastDL staging folder of one game home (and pushes it when a target is given).
# Params: home_id, game_type (source|gmod|goldsrc), target ("user@host:/path/" or empty), excludes (globs).
sub fastdl_sync
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($home_id, $game_type, $target, $excludes) = decrypt_params(@_);
	$target = '' unless defined $target;
	unless(defined $home_id && $home_id =~ /^\d+$/)
	{
		return { files => 0, bytes => 0, compressed => 0, pruned => 0, pushed => 0, message => 'Bad home id' };
	}

	# The game home is known as a Windows path; this agent runs in Cygwin and needs the Cygwin form.
	my $home_win = GAME_HOMES_WIN . "\\$home_id";    # from the agent's own records, never from the request
	my $home = clean(`cygpath -ua "$home_win"`);

	my $fastdl_root = Path::Class::Dir->new(AGENT_RUN_DIR, 'fastdl')->stringify;
	mkdir $fastdl_root unless(-d $fastdl_root);
	my $result = GSE::FastDlSync::fastdl_sync(
		game_type  => $game_type,
		home       => $home,
		stage      => "$fastdl_root/$home_id",
		index_file => "$fastdl_root/$home_id.index.json",
		excludes   => $excludes,
		target     => $target,
		key_file   => "$fastdl_root/id_ed25519",
	);
	# Without a target the existing daemon serves the staging folder.
	# The daemon restarts when an alias is written, so write it only when it is not there yet.
	my $alias_file = Path::Class::File->new(FD_ALIASES_DIR, "gse_$home_id");
	if($target eq '' && $result->{files} > 0 && !-e $alias_file)
	{
		fastdl_add_alias_without_decrypt("gse_$home_id", "$fastdl_root/$home_id", '', '');
	}
	return $result;
}

sub fastdl_get_info
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	if(-e Path::Class::File->new(FD_DIR, 'Settings.pm'))
	{
		delete $INC{"FastDownload/Settings.pm"};
		require "FastDownload/Settings.pm"; # Settings for Fast Download Daemon.
		if(not defined $FastDownload::Settings{autostart_on_agent_startup})
		{
			$FastDownload::Settings{autostart_on_agent_startup} = 0;
		}
		return {'port'						=>	$FastDownload::Settings{port},
				'ip'						=>	$FastDownload::Settings{ip},
				'listing'					=>	$FastDownload::Settings{listing},
				'autostart_on_agent_startup'=>	$FastDownload::Settings{autostart_on_agent_startup}};
	}
	return -1
}

sub fastdl_create_config
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	if(!-e FD_DIR)
	{
		if(!mkdir FD_DIR)
		{
			logger "ERROR - Failed to create " . FD_DIR . " directory.";
			return -1;
		}
	}
	my ($fd_address, $fd_port, $listing, $autostart_on_agent_startup) = decrypt_params(@_);
	my $settings_string = "%FastDownload::Settings = (\n".
						  "\tport  => $fd_port,\n".
						  "\tip => '$fd_address',\n".
						  "\tlisting => $listing,\n".
						  "\tautostart_on_agent_startup => $autostart_on_agent_startup,\n".
						  ");";
	my $settings = Path::Class::File->new(FD_DIR, 'Settings.pm');
	if (!open(SETTINGS, '>', $settings))
	{
		logger "ERROR - Failed to open $settings for writing.";
		return -1;
	}
	else
	{
		print SETTINGS $settings_string;
		close(SETTINGS);
	}
	logger "$settings file written successfully.";
	return 1;
}

sub agent_version
{
	return component_update_response(success => 0, status => 'bad_encryption', message => 'Bad Encryption Key')
		unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my $os = `uname -sr 2>/dev/null`;
	chomp($os);
	# rsync_install_v2 = 1 and install_contract = 1: this agent accepts start_rsync_install_v2 and answers installation_status and installation_cancel.
	return component_update_response(success => 1, status => 'ok', agent_version => AGENT_VERSION, protocol_version => AGENT_PROTOCOL_VERSION, os => $os, install_path => AGENT_RUN_DIR,
		rsync_install_v2 => 1, install_contract => GSE::Installation::CONTRACT_VERSION);
}

# The standard reply for a method this host cannot run. The panel reads status 'unsupported'.
sub unsupported_on_this_host_response
{
	return component_update_response(success => 0, status => 'unsupported', message => 'Not supported on this host');
}

sub diag_capabilities
{
	return component_update_response(success => 0, status => 'bad_encryption', message => 'Bad Encryption Key')
		unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return unsupported_on_this_host_response();
}

sub diag_run
{
	return component_update_response(success => 0, status => 'bad_encryption', message => 'Bad Encryption Key')
		unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return unsupported_on_this_host_response();
}

# Locks or unlocks files of a game home with icacls (see GSE::FileLock). Same inputs and reply as the Linux agent:
# the reply is an empty string. Lines outside the home are refused and logged.
sub lock_additional_files
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($homedir, $files, $action) = decrypt_params(@_);
	return "" unless(defined $homedir && $homedir ne "" && defined $files);

	apply_lock_list($homedir, $files, $action);
	return "";
}

# Locks or unlocks the XML list plus the executables of the home (when the Panel asked for them).
# Lines that are not safe paths inside the home are dropped by build_lock_list.
sub apply_lock_list
{
	my ($homedir, $files, $action) = @_;
	$files =~ s/{NEWLINE_TOKEN}/\n/g;
	$files = replace_Env_Vars("", "", $homedir, $files);
	my @relative_paths = build_lock_list($homedir, $files, 'windows');
	foreach my $relative (@relative_paths)
	{
		lock_one_file("$homedir/$relative", $action);
	}
	remember_lock_list($homedir, $action eq 'lock' ? @relative_paths : ());
}

sub lock_one_file
{
	my ($path, $action) = @_;
	return unless(-e $path);
	my $windows_path = agent_win_path($path);
	return if($windows_path eq "");
	run_lock_commands($windows_path, $action);
}

sub run_lock_commands
{
	my ($windows_path, $action) = @_;
	foreach my $arguments (lock_icacls_commands($windows_path, USER_RUNNING_SCRIPT, $action))
	{
		my $status = system('icacls', @$arguments);
		logger "icacls failed with exit code " . ($status >> 8) . " for $windows_path", 1 if($status != 0);
	}
}

# The locked files of a home are written to <agent>/locklists/<home id>.txt (one relative path per line),
# so the start check knows which files the lock list covers. An empty list (unlock) removes the file.
sub lock_list_file
{
	my ($homedir) = @_;
	return undef unless($homedir =~ m{(\d+)[/\\]*$});
	return AGENT_RUN_DIR . "/locklists/$1.txt";
}

sub remember_lock_list
{
	my ($homedir, @relative_paths) = @_;
	save_lock_list(lock_list_file($homedir), @relative_paths);
}

sub read_lock_list
{
	my ($homedir) = @_;
	return load_lock_list(lock_list_file($homedir), $homedir, 'windows');
}

# diagnose_home(home_id, encryption check): read-only checks of one home for the panel (GSE::Diagnose, contract 1).
# The panel sends only the home id; the agent finds the folders itself. Nothing is changed.
sub diagnose_home
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($home_id) = decrypt_params(@_);
	return { contract => 1, error => 'bad home id' } unless(defined $home_id && $home_id =~ /^\d+\z/);
	my $home = GAME_HOMES_WIN . "\\$home_id";
	return { contract => 1, home_id => $home_id, error => 'home folder not found' } unless(-d $home);
	return GSE::Diagnose::build_report(diagnose_facts($home_id, $home));
}

# The line the last start wrote into startups/<ip>-<port>, split into fields. Empty hash when there is none.
sub diagnose_startup_info
{
	my ($home_id) = @_;
	opendir(my $dh, GAME_STARTUP_DIR) or return {};
	foreach my $name (readdir($dh))
	{
		next if($name =~ /^\./ || !open(my $fh, '<', Path::Class::File->new(GAME_STARTUP_DIR, $name)));
		my $line = <$fh> // '';
		close($fh);
		my @f = split(/,/, $line);
		return { exe => $f[2], port => $f[5], console_log => $f[12] // '' } if(@f > 5 && $f[0] eq $home_id);
	}
	return {};
}

# Text of a command, read without a shell. '' when it cannot run.
sub diagnose_run_text
{
	my (@command) = @_;
	open(my $fh, '-|', @command) or return '';
	local $/;
	my $out = <$fh>;
	close($fh);
	return defined $out ? $out : '';
}

sub diagnose_facts
{
	my ($home_id, $home) = @_;
	my $game_path = "$home\\gamefiles";
	my $manager = gm();
	my $state = $manager->read_state($home_id);
	my $startup = diagnose_startup_info($home_id);
	my $exe = $state->{command} ne '' ? $manager->_executable_path($state) : '';
	$exe = "$game_path\\$startup->{exe}" if($exe eq '' && defined $startup->{exe} && $startup->{exe} ne '');
	$exe =~ s{.*[\\/]}{$game_path\\} if($exe ne '' && $exe !~ /^[A-Za-z]:/);
	my $exit_code = $manager->_last_exit_code($home_id);

	my %locked = map { my $r = $_; $r =~ s{/}{\\}g; ("$home\\$r" => 1) } read_lock_list($home);
	my @permissions = GSE::DiagnoseWin::permission_rows(
		home_path => $home, game_path => $game_path, exec_file => $exe, lock_files => [ sort keys %locked ],
		account => USER_RUNNING_SCRIPT, icacls => \&icacls_text,
		is_dir => sub { return -d $_[0]; },
		list_dir => sub { opendir(my $dh, $_[0]) or return (); return grep { !/^\.\.?\z/ } readdir($dh); });

	my $netstat = diagnose_run_text('netstat', '-ano');
	my $tasklist = diagnose_run_text('tasklist', '/FO', 'CSV', '/NH');
	my @ports = (defined $state->{port} && $state->{port} =~ /^\d+\z/ && $state->{port} > 0)
		? GSE::DiagnoseWin::port_rows($state->{port}, $netstat, $tasklist) : ();

	my @game_pids;
	foreach my $pid ($state->{pid}, $state->{launcher})
	{
		next unless($pid && $manager->{pid_alive}->($pid));
		push @game_pids, $pid, $manager->{child_pids}->($pid);
	}
	my %seen;
	@game_pids = grep { !$seen{$_}++ } @game_pids;

	my @logs;
	my $console = $startup->{console_log} // '';
	my @log_files = (['agent screen log', Path::Class::File->new(SCREEN_LOGS_DIR, 'screenlog.' . create_screen_id(SCREEN_TYPE_HOME, $home_id))->stringify], ['last-start.txt', "$home\\last-start.txt"]);
	unshift @log_files, [$console, "$game_path\\$console"] if($console ne '');
	foreach my $file (@log_files)
	{
		my $entry = GSE::Diagnose::log_entry(@$file);
		push @logs, $entry if($entry);
	}

	my ($drive) = $game_path =~ /^([A-Za-z]):/;
	$drive = 'C' unless(defined $drive);
	my ($memory_text) = GameManagerWin::run_ps('$o = Get-CimInstance Win32_OperatingSystem; "Free=$($o.FreePhysicalMemory) Total=$($o.TotalVisibleMemorySize)"');
	my ($disk_text) = GameManagerWin::run_ps('$d = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID=\'' . $drive . ':\'"; "Free=$($d.FreeSpace) Total=$($d.Size)"');
	my $memory = GSE::DiagnoseWin::parse_ps_numbers($memory_text);
	my $disk = GSE::DiagnoseWin::parse_ps_numbers($disk_text);

	return {
		os => 'windows', agent_version => AGENT_VERSION, home_id => $home_id, home_path => $home, game_path => $game_path,
		state => {
			state => $state->{state}, reason => $state->{reason}, desired => $state->{desired},
			restarts => scalar(grep { /^\d+\z/ } split(/,/, $state->{crashes} // '')),
			last_start_at => ($state->{launched_at} || 0) + 0, last_exit_code => defined $exit_code ? $exit_code : '',
		},
		logs => \@logs,
		agent_log => [ GSE::Diagnose::agent_log_lines(AGENT_LOG_FILE, $home_id, 40) ],
		permissions => \@permissions, ports => \@ports, game_pids => \@game_pids,
		memory => { total_mb => int(($memory->{Total} || 0) / 1024), free_mb => int(($memory->{Free} || 0) / 1024) },
		disk => { total_mb => int(($disk->{Total} || 0) / 1048576), free_mb => int(($disk->{Free} || 0) / 1048576) },
		events => [],
	};
}

# The text `icacls <windows path>` prints ('' when it cannot run). List-form open: no shell is involved.
sub icacls_text
{
	my ($windows_path) = @_;
	open(my $fh, '-|', 'icacls', $windows_path) or return '';
	local $/;
	my $out = <$fh>;
	close($fh);
	return defined $out ? $out : '';
}

# Start check (the pre_start_check of the game manager). A deny entry of the agent account that blocks starting or
# reading a game file ("Access is denied", exit code 5) is removed here. A file of the lock list gets the correct lock
# again. Returns undef when the start can go on, or the reason that fails the start.
sub start_blocked_reason
{
	my ($state) = @_;
	my $home = GAME_HOMES_WIN . "\\$state->{id}";
	my $exe = gm()->_executable_path($state);
	my %locked;
	foreach my $relative (read_lock_list($home))
	{
		(my $windows_relative = $relative) =~ s{/}{\\}g;
		$locked{"$home\\$windows_relative"} = 1;
	}
	foreach my $file (grep { -e $_ } ($exe, sort keys %locked))
	{
		my $problem = heal_blocking_deny($file, $locked{$file});
		return $problem if(defined $problem);
	}
	return undef;
}

# Removes blocking deny entries from one file. Returns undef when the file is fine afterwards, else the failure reason.
sub heal_blocking_deny
{
	my ($windows_file, $in_lock_list) = @_;
	my $account = USER_RUNNING_SCRIPT;
	my @denies = icacls_blocking_denies(icacls_text($windows_file), $windows_file, $account);
	return undef unless(@denies);

	logger "Start check: $windows_file has a deny entry for $account that stops it from starting (" . join(' ', @denies) . "); removing it.";
	system('icacls', $windows_file, '/remove:d', $account, '/C', '/Q');
	run_lock_commands($windows_file, 'lock') if($in_lock_list);
	return undef unless(icacls_blocking_denies(icacls_text($windows_file), $windows_file, $account));
	return "start blocked: $windows_file denies execute for $account";
}

sub agent_win_os_name
{
	my $ver = `cmd /c ver 2>NUL`;
	$ver = '' unless(defined $ver);
	$ver =~ s/[\r\n]+//g;
	return $ver =~ /(Microsoft Windows[^\[]*)/ ? do { my $n = $1; $n =~ s/\s+$//; $n } : 'Windows';
}

sub agent_win_cpu_percent
{
	my $out = `powershell -NoProfile -Command "(Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average" 2>NUL`;
	$out = '' unless(defined $out);
	return $out =~ /(\d+(?:\.\d+)?)/ ? sprintf('%d', $1) : '';
}

sub agent_win_ram_percent
{
	my ($out) = GameManagerWin::run_ps('$o = Get-CimInstance Win32_OperatingSystem; "FreePhysicalMemory=$($o.FreePhysicalMemory) TotalVisibleMemorySize=$($o.TotalVisibleMemorySize)"');
	$out = '' unless(defined $out);
	my ($free) = $out =~ /FreePhysicalMemory=(\d+)/;
	my ($total) = $out =~ /TotalVisibleMemorySize=(\d+)/;
	return '' unless($free && $total);
	return sprintf('%d', 100 - (100 * $free / $total));
}

sub agent_win_disk_percent
{
	my ($out) = GameManagerWin::run_ps('$d = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID=\'C:\'"; "FreeSpace=$($d.FreeSpace) Size=$($d.Size)"');
	$out = '' unless(defined $out);
	my ($free) = $out =~ /FreeSpace=(\d+)/;
	my ($size) = $out =~ /\bSize=(\d+)/;
	return '' unless($free && $size);
	return sprintf('%d', 100 - (100 * $free / $size));
}

sub agent_resource_snapshot
{
	return component_update_response(success => 0, status => 'bad_encryption', message => 'Bad Encryption Key')
		unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return component_update_response(
		success => 1,
		status => 'ok',
		message => 'Resource snapshot collected.',
		os => agent_win_os_name(),
		agent_version => AGENT_VERSION,
		protocol_version => AGENT_PROTOCOL_VERSION,
		install_path => AGENT_RUN_DIR,
		cpu_percent => agent_win_cpu_percent(),
		ram_percent => agent_win_ram_percent(),
		disk_percent => agent_win_disk_percent(),
		load_average => ''
	);
}

# Windows path of a Cygwin path. List-form open: no shell is involved.
sub agent_win_path
{
	my ($path) = @_;
	return '' unless(defined $path && length $path);
	my $pid = open(my $fh, '-|', 'cygpath', '-wa', $path);
	return '' unless($pid);
	my $out = <$fh>;
	close($fh);
	$out = '' unless(defined $out);
	$out =~ s/[\r\n]+$//;
	return $out;
}

sub agent_hardware_inventory
{
	return component_update_response(success => 0, status => 'bad_encryption', message => 'Bad Encryption Key')
		unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my $inventory = eval { collect_windows_inventory(game_path => agent_win_path(AGENT_RUN_DIR), run_ps => \&GameManagerWin::run_ps) };
	unless($inventory)
	{
		my $why = defined($@) ? $@ : '';
		$why =~ s/\s+/ /g;
		$why = substr($why, 0, 160);
		return component_update_response(success => 0, status => 'error', message => 'Hardware inventory failed: ' . $why);
	}
	return component_update_response(
		success => 1,
		status => 'ok',
		message => 'Hardware inventory collected.',
		agent_version => AGENT_VERSION,
		protocol_version => AGENT_PROTOCOL_VERSION,
		inventory_schema => $inventory->{schema_version},
		inventory_json => JSON::PP->new->canonical->encode($inventory)
	);
}

sub agent_update_status
{
	return component_update_response(success => 0, status => 'bad_encryption', message => 'Bad Encryption Key')
		unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my %data = (success => 0, status => 'not_started', message => 'No agent update has been recorded.', state_path => AGENT_UPDATE_STATE_FILE, request_path => AGENT_UPDATE_REQUEST_FILE, log_path => AGENT_UPDATE_LOG_FILE);
	if(open(my $fh, '<', AGENT_UPDATE_STATE_FILE))
	{
		local $/;
		my $json = <$fh>;
		close($fh);
		my $decoded = eval { decode_json($json) };
		if(ref($decoded) eq 'HASH')
		{
			%data = (%data, %$decoded);
			$data{success} = ($data{status} && $data{status} eq 'completed') ? 1 : 0;
		}
	}
	return component_update_response(%data);
}

# Downloads a release zip, verifies its SHA-256, then starts the on-demand
# update helper detached. The helper stops this agent, swaps the files,
# starts the agent again, and restores the backup if it does not come back.
sub agent_update_shell_quote
{
	my ($value) = @_;
	$value = '' unless defined $value;
	$value =~ s/'/'\\''/g;
	return "'$value'";
}

sub write_agent_update_state
{
	my (%state) = @_;
	my $state_file = AGENT_UPDATE_STATE_FILE . '';
	my $tmp = $state_file . ".tmp.$$";
	open(my $fh, '>', $tmp) or return 0;
	print $fh encode_json(\%state) . "\n";
	close($fh);
	return rename($tmp, $state_file) ? 1 : 0;
}

sub start_agent_update
{
	my (%cfg) = @_;
	# The RPC process ignores child signals, so system() would return -1 for a download that
	# worked ("Could not download the release archive"). Real exit codes are needed here.
	local $SIG{CHLD} = 'DEFAULT';
	my $component = $cfg{component} || 'windows_agent';
	my $archive_url = $cfg{archive_url} || '';
	my $checksum = lc($cfg{checksum} || '');
	my $version = $cfg{version} || '';
	return component_update_response(success => 0, status => 'invalid_component', message => 'Invalid component.') if($component ne 'linux_agent' && $component ne 'windows_agent');
	return component_update_response(success => 0, status => 'invalid_archive_url', message => 'Provide an https archive_url.') if($archive_url !~ m{^https://} || $archive_url =~ /[\r\n\0\s]/);
	return component_update_response(success => 0, status => 'invalid_checksum', message => 'Invalid SHA-256 checksum.') if($checksum !~ /^[0-9a-f]{64}$/);
	return component_update_response(success => 0, status => 'invalid_version', message => 'Invalid release version.') if($version !~ /^[A-Za-z0-9._\/-]{1,128}$/);

	# Refuse a second update while one is still running (state written in the last 15 minutes).
	my $state_file = AGENT_UPDATE_STATE_FILE;
	if (-f $state_file && (time - (stat($state_file))[9]) < 900 && open(my $sfh, '<', $state_file))
	{
		local $/;
		my $raw = <$sfh>;
		close($sfh);
		return component_update_response(success => 0, status => 'busy', message => 'An update is already running. Wait for it to finish.')
			if (defined $raw && $raw =~ /"status"\s*:\s*"running"/);
	}

	my $stage_dir = Path::Class::Dir->new(AGENT_RUN_DIR, 'agent_update_stage')->stringify;
	system('rm', '-rf', $stage_dir);
	mkdir($stage_dir) or return component_update_response(success => 0, status => 'write_failed', message => "Cannot create staging folder: $!");
	my $zip = "$stage_dir/release.zip";

	if(system('curl', '-fsSL', '--max-time', '300', '-o', $zip, $archive_url) != 0)
	{
		return component_update_response(success => 0, status => 'download_failed', message => 'Could not download the release archive.');
	}

	my $sha_output = `sha256sum \Q$zip\E 2>/dev/null`;
	my ($actual) = $sha_output =~ /^([0-9a-fA-F]{64})/;
	$actual = lc($actual || '');
	if($actual ne $checksum)
	{
		write_agent_update_state(status => 'failed', message => 'Downloaded release checksum did not match; nothing was changed.', version_target => $version, component => $component, updated_at => scalar gmtime(), rollback_performed => 0);
		return component_update_response(success => 0, status => 'checksum_mismatch', message => 'Downloaded release checksum did not match; nothing was changed.');
	}

	my %state = (
		status => 'running',
		message => 'Release downloaded and verified. The agent is stopping; the update helper will install it and restart the agent.',
		version_target => $version,
		version_before => AGENT_VERSION,
		component => $component,
		rollback_performed => 0,
		updated_at => scalar gmtime(),
	);
	write_agent_update_state(%state);

	my $helper = "$Bin/agent_update_helper.sh";
	my $launcher = "$Bin/agent_launch.sh";
	# The helper starts the agent again through this Windows service (same name logic as the restart function).
	my $service = $Cfg::Config{service_name} || 'GSE-Agent';
	$service = 'GSE-Agent' unless $service =~ /^[A-Za-z0-9_.-]{1,64}$/;
	my $command = join(' ',
		'nohup', 'bash', agent_update_shell_quote($helper),
		'--agent-dir', agent_update_shell_quote(AGENT_RUN_DIR . ''),
		'--zip', agent_update_shell_quote($zip),
		'--sha256', agent_update_shell_quote($checksum),
		'--version', agent_update_shell_quote($version),
		'--agent-pid', $$,
		'--launcher', agent_update_shell_quote($launcher),
		'--service-name', agent_update_shell_quote($service),
		'--state-file', agent_update_shell_quote(AGENT_UPDATE_STATE_FILE . ''),
		'--log-file', agent_update_shell_quote(AGENT_UPDATE_LOG_FILE . ''),
		'>/dev/null 2>&1', '&'
	);
	system($command);
	logger("Agent update to $version started; update helper launched.");
	return component_update_response(%state, success => 1);
}


sub agent_self_update
{
	return component_update_response(success => 0, status => 'bad_encryption', message => 'Bad Encryption Key')
		unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($payload) = decrypt_params(@_);
	my %cfg = component_update_parse_payload($payload);
	return start_agent_update(%cfg);
}

# Release-archive update request from the panel (version, archive_url,
# checksum). Same on-demand path as agent_self_update.
sub agent_release_update
{
	return component_update_response(success => 0, status => 'bad_encryption', message => 'Bad Encryption Key')
		unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($payload) = decrypt_params(@_);
	my %cfg = component_update_parse_payload($payload);
	return start_agent_update(%cfg);
}

sub component_update_response
{
	my (%data) = @_;
	my %encoded = ();
	foreach my $key (keys %data)
	{
		$encoded{$key} = encode_base64(defined $data{$key} ? $data{$key} : '', '');
	}
	return \%encoded;
}

sub component_update_parse_payload
{
	my ($payload) = @_;
	my %data = ();
	foreach my $line (split(/\r?\n/, $payload || ''))
	{
		next if $line !~ /^([A-Za-z0-9_]+)=(.*)$/;
		$data{$1} = decode_base64($2);
	}
	return %data;
}

sub component_update
{
	return component_update_response(success => 0, status => 'bad_encryption', message => 'Bad Encryption Key')
		unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($payload) = decrypt_params(@_);
	my %cfg = component_update_parse_payload($payload);
	if (($cfg{metadata_url} || $cfg{patch_url} || '') ne '')
	{
		return start_agent_update(%cfg);
	}
	return component_update_response(
		success => 0,
		status => 'unsupported_update_source',
		message => 'Runtime Git component updates are no longer supported. Queue a manifest-driven release patch with metadata_url or patch_url.'
	);
}

sub agent_restart
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my $dec_check = decrypt_param(@_);
	if ($dec_check eq 'restart')
	{
		# Windows agents run as a Windows service (GSE-Agent unless the installer named it
		# otherwise in Cfg/Config.pm). Restart it from a detached helper so this RPC reply
		# is sent before the service stops.
		if ($^O eq 'MSWin32' || $^O eq 'cygwin')
		{
			my $service = $Cfg::Config{service_name} || 'GSE-Agent';
			$service = 'GSE-Agent' unless $service =~ /^[A-Za-z0-9_.-]{1,64}$/;
			system('cmd.exe /c start "" /B powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Sleep -Seconds 5; Restart-Service -Name ' . $service . ' -Force"');
			return 1;
		}
		chdir AGENT_RUN_DIR;
		if(-e "agent_core_run.pid")
		{
			my $init_pid	= `cat agent_core_run.pid`;
			chomp($init_pid);

			if(kill 0, $init_pid)
			{
				my $or_exist	= "";
				my $rm_pid_file	= "";
				my $agent_pid = "";
				my $restart_scr_log = Path::Class::File->new(SCREEN_LOGS_DIR, 'screenlog.agent_restart');
				my $agent_scr_log = Path::Class::File->new(SCREEN_LOGS_DIR, 'screenlog.agent_core');

				if(-e $restart_scr_log)
				{
					unlink $restart_scr_log;
				}

				if(-e $agent_scr_log)
				{
					unlink $agent_scr_log;
				}

				if(-e "agent_core.pid")
				{
					$rm_pid_file .= " agent_core.pid";
					$agent_pid = `cat agent_core.pid`;
					chomp($agent_pid);
					if( kill 0, $agent_pid )
					{
						$or_exist .= " -o -e /proc/$agent_pid";
					}
				}

				my $pureftpd_pid = "";
				if(-e "/var/run/pure-ftpd.pid")
				{
					$rm_pid_file .= " /var/run/pure-ftpd.pid";
					$pureftpd_pid = `cat /var/run/pure-ftpd.pid`;
					chomp($pureftpd_pid);
					if( kill 0, $pureftpd_pid )
					{
						$or_exist .= " -o -e /proc/$pureftpd_pid";
					}
				}

				open (AGENT_RESTART_SCRIPT, '>', 'tmp_restart.sh');
				my $restart = "echo -n \"Stopping GSE Agent...\"\n".
							  "kill $init_pid $agent_pid $pureftpd_pid\n".
							  "while [ -e /proc/$init_pid $or_exist ];do echo -n .;sleep 1;done\n".
							  "rm -f $rm_pid_file\necho \" [OK]\"\n".
							  "echo -n \"Starting GSE Agent...\"\n".
							  "screen -d -m -t \"agent_core\" -c \"" . SCREENRC_FILE . "\" -S agent_core bash agent_core -pidfile /AgentScripts/agent_core_run.pid\n".
							  "while [ ! -e 'agent_core.pid' ];do echo -n .;sleep 1;done\n".
							  "echo \" [OK]\"\n".
							  "rm -f tmp_restart.sh\n".
							  "exit 0\n";
				print AGENT_RESTART_SCRIPT $restart;
				close (AGENT_RESTART_SCRIPT);
				if( -e 'tmp_restart.sh' )
				{
					system('screen -d -m -t "agent_restart" -c "' . SCREENRC_FILE . '" -S agent_restart bash tmp_restart.sh');
				}
			}
		}
	}
	return -1;
}

# Subroutines to be called
sub scheduler_dispatcher {
	my ($task, $args) = @_;
	my $response = `$args`;
	chomp($response);
	my $log = "Executed command: $args";
	if($response ne "")
	{
		$log .= ", response:\n$response";
	}
	scheduler_log_events($log);
}

sub scheduler_server_action
{
	my ($task, $args) = @_;
	my ($action, @server_args) = split('\|\%\|', $args);
	if($action eq "%ACTION=start")
	{
		my ($home_id, $ip, $port) = ($server_args[0], $server_args[6], $server_args[5]);
		my $ret = universal_start_without_decrypt(@server_args);
		if($ret == 1)
		{
			scheduler_log_events("Started server home ID $home_id on address $ip:$port");
		}
		else
		{
			scheduler_log_events("Failed starting server home ID $home_id on address $ip:$port (Check agent log)");
		}
	}
	elsif($action eq "%ACTION=stop")
	{
		my ($home_id, $ip, $port) = ($server_args[0], $server_args[1], $server_args[2]);
		my $ret = stop_server_without_decrypt(@server_args);
		if($ret == 0)
		{
			scheduler_log_events("Stopped server home ID $home_id on address $ip:$port");
		}
		elsif($ret == 1)
		{
			scheduler_log_events("Failed stopping server home ID $home_id on address $ip:$port (Invalid IP:Port given)");
		}
	}
	elsif($action eq "%ACTION=restart")
	{
		my ($home_id, $ip, $port) = ($server_args[0], $server_args[1], $server_args[2]);
		my $ret = restart_server_without_decrypt(@server_args, "scheduled_restart");
		if($ret == 1)
		{
			scheduler_log_events("Restarted server home ID $home_id on address $ip:$port");
		}
		elsif($ret == -1)
		{
			scheduler_log_events("Failed restarting server home ID $home_id on address $ip:$port (Server could not be started, check agent log)");
		}
		elsif($ret == -2)
		{
			scheduler_log_events("Failed restarting server home ID $home_id on address $ip:$port (Server could not be stopped, check agent log)");
		}
	}
	return 1;
}

sub scheduler_log_events
{
	my $logcmd	 = $_[0];
	$logcmd = localtime() . " $logcmd\n";
	logger "Can't open " . SCHED_LOG_FILE . " - $!" unless open(LOGFILE, '>>', SCHED_LOG_FILE);
	logger "Failed to lock " . SCHED_LOG_FILE . "." unless flock(LOGFILE, LOCK_EX);
	logger "Failed to seek to end of " . SCHED_LOG_FILE . "." unless seek(LOGFILE, 0, 2);
	logger "Failed to write to " . SCHED_LOG_FILE . "." unless print LOGFILE "$logcmd";
	logger "Failed to unlock " . SCHED_LOG_FILE . "." unless flock(LOGFILE, LOCK_UN);
	logger "Failed to close " . SCHED_LOG_FILE . "." unless close(LOGFILE);
}

sub scheduler_add_task
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my $new_task = decrypt_param(@_);
	if (open(TASKS, '>>', SCHED_TASKS))
	{
		print TASKS "$new_task\n";
		logger "Created new task: $new_task";
		close(TASKS);
		scheduler_stop();
		# Create new object with default dispatcher for scheduled tasks
		$cron = new Schedule::Cron( \&scheduler_dispatcher, {
												nofork => 1,
												loglevel => 0,
												log => sub { }
											   } );
		$cron->add_entry( "* * * * * */5", \&gm_monitor_all );   # re-register the game monitor job on every new scheduler object

		$cron->add_entry( "* * * * * *", \&scheduler_read_tasks );
		# Run scheduler
		$cron->run( {detach=>1, pid_file=>SCHED_PID} );
		return 1;
	}
	logger "Cannot create task: $new_task ( $! )";
	return -1;
}

sub scheduler_del_task
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my $name = decrypt_param(@_);
	my @cronJobIDs = split(',', $name);
	if( scheduler_read_tasks() == -1 )
	{
		return -1;
	}
	my @entries = $cron->list_entries();
	if(open(TASKS, '>', SCHED_TASKS))
	{
		foreach my $task ( @entries ) {
			next if ( grep { $_ eq $task->{args}[0]} @cronJobIDs );
			next unless $task->{args}[0] =~ /task_[0-9]*/;
			if(defined $task->{args}[1])
			{
				print TASKS join(" ", $task->{time}, $task->{args}[1]) . "\n";
			}
			else
			{
				print TASKS $task->{time} . "\n";
			}
		}
		close( TASKS );
		scheduler_stop();
		# Create new object with default dispatcher for scheduled tasks
		$cron = new Schedule::Cron( \&scheduler_dispatcher, {
												nofork => 1,
												loglevel => 0,
												log => sub { }
											   } );
		$cron->add_entry( "* * * * * */5", \&gm_monitor_all );   # re-register the game monitor job on every new scheduler object

		$cron->add_entry( "* * * * * *", \&scheduler_read_tasks );
		# Run scheduler
		$cron->run( {detach=>1, pid_file=>SCHED_PID} );
		return 1;
	}
	logger "Cannot open file " . SCHED_TASKS . " for deleting task(s) id: $name ( $! )",1;
	return -1;
}

sub scheduler_edit_task
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($name, $new_task) = decrypt_params(@_);
	if( scheduler_read_tasks() == -1 )
	{
		return -1;
	}
	my @entries = $cron->list_entries();
	if(open(TASKS, '>', SCHED_TASKS))
	{
		foreach my $task ( @entries ) {
			next unless $task->{args}[0] =~ /task_[0-9]*/;
			if($name eq $task->{args}[0])
			{
				print TASKS "$new_task\n";
			}
			else
			{
				if(defined $task->{args}[1])
				{
					print TASKS join(" ", $task->{time}, $task->{args}[1]) . "\n";
				}
				else
				{
					print TASKS $task->{time} . "\n";
				}
			}
		}
		close( TASKS );
		scheduler_stop();
		# Create new object with default dispatcher for scheduled tasks
		$cron = new Schedule::Cron( \&scheduler_dispatcher, {
												nofork => 1,
												loglevel => 0,
												log => sub { }
											   } );
		$cron->add_entry( "* * * * * */5", \&gm_monitor_all );   # re-register the game monitor job on every new scheduler object

		$cron->add_entry( "* * * * * *", \&scheduler_read_tasks );
		# Run scheduler
		$cron->run( {detach=>1, pid_file=>SCHED_PID} );
		return 1;
	}
	logger "Cannot open file " . SCHED_TASKS . " for editing task id: $name ( $! )",1;
	return -1;
}

sub scheduler_read_tasks
{
	if( open(TASKS, '<', SCHED_TASKS) )
	{
		$cron->clean_timetable();
	}
	else
	{
		# No tasks file yet means there are no scheduled tasks; that is not an error.
		return 0 if (! -e SCHED_TASKS);
		logger "Error reading tasks file $!";
		scheduler_stop();
		return -1;
	}

	my $i = 0;
	while (<TASKS>)
	{
		next if $_ =~ /^(#.*|[\s|\t]*?\n)/;
		my ($minute, $hour, $dayOfTheMonth, $month, $dayOfTheWeek, @args) = split(' ', $_);
		my $time = "$minute $hour $dayOfTheMonth $month $dayOfTheWeek";
		if("@args" =~ /^\%ACTION.*/)
		{
			$cron->add_entry($time, \&scheduler_server_action, 'task_' . $i++, "@args");
		}
		else
		{
			$cron->add_entry($time, 'task_' . $i++, "@args");
		}
	}
	close(TASKS);
	return 1;
}

sub scheduler_stop
{
	my $pid;
	if(open(PIDFILE, '<', SCHED_PID))
	{
		$pid = <PIDFILE>;
		chomp $pid;
		close(PIDFILE);
		if($pid ne "")
		{
			if( kill 0, $pid )
			{
				my $cnt = kill 9, $pid;
				if ($cnt == 1)
				{
					unlink SCHED_PID;
					return 1;
				}
			}
		}
	}
	return -1;
}

sub scheduler_list_tasks
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	if( scheduler_read_tasks() == -1 )
	{
		return -1;
	}
	my @entries = $cron->list_entries();
	my %entries_array;
	foreach my $task ( @entries ) {
		if( defined $task->{args}[1] )
		{
			$entries_array{$task->{args}[0]} = encode_base64(join(" ", $task->{time}, $task->{args}[1]));
		}
		else
		{
			$entries_array{$task->{args}[0]} = encode_base64($task->{time});
		}
	}
	if( %entries_array )
	{
		return {%entries_array};
	}
	return -1;
}

sub get_file_part
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($file, $offset) = decrypt_params(@_);
	if (!open(FILE, '<', $file))
	{
		logger "ERROR - Can't open file $file for reading.";
		return -1;
	}

	binmode(FILE);

	if($offset != 0)
	{
		return -1 unless seek FILE, $offset, 0;
	}

	my $data = "";
	my ($n, $buf);
	my $limit = $offset + 60 * 57 * 1000; #Max 3420Kb (1000 iterations) (top statistics ~ VIRT 116m, RES 47m)
	while (($n = read FILE, $buf, 60 * 57) != 0 && $offset <= $limit ) {
		$data .= $buf;
		$offset += $n;
	}
	close(FILE);

    if( $data ne "" )
	{
		my $b64zlib = encode_base64(compress($data,9));
		return "$offset;$b64zlib";
	}
	else
	{
		return -1;
	}
}

sub stop_update
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my $home_id = decrypt_param(@_);
	my $screen_id = create_screen_id(SCREEN_TYPE_UPDATE, $home_id);
	system('screen -S '.$screen_id.' -p 0 -X stuff $\'\003\'');
	if ($? == 0)
	{
		return 0;
	}
	return 1
}

sub shell_action
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($action, $arguments) = decrypt_params(@_);

	if($action eq 'remove_file')
	{
		chomp($arguments);
		unlink($arguments);
		return "1;";
	}
	elsif($action eq 'remove_recursive')
	{
		my @items = split(';', $arguments);
		foreach my $item ( @items ) {
			chomp($item);
			if(-d $item)
			{
				pathrmdir($item);
			}
			else
			{
				unlink($item);
			}
		}
		return "1;";
	}
	elsif($action eq 'create_dir')
	{
		chomp($arguments);
		mkpath($arguments);
		return "1;";
	}
	elsif($action eq 'move')
	{
		my($src, $dest) = split(';', $arguments);
		chomp($src);
		chomp($dest);
		if(-d $src)
		{
			$dest = Path::Class::Dir->new($dest, basename($src));
			dirmove($src, $dest);
		}
		else
		{
			fmove($src, $dest);
		}
		return "1;";
	}
	elsif($action eq 'rename')
	{
		my($src, $dest) = split(';', $arguments);
		chomp($src);
		chomp($dest);
		if(-d $src)
		{
			dirmove($src, $dest);
		}
		else
		{
			fmove($src, $dest);
		}
		return "1;";
	}
	elsif($action eq 'copy')
	{
		my($src, $dest) = split(';', $arguments);
		chomp($src);
		chomp($dest);
		if(-d $src)
		{
			$dest = Path::Class::Dir->new($dest, basename($src));
			dircopy($src, $dest);
		}
		else
		{
			fcopy($src, $dest);
		}
		return "1;";
	}
	elsif($action eq 'touch')
	{
		chomp($arguments);
		open(FH, '>', $arguments);
		print FH "";
		close(FH);
		return "1;";
	}
	elsif($action eq 'size')
	{
		chomp($arguments);
		my $size = 0;
		if(-d $arguments)
		{
			find(sub { $size += -s }, $arguments ? $arguments : '.');
		}
		else
		{
			$size += (stat($arguments))[7];
		}
		return "1;" . encode_list($size);
	}
	elsif($action eq 'get_cpu_usage')
	{
		my %prev_idle;
		my %prev_total;
		open(STAT, '/proc/stat');
		while (<STAT>) {
			next unless /^cpu([0-9]+)/;
			my @stat = split /\s+/, $_;
			$prev_idle{$1} = $stat[4];
			$prev_total{$1} = $stat[1] + $stat[2] + $stat[3] + $stat[4];
		}
		close STAT;
		sleep 1;
		my %idle;
		my %total;
		open(STAT, '/proc/stat');
		while (<STAT>) {
			next unless /^cpu([0-9]+)/;
			my @stat = split /\s+/, $_;
			$idle{$1} = $stat[4];
			$total{$1} = $stat[1] + $stat[2] + $stat[3] + $stat[4];
		}
		close STAT;
		my %cpu_percent_usage;
		foreach my $key ( keys %idle )
		{
			my $diff_idle = $idle{$key} - $prev_idle{$key};
			my $diff_total = $total{$key} - $prev_total{$key};
			my $percent = (100 * ($diff_total - $diff_idle)) / $diff_total;
			$percent = sprintf "%.2f", $percent unless $percent == 0;
			$cpu_percent_usage{$key} = encode_base64($percent);
		}
		return {%cpu_percent_usage};
	}
	elsif($action eq 'get_ram_usage')
	{
		my($total, $buffers, $cached, $free) = qw(0 0 0 0);
		open(STAT, '/proc/meminfo');
		while (<STAT>) {
			$total   += $1 if /MemTotal\:\s+(\d+) kB/;
			$buffers += $1 if /Buffers\:\s+(\d+) kB/;
			$cached  += $1 if /Cached\:\s+(\d+) kB/;
			$free    += $1 if /MemFree\:\s+(\d+) kB/;
		}
		close STAT;
		my $used = $total - $free - $cached - $buffers;
		my $percent = 100 * $used / $total;
		my %mem_usage;
		$mem_usage{'used'}    = encode_base64($used * 1024);
		$mem_usage{'total'}   = encode_base64($total * 1024);
		$mem_usage{'percent'} = encode_base64($percent);
		return {%mem_usage};
	}
	elsif($action eq 'get_disk_usage')
	{
		my($total, $used, $free) = qw(0 0 0);
		if(open(DF, "df -lP 2>/dev/null |"))
		{
			while(my $line = <DF>)
			{
				next unless($line =~ m{^[A-Za-z]:(?:[/\s]|\z)});
				my @fields = split(/\s+/, $line);
				next unless(@fields >= 4);
				$total += $fields[1] || 0;
				$used += $fields[2] || 0;
				$free += $fields[3] || 0;
			}
			close DF;
		}
		return {free => encode_base64(0), used => encode_base64(0), total => encode_base64(0), percent => encode_base64(0)} if($total <= 0);
		my $percent = 100 * $used / $total;
		my %disk_usage;
		$disk_usage{'free'}    = encode_base64($free * 1024);
		$disk_usage{'used'}    = encode_base64($used * 1024);
		$disk_usage{'total'}   = encode_base64($total * 1024);
		$disk_usage{'percent'} = encode_base64($percent);
		return {%disk_usage};
	}
	elsif($action eq 'get_uptime')
	{
		open(STAT, '/proc/uptime');
		my $uptime = 0;
		while (<STAT>) {
			$uptime += $1 if /^([0-9]+)/;
		}
		close STAT;
		my %upsince;
		$upsince{'0'} = encode_base64($uptime);
		$upsince{'1'} = encode_base64(time - $uptime);
		return {%upsince};
	}
	elsif($action eq 'get_tasklist')
	{
		my %taskList;
		$taskList{'task'} = encode_base64(`tasklist /fo TABLE`);
		return {%taskList};
	}
	elsif($action eq 'get_timestamp')
	{
		return "1;" . encode_list(time);
	}
	return 0;
}

sub send_steam_guard_code
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	my ($home_id, $sgc) = decrypt_params(@_);
	my $screen_id = create_screen_id(SCREEN_TYPE_UPDATE, $home_id);
	system('screen -S '.$screen_id.' -p 0 -X stuff "'.$sgc.'$(printf \\\\r)"');
	if ($? == 0)
	{
		return 0;
	}
	return 1
}

sub steam_workshop
{
	chomp(@_);
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");
	return steam_workshop_without_decrypt(decrypt_params(@_));
}

#### Run the steam client ####
### @return 1 If installation started
### @return -1 In error case.
sub steam_workshop_without_decrypt
{
	my ($home_id, $mods_full_path,
		$workshop_id, $mods_list,
		$regex, $mods_backreference_index,
		$variable, $place_after, $mod_string,
		$string_separator, $config_file_path,
		$post_install, $mod_names_list,
		$anonymous_login, $user, $pass,
		$download_method, $url_list, $filename_list) = @_;

	# Creates mods path if it doesn't exist
	if ( check_b4_chdir($mods_full_path) != 0)
	{
		return -1;
	}

	my $screen_id = create_screen_id(SCREEN_TYPE_UPDATE, $home_id);
	my @workshop_mods = split /,/, $mods_list;
	my @installcmds;

	if($download_method eq 'steamcmd')
	{
		if ( check_steam_cmd_client() == -1 )
		{
			logger "SteamCMD is unavailable; cannot run Steam Workshop installation for home ID $home_id.", 1;
			return -1;
		}
		my $steam_binary = STEAMCMD_CLIENT_BIN;
		my $installSteamFile = $screen_id . "_workshop.txt";
		my $installtxt = Path::Class::File->new(STEAMCMD_CLIENT_DIR, $installSteamFile);
		my $windows_mods_path = clean(`cygpath -wa $mods_full_path`);

		open  FILE, '>', $installtxt;
		print FILE "\@ShutdownOnFailedCommand 1\n";
		print FILE "\@NoPromptForPassword 1\n";
		if($anonymous_login eq "0")
		{
			print FILE "login $user $pass\n";
		}
		else
		{
			print FILE "login anonymous\n";
		}
		print FILE "force_install_dir \"$windows_mods_path\"\n";
		foreach my $workshop_mod (@workshop_mods)
		{
			print FILE "workshop_download_item $workshop_id $workshop_mod\n";
		}
		print FILE "exit\n";
		close FILE;
		my $windows_installtxt = clean(`cygpath -wa $installtxt`);
		$windows_installtxt =~ s/\\/\\\\/g;
		@installcmds = ("$steam_binary +runscript $windows_installtxt +exit; rm -f '$installtxt'");
	}

	if($download_method eq 'steamapi')
	{
		my @urls =  split /,/, $url_list;
		my @filenames =  split /,/, $filename_list;
		my $index = 0;
		foreach my $workshop_mod_id (@workshop_mods)
		{
			my $steamcmd_download_path = '/steamapps/workshop/content/'.$workshop_id.'/'.$workshop_mod_id.'/';

			my $workshop_mod_path = $mods_full_path.$steamcmd_download_path;
			if(!-d $workshop_mod_path && !mkpath $workshop_mod_path)
			{
				logger "Folder $workshop_mod_path could not be created.";
				$index++;
				next;
			}
			my $url = $urls[$index];
			my $filename = $filenames[$index];
			my $download_file_path = Path::Class::File->new($workshop_mod_path, "$filename");
			$installcmds[$index] = "wget -O \"$download_file_path\" \"$url\"";
			$index++;
		}
	}

	my $log_file = Path::Class::File->new(SCREEN_LOGS_DIR, "screenlog.$screen_id");
	backup_home_log($home_id, $log_file);

	my $precmd = "";
	my $postcmd = "";

	$postcmd .= generate_post_install_scripts($mods_full_path, $workshop_id, $mods_list,
											  $regex, $mods_backreference_index,
											  $variable, $place_after, $mod_string,
											  $string_separator, $config_file_path,
											  $post_install, $mod_names_list, $home_id);

	my $bash_scripts_path = MANUAL_TMP_DIR . "/home_id_" . $home_id;

	if ( check_b4_chdir($bash_scripts_path) != 0)
	{
		return -1;
	}

	my $installfile = create_bash_scripts($mods_full_path, $bash_scripts_path, $precmd, $postcmd, @installcmds);

	my $screen_cmd = create_screen_cmd($screen_id, "./$installfile");

	logger "Installing Steam Workshop content on server Home ID " . $home_id;
	system($screen_cmd);

	return 1;
}

sub	generate_post_install_scripts
{
	my ($mods_full_path, $workshop_id, $mods_list,
		$regex, $mods_backreference_index,
		$variable, $place_after, $mod_string,
		$string_separator, $config_file_path,
		$post_install, $mod_names_list, $home_id) = @_;

	my $post_install_scripts = "";
	my $mods_info_path = Path::Class::Dir->new(AGENT_RUN_DIR, 'WorkshopModsInfo');
	$post_install_scripts .= "mods_full_path=\"$mods_full_path\"\n".
							 "workshop_id=\"$workshop_id\"\n".
							 "home_id=\"$home_id\"\n".
							 "regex=\"$regex\"\n".
							 "mods_backreference_index=\"$mods_backreference_index\"\n".
							 "variable=\"$variable\"\n".
							 "place_after=\"$place_after\"\n".
							 "string_separator=\"$string_separator\"\n".
							 "config_file_path=\"$config_file_path\"\n".
							 "mods_info_path=\"$mods_info_path/\"\n".
							 "mods_info_home_path=\"$mods_info_path/home_$home_id/\"\n".
							 "workshop_status_path=\"$mods_full_path/WorkshopInstallStatus.json\"\n".
							 "write_workshop_status(){ status=\"\$1\"; message=\"\$2\"; now=\"\$(date '+%Y-%m-%d %H:%M:%S')\"; message_json=\$(printf '%s' \"\$message\"|sed 's/\\\\/\\\\\\\\/g;s/\"/\\\\\"/g'); printf '{\"operation\":\"steam_workshop\",\"home_id\":\"%s\",\"workshop_app_id\":\"%s\",\"status\":\"%s\",\"message\":\"%s\",\"updated_at\":\"%s\"}\\n' \"\$home_id\" \"\$workshop_id\" \"\$status\" \"\$message_json\" \"\$now\" > \"\$workshop_status_path\"; }\n".
							 "write_workshop_status running \"Workshop install running\"\n".
							 "trap 'rc=\$?; if [ \$rc -ne 0 ]; then write_workshop_status failed \"Workshop install failed\"; echo WORKSHOP_INSTALL_FAILED; fi' EXIT\n";
	my @workshop_mods = split /,/, $mods_list;
	my @mod_names = split /,/, $mod_names_list;

	my $index = 0;
	foreach my $workshop_mod_id (@workshop_mods)
	{
		my $steamcmd_download_path = '/steamapps/workshop/content/'.$workshop_id.'/'.$workshop_mod_id.'/';
		my $workshop_mod_path = $mods_full_path.$steamcmd_download_path;
		my $this_mod_string = $mod_string;
		if(!defined $this_mod_string || $this_mod_string eq '')
		{
			$this_mod_string = '%workshop_mod_id%';
		}
		$this_mod_string =~ s/\%workshop_mod_id\%/$workshop_mod_id/g;

		$post_install_scripts .= "mod_string[$index]=\"$this_mod_string\"\n".
								 "mod_name[$index]=\"".$mod_names[$index]."\"\n".
								 "workshop_mod_id[$index]=\"$workshop_mod_id\"\n".
								 "workshop_mod_path[$index]=\"$workshop_mod_path\"\n";
		$index++;
	}

	$post_install_scripts .= 'i=0'."\n".
							 'for mod_id in "${workshop_mod_id[@]}"'."\n".
							 'do'."\n".
							 '	first_file="$(ls "${workshop_mod_path[$i]}"| sort -n | head -1)"'."\n";

	my @post_install_lines = split /[\r\n]+/, $post_install;
	foreach my $line (@post_install_lines) {
		if($line ne ""){
			$line =~ s/\%mods_full_path\%/\$mods_full_path/g;
			$line =~ s/\%workshop_mod_id\%/\$mod_id/g;
			$line =~ s/\%first_file\%/\$first_file/g;
			$post_install_scripts .= "\t".$line."\n";
		}
	}

	$post_install_scripts .= '	first_file_string="\%first_file%"'."\n".
							 '	if [ -z "${mod_string[$i]##*$first_file_string*}" ];then'."\n".
							 '		mod_string[$i]="${mod_string[$i]/$first_file_string/$first_file}"'."\n".
							 '	fi'."\n";

	if(defined $config_file_path && $config_file_path ne '')
	{
		$post_install_scripts .= '	if [ ! -e "$config_file_path" ];then'."\n".
								 '		if [ ! -d "$(dirname "$config_file_path")" ];then mkdir -p "$(dirname "$config_file_path")";fi'."\n".
								 '		echo -e "${place_after}\n${variable}" > "$config_file_path"'."\n".
								 '	fi'."\n".
								 '	file_content=$(cat "$config_file_path")'."\n".
								 '	if [[ $file_content =~ $regex ]]; then'."\n".
								 '		full_match="${BASH_REMATCH[0]}"'."\n".
								 '		mods_match="${BASH_REMATCH[$mods_backreference_index]}"'."\n".
								 '		found=1'."\n".
								 '	else'."\n".
								 '		found=0'."\n".
								 '	fi'."\n".
								 '	if [ $found == 1 ] && [ "X$full_match" != "X" ];then'."\n".
								 '		if [ "X$mods_match" == "X" ];then'."\n".
								 '			new_mods=$(echo -e "${full_match}${mod_string[$i]}")'."\n".
								 '			echo -e "${file_content/$full_match/$new_mods}">"$config_file_path"'."\n".
								 '		else'."\n".
								 '			if [ ! -z "${mods_match##*${mod_string[$i]}*}" ];then'."\n".
								 '				new_mods=$(echo -e "${full_match}${string_separator}${mod_string[$i]}")'."\n".
								 '				echo -e "${file_content/$full_match/$new_mods}">"$config_file_path"'."\n".
								 '			fi'."\n".
								 '		fi'."\n".
								 '	else'."\n".
								 '		if [ "X$place_after" == "X" ];then'."\n".
								 '			echo -e "${file_content}${variable}${mod_string[$i]}">"$config_file_path"'."\n".
								 '		else'."\n".
								 '			if [ -z "${file_content##*${place_after}*}" ];then'."\n".
								 '				new_var="${variable}${mod_string[$i]}"'."\n".
								 '				place_after_esc=$(echo -e "$place_after"|sed -e \'s/[]\\/$*.^[]/\\\\&/g\')'."\n".
								 '				echo -e "$file_content"|sed \'/\'$place_after_esc\'/a \'$new_var>"$config_file_path"'."\n".
								 '			else'."\n".
								 '				echo -e "${file_content}${place_after}\n${variable}${mod_string[$i]}">"$config_file_path"'."\n".
								 '			fi'."\n".
								 '		fi'."\n".
								 '	fi'."\n";
	}

	$post_install_scripts .=
							 '	if [ ! -d "${mods_info_path}" ];then mkdir -p "${mods_info_path}";fi'."\n".
							 '	if [ ! -d "${mods_info_home_path}" ];then mkdir -p "${mods_info_home_path}";fi'."\n".
							 '	installed_path=""'."\n".
							 '	if [ -e "$mods_full_path/${mod_string[$i]}" ];then installed_path="$mods_full_path/${mod_string[$i]}";fi'."\n".
							 '	if [ -z "$installed_path" ] && [ -e "$mods_full_path/@$mod_id" ];then installed_path="$mods_full_path/@$mod_id";fi'."\n".
							 '	if [ -z "$installed_path" ] && [ -e "$mods_full_path/$mod_id" ];then installed_path="$mods_full_path/$mod_id";fi'."\n".
							 '	installed_folder="$(basename "$installed_path")"'."\n".
							 "	install_time=\"\$(date '+%Y-%m-%d %H:%M:%S')\"\n".
							 '	printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" "${mod_string[$i]}" "$mod_id" "${mod_name[$i]}" "$installed_folder" "$installed_path" "$workshop_id" "installed" "$install_time" "$install_time" > "${mods_info_home_path}${mod_id}.gspmod"'."\n".
							 '	printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" "${mod_string[$i]}" "$mod_id" "${mod_name[$i]}" "$installed_folder" "$installed_path" "$workshop_id" "installed" "$install_time" "$install_time" > "${mods_info_path}${mod_string[$i]}.gspmod"'."\n".
							 '	i=$(expr $i + 1)'."\n".
							 'done'."\n".
							 'write_workshop_status completed "Workshop install completed"'."\n".
							 'trap - EXIT'."\n".
							 'echo WORKSHOP_INSTALL_COMPLETE'."\n";
	return "$post_install_scripts";
}

sub get_workshop_mods_info()
{
	return "Bad Encryption Key" unless(decrypt_param(pop(@_)) eq "Encryption checking OK");

	my ($home_id) = decrypt_params(@_);
	my $mods_info_dir_path = Path::Class::Dir->new(AGENT_RUN_DIR, 'WorkshopModsInfo');
	if(defined $home_id && $home_id =~ /^\d+$/)
	{
		my $home_mods_info_dir_path = Path::Class::Dir->new($mods_info_dir_path, "home_$home_id");
		$mods_info_dir_path = $home_mods_info_dir_path if(-d $home_mods_info_dir_path);
	}

	if(-d $mods_info_dir_path)
	{
		opendir(MODS_INFO_DIR, $mods_info_dir_path) or return -1;
		my @mods_info;
		while(my $mod_info_file = readdir(MODS_INFO_DIR))
		{
			if($mod_info_file =~ /\.gspmod$/)
			{
				my $mod_info_file_path = Path::Class::File->new($mods_info_dir_path, $mod_info_file);
				if(open(my $fh, '<:encoding(UTF-8)', $mod_info_file_path))
				{
					my $row = <$fh>;
					chomp $row;
					if($row ne "")
					{
						my ($string_name, $ext) = split(/\.gsp/, $mod_info_file);
						if(index($row, "\t") >= 0)
						{
							push @mods_info, $row;
						}
						else
						{
							push @mods_info, "$string_name:$row";
						}
					}
					close($fh);
				}
			}
		}
		closedir(MODS_INFO_DIR);
		return "1;".encode_list(@mods_info);
	}

	return -1;
}

sub is_integer {
   defined $_[0] && $_[0] =~ /^[+-]?\d+$/;
}
