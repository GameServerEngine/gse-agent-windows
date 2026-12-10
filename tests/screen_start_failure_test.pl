#!/usr/bin/perl
# run_install_screen must report failure when screen cannot start a session.
use strict; use warnings;
use FindBin; use File::Temp qw(tempdir);
open my $fh, '<', "$FindBin::Bin/../AgentScripts/agent_core.pl" or die $!;
local $/; my $src = <$fh>; close $fh;
$src =~ s/\r//g;
my ($code) = $src =~ /^(sub run_install_screen\n\{.*?^\})/ms or die "sub not found";
our @logged;
sub logger { push @logged, $_[0] }
eval "$code; 1" or die $@;
my $dir = tempdir(CLEANUP => 1);
$ENV{PATH} = "$dir:$ENV{PATH}";
sub fake_screen {
	my ($rc, $list) = @_;
	open my $s, '>', "$dir/screen" or die $!;
	print $s "#!/bin/sh\nif [ \"\$1\" = -ls ]; then echo '$list'; exit 1; fi\nexit $rc\n";
	close $s; chmod 0755, "$dir/screen";
}
my $fail = 0;
for my $case ([0, 'No Sockets found.', 1, 'started'],
	[1, 'Directory /home/x/.screen must have mode 700.', 0, 'wrong mode'],
	[0, 'Cannot opendir /home/x/.screen: Permission denied', 0, 'unreadable directory']) {
	my ($rc, $list, $want, $name) = @$case;
	fake_screen($rc, $list);
	my $got = run_install_screen('screen -d -m true', 'TEST');
	print $got == $want ? "ok $name\n" : "FAIL $name\n";
	$fail++ if $got != $want;
}
# The agent's RPC server ignores SIGCHLD, which makes system() return -1 unless the sub restores it.
{
	local $SIG{CHLD} = 'IGNORE';
	fake_screen(0, 'There is a screen on:');
	my $got = run_install_screen('screen -d -m true', 'TEST');
	print $got ? "ok started with SIGCHLD ignored\n" : "FAIL started with SIGCHLD ignored\n";
	$fail++ unless $got;
}
exit($fail ? 1 : 0);
