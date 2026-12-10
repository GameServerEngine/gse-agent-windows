#!/usr/bin/perl
# Launch profiles (LaunchProfile.pm): the file checks, the locked parameter check and the saved
# settings. The Windows agent carries the same module and the same test.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/..";
use lib "$FindBin::Bin/../AgentScripts";
use File::Temp qw(tempdir);
use LaunchProfile;

my $fail = 0;
sub check { my ($ok, $name) = @_; print(($ok ? 'ok ' : 'FAIL ') . "$name\n"); $fail++ unless $ok; }

my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/game";
mkdir "$dir/outside";
open(my $fh, '>', "$dir/game/run_bepinex.sh") or die; print $fh "#!/bin/sh\n"; close $fh;
open($fh, '>', "$dir/outside/evil.sh") or die; close $fh;
symlink("$dir/outside/evil.sh", "$dir/game/link.sh");
symlink("$dir/outside", "$dir/game/linkdir");

my ($mode, $file) = LaunchProfile::parse('wrap|run_bepinex.sh');
check($mode eq 'wrap' && $file eq 'run_bepinex.sh', 'parse reads mode and file');
($mode, $file) = LaunchProfile::parse(undef);
check($mode eq 'normal' && $file eq '', 'no profile is the normal start');

check(LaunchProfile::check_file("$dir/game", 'normal', '') eq '', 'normal start needs no file');
check(LaunchProfile::check_file("$dir/game", 'wrap', 'run_bepinex.sh') eq '', 'a script in the game folder is accepted');
check(LaunchProfile::check_file("$dir/game", 'wrap', 'missing.sh') =~ /not found/, 'a missing script is refused');
check(LaunchProfile::check_file("$dir/game", 'wrap', '../outside/evil.sh') =~ /not allowed/, 'a path with .. is refused');
check(LaunchProfile::check_file("$dir/game", 'wrap', '/etc/passwd') =~ /not allowed/, 'an absolute path is refused');
check(LaunchProfile::check_file("$dir/game", 'wrap', 'link.sh') =~ /link/, 'a link to a file outside is refused');
check(LaunchProfile::check_file("$dir/game", 'wrap', 'linkdir/evil.sh') =~ /outside/, 'a file through a linked folder is refused');
check(LaunchProfile::check_file("$dir/game", 'shell', 'run_bepinex.sh') =~ /unknown launch mode/, 'an unknown mode is refused');
check(LaunchProfile::check_file("$dir/game", 'wrap', 'run;rm.sh') =~ /not allowed/, 'shell characters in the name are refused');

my $locked = '-port +port -ip';
check(LaunchProfile::repeated_locked('-logfile out.txt -port 2000', $locked) eq '', 'one port is fine');
check(LaunchProfile::repeated_locked('-port 2000 -batchmode -port 2100', $locked) eq '-port', 'a second -port is found');
check(LaunchProfile::repeated_locked('-port=2000 -PORT=2100', $locked) eq '-port', 'a second -port= is found, any case');
check(LaunchProfile::repeated_locked('-portal 1 -port 2000', $locked) eq '', 'a longer word is not the parameter');

my ($launch, $lk) = LaunchProfile::remember("$dir/game", undef, undef);
check($launch eq '' && $lk eq '', 'nothing saved yet');
LaunchProfile::remember("$dir/game", 'wrap|run_bepinex.sh', '-port');
($launch, $lk) = LaunchProfile::remember("$dir/game", undef, undef);
check($launch eq 'wrap|run_bepinex.sh' && $lk eq '-port', 'a start without a profile uses the saved one');
symlink("$dir/outside/target.txt", "$dir/game/gse_launch.txt.tmp");
unlink "$dir/game/gse_launch.txt";
symlink("$dir/outside/target.txt", "$dir/game/gse_launch.txt");
LaunchProfile::remember("$dir/game", 'normal|', '');
check(!-e "$dir/outside/target.txt", 'saving never writes through a link');

exit($fail ? 1 : 0);
