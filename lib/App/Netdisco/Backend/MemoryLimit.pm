package App::Netdisco::Backend::MemoryLimit;

use Dancer qw/:syntax :script/;
use App::Netdisco::Configuration ();

use base 'Exporter';
our @EXPORT_OK = qw/memory_limit_kib limit_memory/;

=head1 NAME

App::Netdisco::Backend::MemoryLimit

=head1 DESCRIPTION

Limits the memory (address space) of each backend process to
C<workers.memory_limit> megabytes. The backend starts itself once more under
C<ulimit>, which every child process inherits.

=head1 memory_limit_kib( )

The configured limit in the unit C<ulimit> takes, or undef if there is none.

=cut

sub memory_limit_kib {
  my $limit = (setting('workers') || {})->{'memory_limit'};
  return undef unless defined $limit and $limit =~ m/^[0-9]+$/ and $limit > 0;
  return $limit * 1024;
}

# only the soft limit, so that a child process can lift it. one which is lower
# already was set by the administrator, and stays.
my $SHELL = <<'ENDSH';
kib="$1"; shift
now="$(ulimit -S -v 2>/dev/null)"
case "$now" in
  ''|*[!0-9]*) ;;
  *) [ "$now" -lt "$kib" ] && kib="$now" ;;
esac
if ulimit -S -v "$kib" 2>/dev/null
then NETDISCO_MEMORY_LIMIT="$kib"
else NETDISCO_MEMORY_LIMIT=failed
fi
export NETDISCO_MEMORY_LIMIT
exec "$@"
ENDSH

=head1 limit_memory( @command )

Replaces the running process with C<@command> under the limit. Returns when
there is nothing to do: no limit is configured, or it was applied before.

=cut

sub limit_memory {
  my @command = @_;

  if (my $applied = delete $ENV{'NETDISCO_MEMORY_LIMIT'}) {
      warning 'cannot limit the memory of backend processes on this system '
        .'(workers.memory_limit)' if $applied eq 'failed';
      return;
  }

  my $kib = memory_limit_kib() or return;

  # the second start reads its database settings as this one did
  my %at_start = App::Netdisco::Configuration::database_env_at_start();
  local %ENV = %ENV;
  defined $at_start{$_} ? ($ENV{$_} = $at_start{$_}) : delete $ENV{$_}
    for keys %at_start;

  { no warnings 'exec'; exec '/bin/sh', '-c', $SHELL, 'sh', $kib, @command; }
  warning "cannot limit the memory of backend processes: $!";
  return;
}

true;
