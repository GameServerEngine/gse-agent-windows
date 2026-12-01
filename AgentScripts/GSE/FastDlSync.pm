package GSE::FastDlSync;

# Builds the FastDL folder of one game home and sends it to the file server. This file is the same in the
# Windows and the Linux agent.
#
# The rules follow LinuxGSM's fastdl command (https://docs.linuxgsm.com/commands/fastdl.md):
#   1. Walk the game folder and keep only the client files (maps, models, sounds, ...).
#   2. Copy them to a staging folder that belongs to the agent, outside the customer's home.
#      Source and GMod files are compressed to .bz2 (unless the file is over 150 MB), GoldSrc files are not.
#   3. Remove staged files whose source file is gone.
#   4. Optionally push the staging folder with rsync over ssh.
#
# Symlinks are never followed, so a customer cannot make the agent read a file outside the game home.
# The functions fastdl_map_path, fastdl_wanted and fastdl_glob_to_regex are pure: they only look at a name.

use strict;
use warnings;
use Exporter 'import';
use Fcntl qw(O_RDONLY);
use File::Find ();
use File::Path qw(make_path remove_tree);
use IO::Compress::Bzip2 qw(bzip2 $Bzip2Error);
use JSON::PP ();

our @EXPORT_OK = qw(fastdl_map_path fastdl_wanted fastdl_glob_to_regex fastdl_staging_name
	fastdl_safe_target fastdl_sync MAX_COMPRESS_BYTES);

use constant MAX_COMPRESS_BYTES => 150 * 1024 * 1024;
use constant PUSH_TIMEOUT_SECONDS => 1800;

# File types a game client can download.
my %CLIENT_EXTENSION = map { $_ => 1 }
	qw(bsp nav ain mdl vtx vvd phy vmt vtf png jpg wav mp3 ogg pcf res txt ttf otf wad spr tga bmp lua);

# Folders that hold client files, per game type.
my %CLIENT_FOLDERS = (
	source  => [qw(maps materials models particles sound resource)],
	gmod    => [qw(maps materials models particles sound resource lua)],
	goldsrc => [qw(maps models sound sprites gfx overviews)],
);

# Returns the name a file gets in the staging folder, or undef when it must not be served.
# $relative is the path inside the game folder (inside garrysmod/ for GMod), with "/" between parts.
sub fastdl_map_path {
	my ($game_type, $relative) = @_;
	my $folders = $CLIENT_FOLDERS{$game_type || ''};
	return undef unless $folders && defined $relative;
	my @parts = split m{/+}, $relative;
	return undef if grep { $_ eq '..' || $_ eq '.' } @parts;

	# custom/<name>/ (Source) and addons/<name>/ (GMod) hold a folder tree of their own: drop that prefix.
	my $wrapper = $game_type eq 'gmod' ? 'addons' : 'custom';
	splice(@parts, 0, 2) if @parts > 2 && $parts[0] eq $wrapper && $game_type ne 'goldsrc';

	return undef unless @parts;
	return undef unless fastdl_wanted($game_type, join('/', @parts));
	return join('/', @parts);
}

# True when the (already stripped) path is a client file for this game type.
sub fastdl_wanted {
	my ($game_type, $path) = @_;
	my $folders = $CLIENT_FOLDERS{$game_type || ''};
	return 0 unless $folders && defined $path;
	return 0 if $path =~ m{^maps/workshop(?:/|\z)};
	return 0 unless $path =~ /\.([A-Za-z0-9]+)\z/ && $CLIENT_EXTENSION{lc $1};

	my @parts = split m{/}, $path;
	# GoldSrc also serves the .wad files that lie directly in the game folder.
	return 1 if $game_type eq 'goldsrc' && @parts == 1 && lc($parts[0]) =~ /\.wad\z/;
	return 0 if @parts < 2;
	return scalar grep { $_ eq $parts[0] } @$folders;
}

# Staging name of a mapped path: GoldSrc stays as it is, the others get ".bz2" unless the file is too big.
sub fastdl_staging_name {
	my ($game_type, $mapped, $size) = @_;
	return $mapped if $game_type eq 'goldsrc' || $size > MAX_COMPRESS_BYTES;
	return "$mapped.bz2";
}

# Turns the owner's exclude globs ("*.vtf maps/test*") into regular expressions. Other characters are dropped.
sub fastdl_glob_to_regex {
	my ($excludes) = @_;
	my @regexes;
	for my $glob (split ' ', defined $excludes ? $excludes : '') {
		$glob =~ s{[^A-Za-z0-9._*?/-]}{}g;
		next if $glob eq '';
		my $regex = join '', map { $_ eq '*' ? '.*' : $_ eq '?' ? '.' : quotemeta($_) } split //, $glob;
		push @regexes, qr/\A$regex\z/;
	}
	return @regexes;
}

# Accepts "user@host:/path/" and nothing else, so the value can never be read as an rsync or ssh option.
sub fastdl_safe_target {
	my ($target) = @_;
	return defined $target && $target =~ m{\A[A-Za-z0-9_][A-Za-z0-9._-]*\@[A-Za-z0-9][A-Za-z0-9.-]*:/[A-Za-z0-9._/~-]*\z};
}

# The folders to walk: [ folder, game_type_prefix ]. GMod has one folder, Source and GoldSrc one per mod.
sub game_folders {
	my ($game_type, $home) = @_;
	return ("$home/garrysmod") if $game_type eq 'gmod';
	my $marker = $game_type eq 'goldsrc' ? 'liblist.gam' : 'gameinfo.txt';
	my @mods = grep { -f "$_/$marker" && !-l $_ } glob_dirs($home);
	return @mods ? @mods : ($home);
}

sub glob_dirs {
	my ($home) = @_;
	opendir(my $dh, $home) or return ();
	my @dirs = map { "$home/$_" } grep { !/^\./ && -d "$home/$_" && !-l "$home/$_" } readdir($dh);
	closedir($dh);
	return @dirs;
}

# Lists the files to serve as { source => full path, staging => name, size => bytes, mtime => seconds }.
sub collect_files {
	my ($game_type, $home, @excludes) = @_;
	my %by_name;
	for my $folder (game_folders($game_type, $home)) {
		next unless -d $folder && !-l $folder;
		File::Find::find({ no_chdir => 1, wanted => sub {
			my $full = $File::Find::name;
			return if -l $full || !-f $full;
			(my $relative = substr($full, length($folder) + 1)) =~ s{\\}{/}g;
			my $mapped = fastdl_map_path($game_type, $relative);
			return unless defined $mapped;
			return if grep { $mapped =~ $_ } @excludes;
			my ($size, $mtime) = (stat($full))[7, 9];
			$by_name{$mapped} = { source => $full, mapped => $mapped, size => $size, mtime => $mtime };
		} }, $folder);
	}
	return values %by_name;
}

# Opens a file for reading but refuses a symlink that was put in place after the scan.
sub open_no_follow {
	my ($path) = @_;
	my $no_follow = eval { Fcntl::O_NOFOLLOW() } || 0;
	sysopen(my $fh, $path, O_RDONLY | $no_follow) or return undef;
	binmode($fh);
	return $fh;
}

# Writes one staged file. Returns true on success.
sub stage_file {
	my ($file, $staged, $compress) = @_;
	my $in = open_no_follow($file->{source}) or return 0;
	my $partial = "$staged.part";
	make_path(substr($staged, 0, rindex($staged, '/')));
	if ($compress) {
		bzip2($in => $partial) or return 0;
	} else {
		open(my $out, '>', $partial) or return 0;
		binmode($out);
		local $/ = \65536;
		while (my $chunk = <$in>) { print $out $chunk or return 0; }
		close($out) or return 0;
	}
	close($in);
	utime($file->{mtime}, $file->{mtime}, $partial);
	return rename($partial, $staged);
}

sub read_index {
	my ($path) = @_;
	open(my $fh, '<', $path) or return {};
	local $/;
	my $index = eval { JSON::PP::decode_json(<$fh> // '{}') };
	return ref $index eq 'HASH' ? $index : {};
}

sub write_index {
	my ($path, $index) = @_;
	open(my $fh, '>', $path) or return;
	print $fh JSON::PP::encode_json($index);
	close($fh);
}

# Removes staged files that are no longer wanted, and the folders that became empty. Returns how many files.
sub prune_staging {
	my ($stage, $index, $wanted) = @_;
	my $pruned = 0;
	for my $name (keys %$index) {
		next if $wanted->{$name};
		unlink "$stage/$name" and $pruned++;
		delete $index->{$name};
	}
	File::Find::finddepth({ no_chdir => 1, wanted => sub {
		rmdir $File::Find::name if -d $File::Find::name && !-l $File::Find::name && $File::Find::name ne $stage;
	} }, $stage);
	return $pruned;
}

# Sends the staging folder to the file server. Returns an empty string on success, else the error text.
# The ssh key is the agent's own file; it never comes from the request.
sub push_staging {
	my ($stage, $target, $key_file) = @_;
	return "No ssh key at $key_file. Put the file server's key there first." unless -f $key_file;
	return "Target is not user\@host:/path/" unless fastdl_safe_target($target);

	my $ssh = "ssh -i $key_file -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20";
	my @command = ('rsync', '-rlt', '--delete', '--timeout=120', '-e', $ssh, "$stage/", $target);
	my $pid = fork();
	return "Cannot start rsync: $!" unless defined $pid;
	exec(@command) or exit 127 if $pid == 0;

	my $timed_out = 0;
	local $SIG{ALRM} = sub { $timed_out = 1; kill 'KILL', $pid; };
	alarm(PUSH_TIMEOUT_SECONDS);
	waitpid($pid, 0);
	alarm(0);
	return "rsync took longer than " . PUSH_TIMEOUT_SECONDS . " seconds and was stopped" if $timed_out;
	return $? == 0 ? '' : "rsync failed with exit code " . ($? >> 8);
}

# The whole job. Arguments (named): game_type, home (game folder from the agent's records), stage (staging
# folder), index_file, excludes (text), target ("" for none), key_file.
sub fastdl_sync {
	my (%args) = @_;
	my %result = (files => 0, bytes => 0, compressed => 0, pruned => 0, pushed => 0, message => '');
	return { %result, message => 'Unknown game type' } unless $CLIENT_FOLDERS{$args{game_type} || ''};
	return { %result, message => 'Game folder not found' } unless -d $args{home};

	my $stage = $args{stage};
	make_path($stage);
	my $index = read_index($args{index_file});
	my %wanted;

	for my $file (collect_files($args{game_type}, $args{home}, fastdl_glob_to_regex($args{excludes}))) {
		my $name = fastdl_staging_name($args{game_type}, $file->{mapped}, $file->{size});
		my $compress = $name =~ /\.bz2\z/ ? 1 : 0;
		$wanted{$name} = 1;
		my $known = $index->{$name};
		my $unchanged = $known && $known->{size} == $file->{size} && $known->{mtime} == $file->{mtime}
			&& -f "$stage/$name";
		if (!$unchanged) {
			next unless stage_file($file, "$stage/$name", $compress);
			$index->{$name} = { size => $file->{size}, mtime => $file->{mtime} };
		}
		$result{files}++;
		$result{bytes} += -s "$stage/$name";
		$result{compressed}++ if $compress;
	}

	$result{pruned} = prune_staging($stage, $index, \%wanted);
	write_index($args{index_file}, $index);

	$result{message} = "Staged $result{files} files";
	if ($args{target} ne '') {
		my $error = push_staging($stage, $args{target}, $args{key_file});
		$result{pushed} = $error eq '' ? 1 : 0;
		$result{message} = $error eq '' ? "$result{message} and pushed them" : $error;
	}
	return \%result;
}

1;
