#!/usr/bin/env bash
set -euo pipefail

# Regression test for the empty-start-command bug: the Windows service is launched by
# cygrunsrv as a non-login bash (cygrunsrv -p /bin/bash -a agent_service_wrapper.sh),
# so /etc/profile never runs and PATH is whatever the Windows service environment
# provides, which does not include the install's own Cygwin bin directories. Every
# `cygpath` backtick call in agent_core.pl silently returns "" in that environment,
# and the old watchdog generator still returned a well-formed screen command
# built around that empty path: `cmd.exe /c ""`. This asserts the fix stays in place:
# (1) PATH is repaired at process start so cygpath/screen/wmic/tasklist resolve, and
# (2) Start refuses to launch when the server folder's Windows path is still empty.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
agent_file="$repo_root/AgentScripts/agent_core.pl"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[ -f "$agent_file" ] || fail "missing AgentScripts/agent_core.pl"

perl -Mstrict -Mwarnings - "$agent_file" <<'PERL' || exit 1
use strict;
use warnings;

my ($agent_file) = @ARGV;
open(my $fh, '<', $agent_file) or die "FAIL: cannot read $agent_file: $!\n";
my $source = do { local $/; <$fh> };
close($fh);

sub fail {
	my ($message) = @_;
	die "FAIL: $message\n";
}

sub require_text {
	my ($text, $needle, $description) = @_;
	index($text, $needle) >= 0 or fail("missing $description");
}

sub require_order {
	my ($text, $first, $second, $description) = @_;
	my $first_index = index($text, $first);
	my $second_index = index($text, $second);
	$first_index >= 0 or fail("missing first marker for $description");
	$second_index >= 0 or fail("missing second marker for $description");
	$first_index < $second_index or fail("wrong order for $description");
}

# (1) PATH repair must happen before any other code (including Cfg::Config load,
# which itself may shell out) runs, and must come from the install's own directory
# rather than assuming an inherited login-shell PATH.
require_order($source, 'use FindBin qw($Bin)', 'abs_path("$Bin/..")', "PATH repair uses FindBin-derived install root");
require_order($source, 'abs_path("$Bin/..")', 'use constant AGENT_RUN_DIR', "PATH repair runs before config/module loads that may shell out");
require_text($source, '$ENV{PATH} = join(":", @bin_dirs, ($ENV{PATH} || ""))', "PATH is prepended with the install's own bin directories, not replaced");

# (2) Start must never launch a game command built on an empty Windows folder path; the
# empty-path check must follow the cygpath call and come before the game manager start.
$source =~ /sub universal_start_without_decrypt\s*\{(.*?)\n\}\n/s
	or fail("cannot locate universal_start_without_decrypt body");
my $start = $1;

require_text($start, 'my $mgmt_win = clean(`cygpath -wa "$management_home"`);', "cygpath call for the server folder");
require_order($start,
	'my $mgmt_win = clean(`cygpath -wa "$management_home"`);',
	'if($mgmt_win eq "")',
	"empty folder check follows the cygpath call");
require_order($start, 'if($mgmt_win eq "")', 'return -10;', "empty folder check returns before anything is launched");
require_order($start, 'return -10;', 'gm()->start(', "empty folder check runs before the game manager start");

print "Start empty-folder-path guard and service PATH repair validation passed.\n";
PERL
