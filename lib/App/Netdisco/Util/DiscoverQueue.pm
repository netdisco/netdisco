package App::Netdisco::Util::DiscoverQueue;

use Dancer qw/:syntax :script/;
use App::Netdisco::JobQueue qw/jq_insert jq_waiting/;
use NetAddr::IP::Lite ':lower';

use base 'Exporter';
our @EXPORT_OK = 'queue_neighbor';

=head1 NAME

App::Netdisco::Util::DiscoverQueue

=head1 DESCRIPTION

Queues discover jobs for the neighbors of a device. All of the workers which read
neighbors share one limit, C<neighbor_queue_limit>, for each device in each run.

=head1 queue_neighbor( $device, $ip, \%job? )

Queues a discover job for C<$ip>, with any other columns in C<\%job>. Returns
true if it was queued.

An address with a discover job waiting is not queued again, and does not count, so
that later runs get to the neighbors left out of this one.

=cut

sub queue_neighbor {
  my ($device, $ip, $job) = @_;
  my $limit = setting('neighbor_queue_limit');
  my $state = (vars->{'neighbor_queue'}->{ $device->ip }
    ||= { count => 0, waiting => { map {(_plain($_) => 1)} jq_waiting('discover') } });

  if ($state->{waiting}->{ _plain($ip) }) {
      debug sprintf ' [%s] queue - skip: %s is already waiting for discovery', $device->ip, $ip;
      return 0;
  }

  if ($limit and $state->{count} >= $limit) {
      warning sprintf ' [%s] queue - over %s new neighbors, the rest are left for the next discover'
        .' (neighbor_queue_limit)', $device->ip, $limit unless $state->{warned}++;
      return 0;
  }

  jq_insert({ %{ $job || {} }, device => $ip, action => 'discover' });
  $state->{waiting}->{ _plain($ip) } = 1;
  $state->{count}++;
  return 1;
}

# one spelling for an address, as IPv6 has several
sub _plain {
  my $ip = shift;
  my $address = NetAddr::IP::Lite->new("$ip");
  return $address ? $address->addr : "$ip";
}

true;
