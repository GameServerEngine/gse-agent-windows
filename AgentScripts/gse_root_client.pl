#!/usr/bin/perl
# Command-line client of the GSE-Root service, for shell scripts the agent writes (install and start scripts).
#   perl /AgentScripts/gse_root_client.pl fix-home /home/gameserver/951
# Prints the service's reply text on error and exits with its code (255 when the service is not reachable).
use strict;
use warnings;
use FindBin qw($Bin);
use lib $Bin;
use GSE::RootClient qw(gse_root);

my ($code, $text) = gse_root(@ARGV);
print STDERR "gse-root: $text\n" if $code != 0;
exit($code < 0 ? 255 : $code);
