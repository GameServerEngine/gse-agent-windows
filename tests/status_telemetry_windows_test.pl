#!/usr/bin/perl
# perl tests/status_telemetry_windows_test.pl - the per-server telemetry of status_sample (Windows agent).
# No Windows is needed: PowerShell output is a fixture. The subs are loaded from agent_core.pl
# without starting the agent. This does NOT test the PowerShell commands themselves; see
# docs/PANEL_INTEGRATION.md for the one-time check to run on a real Windows host.
use strict;
use warnings;
use FindBin;
use File::Temp qw(tempdir);
use JSON::PP;
use lib "$FindBin::Bin/../AgentScripts";
use GSE::Resource::InventoryWin qw(collect_windows_inventory);

my $src = do { local $/; open(my $fh, '<', "$FindBin::Bin/../AgentScripts/agent_core.pl") or die $!; <$fh> };
foreach my $name (qw(status_win_parse_processes status_win_parse_threads status_main_thread_cores
	pid_union process_window status_win_cpu_detail status_install_build
	status_win_parse_volume status_win_volume_rates status_win_host
	status_parse_df status_parse_fsutil status_pids_under_dir status_game_key))
{
	$src =~ /^(sub $name\s*\n\{.*?^\})/ms or die "sub $name not found";
	eval $1; die $@ if $@;
}

my $fail = 0;
sub check { my ($ok, $name) = @_; print(($ok ? "ok" : "FAIL"), " - $name\n"); $fail++ unless $ok; }

# Process snapshot text. PID 0 is dropped; the last process has no start time.
my $text = join("\n",
	"0|0|System Idle Process|99999|8192|132000000000000000",
	"4|0|System|12.5|139264|132000000000000001",
	"100|4|srcds.exe|30.25|2000000|133000000000000000",
	"101|100|child.exe|1.5|500000|133000000000000100",
	"102|4|nostart.exe|2|1000|",
	"garbage line", "");
my ($cpu, $ws, $name, $parent, $born) = status_win_parse_processes($text);
check(!exists $cpu->{0}, 'idle process is not counted');
check($cpu->{100} == 30.25 && $ws->{100} == 2000000 && $name->{100} eq 'srcds' && $parent->{101} == 100, 'fields parsed, .exe removed');
check($born->{100} eq '133000000000000000', 'start time kept exactly');
check(!exists $born->{102} && exists $cpu->{102}, 'no start time: process counted for CPU/RAM but never an identity');
check(!exists $cpu->{'garbage line'}, 'garbage ignored');
my @empty = status_win_parse_processes(undef);
check(!keys %{$empty[0]}, 'no output gives an empty snapshot');

# Thread snapshot text.
my $th = status_win_parse_threads("100|7|1000000\r\n100|8|500000\r\nbad\r\n101|9|20\r\n");
check($th->{100}{7} == 1000000 && $th->{101}{9} == 20 && scalar(keys %{$th->{100}}) == 2, 'thread lines parsed (CRLF ok)');

# Busiest thread. Window 1 s = 10,000,000 ticks per core.
my $t1 = { 100 => { 7 => 1000000, 8 => 500000 }, 101 => { 9 => 0 } };
my $t2 = { 100 => { 7 => 7000000, 8 => 900000 }, 101 => { 9 => 3000000 } };
check(abs(status_main_thread_cores([100, 101], $t1, $t2, 10000000) - 0.6) < 1e-9, 'busiest thread 6,000,000 of 10,000,000 ticks = 0.6 cores');
check(abs(status_main_thread_cores([101], $t1, $t2, 10000000) - 0.3) < 1e-9, 'only the server\'s own processes count');
check(!defined status_main_thread_cores([100], $t1, $t2, 0), 'no window is unknown');
check(status_main_thread_cores([100], { 100 => { 7 => 0 } }, { 100 => { 7 => 30000000 } }, 10000000) == 1, 'capped at one core');
check(status_main_thread_cores([], $t1, $t2, 10000000) == 0, 'stopped server gives 0');
check(!defined status_main_thread_cores([100], $t1, { 100 => { 7 => 2000000 } }, 10000000), 'thread that ended is unknown');
check(!defined status_main_thread_cores([100], $t1, { 100 => { 7 => 2000000, 8 => 600000, 99 => 5 } }, 10000000), 'thread that started is unknown');
check(!defined status_main_thread_cores([100], { 100 => { 7 => 50 } }, { 100 => { 7 => 10 } }, 10000000), 'counter reset is unknown');
check(!defined status_main_thread_cores([100], $t1, {}, 10000000), 'thread read failed is unknown');

# Identity by PID plus start time.
my %cpu_a = (100 => 30, 101 => 1);
my %cpu_b = (100 => 31.5, 101 => 1.25);
my %d1 = status_win_cpu_detail(\%cpu_a, { 100 => 'A', 101 => 'B' });
my %d2 = status_win_cpu_detail(\%cpu_b, { 100 => 'A', 101 => 'B' });
my $raw = process_window([100, 101, 100], [101, 100], \%d1, \%d2, 2);
check(abs($raw->{cpu_seconds} - 1.75) < 1e-9 && $raw->{elapsed} == 2, 'union counts each PID once');
check(!exists $raw->{read_bytes} && !exists $raw->{write_bytes}, 'no process I/O is reported on Windows');
check(!keys %{ process_window([100, 101], [100], \%d1, \%d2, 2) }, 'changed process tree is unknown');
my %d3 = status_win_cpu_detail(\%cpu_b, { 100 => 'ZZZ', 101 => 'B' });
check(!keys %{ process_window([100], [100], \%d1, \%d3, 2) }, 'reused PID (different start time) is unknown');
my %d4 = status_win_cpu_detail(\%cpu_b, { 101 => 'B' });
check(!keys %{ process_window([100], [100], \%d1, \%d4, 2) }, 'missing start time is unknown');
my %back = status_win_cpu_detail({ 100 => 5, 101 => 1 }, { 100 => 'A', 101 => 'B' });
check(!defined process_window([100], [100], \%d1, \%back, 2)->{cpu_seconds}, 'CPU counter that went backwards is unknown');
check(!keys %{ process_window([100], [100], \%d1, \%d2, 0) }, 'zero window is unknown');

# Install build: exactly one Steam build is reported, anything else is unknown.
my $home = tempdir(CLEANUP => 1);
mkdir "$home/game"; mkdir "$home/game/steamapps";
check(!defined status_install_build($home), 'no manifest is unknown');
open(my $fh, '>', "$home/game/steamapps/appmanifest_730.acf") or die; print $fh qq("AppState"\n{\n\t"buildid"\t\t"12345"\n}\n); close $fh;
check(status_install_build($home) eq '730:12345', 'one manifest gives app:build');
open($fh, '>', "$home/game/steamapps/appmanifest_731.acf") or die; print $fh qq("buildid" "9"\n); close $fh;
check(!defined status_install_build($home), 'two builds are unknown, not guessed');

# Drive counters: serial, bytes read, bytes written, reads, writes, latency ticks, transfers, ticks per second.
my $va = status_win_parse_volume("1A2B3C4D|1000000|500000|100|50|20000000|150|10000000\r\n");
check($va->{serial} eq '1A2B3C4D' && $va->{read_bytes} == 1000000 && $va->{freq} == 10000000, 'volume snapshot parsed');
check(!keys %{ status_win_parse_volume('') } && !keys %{ status_win_parse_volume(undef) }, 'no volume output is empty');
check(!keys %{ status_win_parse_volume("1A2B3C4D|1|2|3|4|5|6") }, 'too few fields is empty');
check(!keys %{ status_win_parse_volume("1A2B3C4D|1|2|3|4|5|6|x") }, 'a non-number is empty');
check(!keys %{ status_win_parse_volume("|1|2|3|4|5|6|7") }, 'no serial is empty');
check(!keys %{ status_win_parse_volume("A;rm|1|2|3|4|5|6|7") }, 'a serial that is not hex is refused');

my $vb = status_win_parse_volume("1A2B3C4D|3000000|1500000|300|150|50000000|250|10000000");
my $rates = status_win_volume_rates($va, $vb, 2);
check($rates->{read_bps} == 1000000 && $rates->{write_bps} == 500000 && $rates->{iops} == 150, 'volume rates over 2 seconds');
# 30,000,000 ticks / 10,000,000 per second = 3 s of service time over 100 transfers = 30 ms.
check(abs($rates->{latency_ms} - 30) < 1e-9, 'latency is service time per transfer');
my %same = %$va;
check(!defined status_win_volume_rates($va, \%same, 2)->{latency_ms} && defined status_win_volume_rates($va, \%same, 2)->{iops},
	'no transfers in the window: rates known, latency unknown');
check(!keys %{ status_win_volume_rates($va, $vb, 0) }, 'zero window is unknown');
check(!keys %{ status_win_volume_rates($vb, $va, 2) }, 'counters that went backwards are unknown');
my %other = (%$vb, serial => 'FFFF0000');
check(!keys %{ status_win_volume_rates($va, \%other, 2) }, 'a different volume is unknown');
check(!keys %{ status_win_volume_rates($va, {}, 2) }, 'second reading failed is unknown');

# Host report from the real game3 inventory capture (Windows Server 2022 KVM guest).
my $game3 = do { local $/; open(my $gf, '<', "$FindBin::Bin/fixtures/inventory_windows_game3_raw.json") or die $!; <$gf> };
sub game3_without { my ($pattern, $with) = @_; (my $t = $game3) =~ s/$pattern/$with/ or die "fixture lacks $pattern"; return collect_windows_inventory(raw_json => $t, game_path => 'C:\\GSE\\home'); }
my $inv = collect_windows_inventory(raw_json => $game3, game_path => 'C:\\GSE\\home');
my %base = (inventory => $inv, drive => 'C:', game_root => 'C:\\GSE\\home', serial => '1A2B3C4D', rates => $rates, os_cpus => 8,
	total1 => 1000, idle1 => 500, total2 => 1800, idle2 => 1100);
my $host = status_win_host(%base);
check($host && $host->{version} == 2 && $host->{platform} eq 'windows' && $host->{game_root} eq 'C:\\GSE\\home', 'host report built');
check($host->{volume} eq 'C:-1A2B3C4D', 'volume identity is drive and serial');
check($host->{mem_total} == 20460 * 1048576 && $host->{mem_available} == 10502 * 1048576, 'RAM is what the VM sees');
check($host->{disk_total} == 549081575424 && $host->{disk_available} == 297383886848, 'disk is the game drive');
# 800 ticks in the window, 600 of them idle: 25% busy of 8 CPUs.
check(abs($host->{busy_cpus} - 2) < 1e-9, 'busy CPUs from the CPU totals');
check($host->{read_bps} == 1000000 && $host->{iops} == 150 && abs($host->{latency_ms} - 30) < 1e-9, 'volume figures included');
check($host->{limits}{host_side_cpu_memory_limits} eq 'not_visible_from_guest' && $host->{limits}{cpu_steal} eq 'not_reported'
	&& $host->{limits}{agent_applied_caps} eq 'none', 'limits state what cannot be seen');
check(!exists $host->{steal_fraction}, 'no CPU steal is invented');
my $json_host = decode_json(encode_json($host));
check($json_host->{inventory}{cpu}{model} eq 'AMD Ryzen 7 3800X 8-Core Processor' && ref $json_host->{limits} eq 'HASH', 'report encodes as JSON');

# Fail closed: each missing fact removes the whole report or the figure, never becomes 0.
check(!defined status_win_host(%base, serial => undef), 'no volume serial: no report');
check(!defined status_win_host(%base, serial => ''), 'empty volume serial: no report');
check(!defined status_win_host(%base, inventory => undef), 'no inventory: no report');
check(!defined status_win_host(%base, drive => 'D:'), 'inventory of another drive: no report');
check(!defined status_win_host(%base, game_root => undef), 'no game root: no report');
check(!defined status_win_host(%base, inventory => game3_without('"hypervisor_present":true,', '')), 'unknown virtualization: no report');
check(!defined status_win_host(%base, inventory => game3_without('"logical_processors":8,', '')), 'unknown CPU count: no report');
check(!defined status_win_host(%base, inventory => game3_without('"volume":\{[^}]*\}', '"volume":null')), 'drive size unknown: no report');
# Without the memory API figure the inventory falls back to free memory (no standby cache): lower, so safe.
my $h2 = status_win_host(%base, inventory => game3_without('"available_mbytes":10502,', ''));
check($h2 && $h2->{mem_available} == int(10772820 / 1024) * 1048576, 'free memory fallback is used, not invented');
my $no_ram = game3_without('"available_mbytes":10502,', '');
delete $no_ram->{memory}{available_mib};
my $h3 = status_win_host(%base, inventory => $no_ram);
check($h3 && !exists $h3->{mem_available}, 'no free RAM reading: figure left out so the panel rejects the host');
check(!exists status_win_host(%base, rates => {})->{read_bps}, 'no volume rates: figures left out');
check(!exists status_win_host(%base, os_cpus => 4)->{busy_cpus}, 'Cygwin sees a different CPU count: busy CPUs unknown');
check(!exists status_win_host(%base, total2 => 1000)->{busy_cpus}, 'no time passed in CPU totals: busy CPUs unknown');
check(!exists status_win_host(%base, idle2 => 400)->{busy_cpus}, 'idle counter went backwards: busy CPUs unknown');

# Disk of the game drive: the df line is read from the right, so a drive name with a space still works.
my ($dt, $du) = status_parse_df("Filesystem 1024-blocks Used Available Capacity Mounted on\nC:\\ 104857600 52428800 52428800 50% /cygdrive/c\n");
check($dt == 104857600 * 1024 && $du == 52428800 * 1024, 'df line gives total and used bytes');
my @nodf = status_parse_df('');
check($nodf[0] == 0 && $nodf[1] == 0, 'no df output gives 0/0');

# fsutil output: comma digit groups, a missing line, and junk.
my ($ft, $fu) = status_parse_fsutil("Total free bytes                : 297,120,079,872 (276.7 GB)\nTotal bytes                     : 549,081,575,424 (511.4 GB)\n");
check($ft == 549081575424 && $fu == 549081575424 - 297120079872, 'fsutil gives total and used bytes');
my @nofree = status_parse_fsutil("Total bytes                     : 549,081,575,424 (511.4 GB)\n");
check($nofree[0] == 0 && $nofree[1] == 0, 'fsutil without the free line gives 0/0');
my @junk = status_parse_fsutil("Error: Access is denied.\n");
check($junk[0] == 0 && $junk[1] == 0, 'fsutil junk gives 0/0');

# The real game is found by its program folder, even when the launcher is not its parent.
my %paths = (10 => 'C:\\gse\\home\\gameserver\\7\\arma2oaserver.exe', 11 => 'c:\\GSE\\Home\\GameServer\\70\\other.exe', 12 => 'C:\\Windows\\cmd.exe');
my @in = status_pids_under_dir('C:\\gse\\home\\gameserver\\7', \%paths, 1);
check("@in" eq '10', 'only the process inside folder 7 (not folder 70) is found');
my @none = status_pids_under_dir('C:\\gse\\home\\gameserver\\7', {}, 1);
check(!@none, 'no processes gives nothing');

# Game key from a startup file.
my $sdir = tempdir(CLEANUP => 1);
open(my $sf, '>', "$sdir/1.2.3.4-2302") or die;
print $sf "7,/h/7,arma2oaserver.exe,.,,2302,1.2.3.4,0,0,,,arma2oa_win32,log";
close($sf);
check(status_game_key($sdir, 7) eq 'arma2oa_win32', 'game key read from the startup file');
check(status_game_key($sdir, 8) eq '', 'unknown home has no game key');

print $fail ? "$fail failed\n" : "all windows telemetry tests passed\n";
exit($fail ? 1 : 0);
