package App::Netdisco::Transport::SSH::Session;

use strict;
use warnings;

# without its keywords: "error" is one, and also a method of Net::OpenSSH
use Dancer ();
use Errno qw/EINTR EAGAIN/;
use Net::OpenSSH::Constants 'OSSH_SLAVE_TIMEOUT';

use base 'Net::OpenSSH';

# the shortest that lines may be on average, in a reply as long as the limit
my $BYTES_PER_LINE = 32;

=head1 NAME

App::Netdisco::Transport::SSH::Session

=head1 DESCRIPTION

A L<Net::OpenSSH> connection on which C<capture> reads no more than
C<ssh_reply_limit> megabytes.

=head1 capture( \%options?, @command )

As in L<Net::OpenSSH>, but dies when the reply is over the limit, so that part of
a table is never taken for all of it. The limit also covers the memory for the
list of lines.

Platforms that use C<open2pty> and L<Expect> do not come through here, and a call
that asks for an encoding or for C<stdin_keep_open> is not limited.

=cut

sub capture {
  my $self = shift;
  my %options = (ref {} eq ref $_[0] ? %{ shift() } : ());

  my $limit = _reply_limit();
  return $self->SUPER::capture(\%options, @_)
    if not $limit or grep { m/encoding$|^stdin_keep_open$/ } keys %options;

  my $stdin_data = delete $options{stdin_data};
  my $timeout = delete $options{timeout} // $self->{_timeout};

  # as Net::OpenSSH does, so that it can wait for its own child
  local $SIG{CHLD};
  local $SIG{INT}  = 'IGNORE';
  local $SIG{QUIT} = 'IGNORE';
  local $SIG{PIPE} = 'IGNORE';

  my ($in, $out, undef, $pid) = $self->open_ex({ %options,
    stdout_pipe => 1, (defined $stdin_data ? (stdin_pipe => 1) : ()) }, @_)
    or return ();

  if ($in) {
    # commands to run, always shorter than what the pipe can hold
    syswrite $in, (ref [] eq ref $stdin_data ? join('', @$stdin_data) : $stdin_data);
    close $in;
  }

  my ($reply, $problem) = _read_reply($out, $limit, $timeout);
  close $out;
  kill TERM => $pid if $problem eq 'limit';
  $self->_set_error(OSSH_SLAVE_TIMEOUT, 'ssh slave failed', 'timed out')
    if $problem eq 'timeout';
  $self->_waitpid($pid, $timeout);

  die sprintf "the reply to an SSH command is over %s MB, so none of it is used (ssh_reply_limit)\n",
    Dancer::setting('ssh_reply_limit') if $problem eq 'limit';

  return $reply unless wantarray;
  my $end_of_line = quotemeta $/;
  return split m/(?<=$end_of_line)/, $reply;
}

# in bytes, or 0 for no limit
sub _reply_limit {
  my $limit = Dancer::setting('ssh_reply_limit');
  return 0 unless defined $limit and $limit =~ m/^[0-9]+$/;
  return $limit * 1024 * 1024;
}

# returns what was read, and which of limit or timeout ended it early, if any
sub _read_reply {
  my ($handle, $limit, $timeout) = @_;
  my $reply = '';
  my $lines = 0;

  while (1) {
    my $waiting = '';
    vec($waiting, fileno($handle), 1) = 1;
    my $ready = select($waiting, undef, undef, $timeout);
    next if $ready < 0 and ($! == EINTR or $! == EAGAIN);
    return ($reply, 'timeout') if $ready <= 0;

    my $before = length $reply;
    my $read = sysread $handle, $reply, 65536, $before;
    next if not defined $read and ($! == EINTR or $! == EAGAIN);
    return ($reply, '') unless $read;
    $lines += (substr($reply, $before) =~ tr/\n//);
    return ('', 'limit') if length $reply > $limit or $lines > $limit / $BYTES_PER_LINE;
  }
}

1;
