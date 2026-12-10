package LaunchProfile;
# Launch profiles from the panel (gse-panel includes/launch_profiles.php). The panel sends the
# profile as "mode|file" and the parameters only GSE may set, space separated. The agent checks the
# file again here before it starts a game. The Linux and Windows agents carry the same file.
#   normal       the game executable with the command line
#   wrap         the profile's script, then the executable and the command line (run_bepinex.sh)
#   environment  the normal start after loading the profile's file of environment lines
#   replace      another executable in the game folder, with the same command line
use strict;
use warnings;
use Cwd ();
use Fcntl qw(O_WRONLY O_CREAT O_EXCL O_NOFOLLOW);

our @MODES = qw(normal wrap environment replace);

# Splits "mode|file". An empty value is the normal start.
sub parse
{
	my ($value) = @_;
	$value = '' unless defined $value;
	my ($mode, $file) = split /\|/, $value, 2;
	$mode = 'normal' if !defined $mode || $mode eq '';
	$file = '' unless defined $file;
	return ($mode, $file);
}

# '' when the profile can be used, else the reason. $dir is the folder the game runs in.
sub check_file
{
	my ($dir, $mode, $file) = @_;
	return "unknown launch mode '$mode'" unless grep { $_ eq $mode } @MODES;
	return '' if $mode eq 'normal' && $file eq '';
	return "launch mode $mode needs a file" if $file eq '';
	# Letters, digits, dot, dash, underscore and slashes; a dot only between names, so never "..".
	return "launch file name not allowed: $file"
		unless $file =~ m{\A[A-Za-z0-9_\-]+(?:\.[A-Za-z0-9_\-]+)*(?:/[A-Za-z0-9_\-]+(?:\.[A-Za-z0-9_\-]+)*)*\z};
	my $path = "$dir/$file";
	return "launch file not found: $file" unless -e $path;
	return "launch file is a link: $file" if -l $path;
	return "launch file is not a regular file: $file" unless -f $path;
	# A linked folder on the way could still lead outside: compare the real paths.
	my $real = Cwd::abs_path($path);
	my $real_dir = Cwd::abs_path($dir);
	return "launch file is outside the game folder: $file"
		unless defined $real && defined $real_dir && index($real, "$real_dir/") == 0;
	return '';
}

# The first locked parameter the command sets more than once, or ''. A word counts when it is the
# parameter itself or the parameter followed by "=".
sub repeated_locked
{
	my ($command, $locked) = @_;
	my @words = split /\s+/, lc(defined $command ? $command : '');
	foreach my $name (split /\s+/, lc(defined $locked ? $locked : ''))
	{
		next if $name eq '';
		my $count = 0;
		foreach my $word (@words)
		{
			$word =~ s/\A["']+|["']+\z//g;
			$count++ if $word eq $name || index($word, "$name=") == 0;
		}
		return $name if $count > 1;
	}
	return '';
}

# The launch settings of the last start, kept in the server folder for starts that do not send them
# (scheduled starts, the start after an automatic update). With $launch defined they are saved,
# otherwise the saved ones are read. Returns ($launch, $locked).
sub remember
{
	my ($home_path, $launch, $locked) = @_;
	my $file = "$home_path/gse_launch.txt";
	if (defined $launch)
	{
		$locked = '' unless defined $locked;
		# The folder is writable by the game user, so never write through a link planted there.
		unlink $file if (-l $file || -e $file);
		if (sysopen(my $fh, $file, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0664))
		{
			print $fh "$launch\n$locked\n";
			close($fh);
		}
		return ($launch, $locked);
	}
	return ('', '') if -l $file;
	open(my $fh, '<', $file) or return ('', '');
	my @lines = <$fh>;
	close($fh);
	chomp @lines;
	return (defined $lines[0] ? $lines[0] : '', defined $lines[1] ? $lines[1] : '');
}

1;
