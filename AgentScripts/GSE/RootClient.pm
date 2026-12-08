package GSE::RootClient;
# The agent's side of gse-root on Windows: sends one job to the GSE-Root service (LocalSystem) and returns
# (code, text). Codes: 0 done, 1 the job failed, 2 refused, 3 too soon, -1 the service could not be reached.
# The jobs and their checks are in root-helper/gse-root.pl.
use strict;
use warnings;
use Socket;
use Exporter 'import';
our @EXPORT_OK = qw(gse_root);

use constant SOCKET_PATH => '/root-helper/run/gse-root.sock';

sub gse_root {
	my (@args) = @_;
	return (2, 'tabs and line breaks are not allowed in arguments') if grep { !defined $_ || /[\t\r\n]/ } @args;
	socket(my $s, PF_UNIX, SOCK_STREAM, 0) or return (-1, "socket: $!");
	connect($s, sockaddr_un(SOCKET_PATH)) or return (-1, "GSE-Root service not reachable: $!");
	my $old = select($s); $| = 1; select($old);
	print $s join("\t", @args), "\n";
	my $reply = <$s>;
	close $s;
	return (-1, 'no reply from the GSE-Root service') unless defined $reply;
	$reply =~ s/\r?\n\z//;
	my ($code, $text) = split /\t/, $reply, 2;
	return (defined $code && $code =~ /^\d+$/ ? $code + 0 : -1, $text // '');
}

1;
