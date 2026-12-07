#!/usr/bin/perl
# perl tests/status_baseline_windows_test.pl - daily folder size and server baseline of the Windows
# agent's status_sample. Loads the status_* subs from AgentScripts/agent_core.pl without starting it.
use strict;
use warnings;
use FindBin;
use POSIX ();
use Fcntl qw(:flock O_WRONLY O_CREAT O_EXCL);
use JSON::PP;
use Digest::SHA;
use File::Temp qw(tempdir);

my $run = tempdir(CLEANUP => 1);
my $vol = tempdir(CLEANUP => 1);
eval "use constant AGENT_RUN_DIR => '$run'; use constant GAME_HOMES_WIN => '$vol'; 1" or die $@;
my $src = do { local $/; open(my $fh, '<', "$FindBin::Bin/../AgentScripts/agent_core.pl") or die $!; <$fh> };
$src =~ /^(use constant STATUS_DISK_EVERY.*?\nuse constant STATUS_BASELINE_EVERY[^\n]*\n)/ms or die 'constants';
eval $1; die $@ if $@;
foreach my $name (qw(status_core_count status_machine_busy status_home_installed_at status_home_disk status_baseline status_measure_baseline)) {
    $src =~ /^(sub $name\n\{.*?^\})/ms or die "sub $name not found";
    eval $1; die $@ if $@;
}

my $fail = 0;
sub check { my ($ok, $name) = @_; print(($ok ? "ok" : "FAIL"), " - $name\n"); $fail++ unless $ok; }

check(status_core_count() >= 1, 'core count read');
my $r = status_measure_baseline($vol);
check(($r->{cpu_score} || 0) > 0 && ($r->{disk_write_mb_s} || 0) > 0 && defined $r->{fsync_ms_p95}, 'baseline measured');
opendir(my $dh, $vol); check(!grep({ /gse-baseline/ } readdir($dh)), 'test file removed'); closedir($dh);

my $home = tempdir(CLEANUP => 1);
my $now = time();
open(my $c, '>', "$home/disk-usage"); print $c "$now 777\n"; close $c;
my ($bytes, $at) = status_home_disk($home);
check($bytes eq '777' && $at == $now, 'fresh size comes from the cache');
check(!-e "$run/disk-usage.running", 'no measurement started while fresh');
mkdir "$home/gamefiles"; mkdir "$home/gamefiles/steamapps";
open(my $m, '>', "$home/gamefiles/steamapps/appmanifest_1.acf"); close $m;
utime($now + 5, $now + 5, "$home/gamefiles/steamapps/appmanifest_1.acf");
check(status_home_installed_at($home) == $now + 5, 'SteamCMD manifest gives the update time');
($bytes) = status_home_disk($home);
check($bytes eq '777', 'size after an update still answered at once');
if (!status_machine_busy(1)) {
    my $line = '';
    for (1 .. 100) {
        open($c, '<', "$home/disk-usage"); $line = <$c> // ''; close $c;
        last if $line !~ / 777$/ && !-e "$run/disk-usage.running";
        select(undef, undef, undef, 0.1);
    }
    check($line =~ /^(\d+) (\d+)$/ && $1 >= $now && $2 != 777, 'update triggered a new measurement');
}
exit($fail ? 1 : 0);
