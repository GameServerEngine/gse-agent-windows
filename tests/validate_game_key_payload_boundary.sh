#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
agent_file="$repo_root/AgentScripts/agent_core.pl"
contract_file="$repo_root/docs/GAME_SERVER_LIFECYCLE_CONTRACT.md"
process_doc="$repo_root/docs/PROCESS_MANAGEMENT.md"
panel_doc="$repo_root/docs/PANEL_INTEGRATION.md"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[ -f "$agent_file" ] || fail "missing AgentScripts/agent_core.pl"
[ -f "$contract_file" ] || fail "missing docs/GAME_SERVER_LIFECYCLE_CONTRACT.md"

perl -Mstrict -Mwarnings - "$agent_file" "$contract_file" "$process_doc" "$panel_doc" <<'PERL' || exit 1
use strict;
use warnings;

my ($agent_file, $contract_file, $process_doc, $panel_doc) = @ARGV;

sub read_file {
	my ($path) = @_;
	open(my $fh, '<', $path) or die "FAIL: cannot read $path: $!\n";
	my $content = do { local $/; <$fh> };
	close($fh);
	return $content;
}

sub fail {
	my ($message) = @_;
	die "FAIL: $message\n";
}

sub require_text {
	my ($text, $needle, $description) = @_;
	index($text, $needle) >= 0 or fail("missing $description");
}

sub reject_text {
	my ($text, $needle, $description) = @_;
	index($text, $needle) < 0 or fail("unexpected $description");
}

sub require_order {
	my ($text, $first, $second, $description) = @_;
	my $first_index = index($text, $first);
	my $second_index = index($text, $second);
	$first_index >= 0 or fail("missing first marker for $description");
	$second_index >= 0 or fail("missing second marker for $description");
	$first_index < $second_index or fail("wrong order for $description");
}

my $source = read_file($agent_file);
my $contract = read_file($contract_file);
my $process_doc_text = read_file($process_doc);
my $panel_doc_text = read_file($panel_doc);

require_text($source, 'use File::Spec;', "File::Spec path normalization import");

$source =~ /sub validate_game_key_without_decrypt\s*\{(.*?)\n\}\n\n# Normalizes/s
	or fail("cannot locate validate_game_key_without_decrypt body");
my $validator = $1;
require_text($validator, 'game_key is required', "required game_key rejection");
require_text($validator, 'm![/\\\\]!', "slash and backslash rejection");
require_text($validator, '$game_key =~ /:/', "drive and stream prefix rejection");
require_text($validator, '$game_key =~ /[\\x00-\\x1f\\x7f]/', "control character rejection");
require_text($validator, '$game_key eq "." || $game_key eq ".." || $game_key =~ /\\.\\./', "traversal rejection");
require_text($validator, '$game_key =~ /[. ]$/', "Windows trailing dot/space rejection");
require_text($validator, 'con|prn|aux|nul|com[1-9]|lpt[1-9]', "reserved Windows name rejection");

$source =~ /sub resolve_game_payload_root_without_decrypt\s*\{(.*?)\n\}\n\n# Temporary compatibility/s
	or fail("cannot locate resolve_game_payload_root_without_decrypt body");
my $root_resolver = $1;
require_text($root_resolver, 'validate_game_key_without_decrypt($game_key)', "game key checked before the game root is used");
require_text($root_resolver, 'File::Spec->catdir($management_abs, "gamefiles")', "game_root is management_home/gamefiles");
require_text($root_resolver, 'abs_path($candidate)', "existing symlink escape check");
require_text($root_resolver, 'lifecycle_path_is_inside_without_decrypt($management_abs, $candidate_compare)', "management containment check");

$source =~ /sub universal_start_without_decrypt\s*\{(.*?)\n\}\n\n# Returns the number of CPUs available\./s
	or fail("cannot locate universal_start_without_decrypt body");
my $start = $1;
# Start: the RPC home_path is the management home; the game runs from its gamefiles folder, and the
# game manager keeps its state file in the management home (GameManager.pm, dir_for).
require_text($start, 'my $management_home = $home_path', "RPC home_path kept as management_home");
require_text($start, '$mgmt_win\\\\gamefiles\\\\$exe_base', "game executable under management_home\\gamefiles");
require_text($start, 'workdir => "$mgmt_win\\\\gamefiles"', "game runs from management_home\\gamefiles");
reject_text($start, 'set_desired_state_without_decrypt(', "old desired-state markers written by Start");
reject_text($start, 'write_bot_definition_without_decrypt(', "bot.def written by Start");
require_text($source, 'dir_for         => sub { my ($gid) = @_; return GAME_HOMES_WIN . "\\\\$gid"; }', "game manager state lives in the management home");
$source =~ /sub start_rsync_install\s*\{(.*?)\n\}\n\n### \@return PID/s
	or fail("cannot locate start_rsync_install body");
my $rsync = $1;
require_text($rsync, '$game_key) = decrypt_params(@_)', "rsync accepts optional game_key");
require_text($rsync, 'resolve_payload_root_for_current_rpc_without_decrypt($home_path, $game_key, "start_rsync_install")', "rsync payload resolver");
require_text($rsync, 'create_bash_scripts( $payload_root, $bash_scripts_path', "rsync scripts cd to payload root");

$source =~ /sub steam_cmd_without_decrypt\s*\{(.*?)\n\}\n\nsub fetch_steam_version/s
	or fail("cannot locate steam_cmd_without_decrypt body");
my $steam = $1;
require_text($steam, '$arch_bits, $game_key, $mode) = @_;', "steam update accepts optional game_key");
require_text($steam, 'resolve_payload_root_for_current_rpc_without_decrypt($home_path, $game_key, "steam_cmd")', "steam payload resolver");
require_text($steam, 'print FILE "force_install_dir \\"$windows_payload_root\\"\\n";', "SteamCMD installs to payload root");
require_text($steam, 'create_bash_scripts( $payload_root, $bash_scripts_path', "Steam scripts cd to payload root");

$source =~ /sub automatic_steam_update\s*\{(.*?)\n\}\n\nsub rsync_progress/s
	or fail("cannot locate automatic_steam_update body");
my $auto_steam = $1;
require_text($auto_steam, '$arch_bits, $game_key)', "automatic update passes game_key into Steam update");
require_text($auto_steam, 'universal_start_without_decrypt($home_id, $game_home', "automatic restart still uses management_home RPC argument");

foreach my $doc ($contract, $process_doc_text, $panel_doc_text)
{
	require_text($doc, '<management_home>/gamefiles', "documented game payload root");
	require_text($doc, 'No automatic', "documented no migration tooling");
}
require_text($contract, 'Panel And Linux Handoff', "Panel/Linux handoff section");
require_text($contract, 'KCWin Smoke Test', "KCWin smoke test section");

print "Game-key payload boundary validation passed.\n";
PERL
