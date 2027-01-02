#!/usr/bin/env perl

# Routing peers obey the switches for neighbor discovery, whichever worker collected
# them.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use Dancer qw/:script !pass/;
use App::Netdisco::Worker::Plugin::Discover::NextHopNeighbors;

config->{logger} = 'null';

{
  package FakeDevice;
  use overload '""' => sub { $_[0]{ip} }, fallback => 1;
  sub new { my ($class, %args) = @_; return bless {%args}, $class }
  sub ip { return $_[0]{ip} }
  sub in_storage { return $_[0]{in_storage} }

  package FakeJob;
  sub new { my ($class, $device) = @_; return bless { device => $device }, $class }
  sub device { return $_[0]{device} }
  sub is_cancelled { return 0 }
  sub is_offline { return 0 }
  sub only_namespace { return }
}

my @queued;
{
  no warnings 'redefine';
  my $worker = 'App::Netdisco::Worker::Plugin::Discover::NextHopNeighbors';
  no strict 'refs';
  *{"${worker}::get_device"} = sub { FakeDevice->new(ip => $_[0]->addr) };
  *{"${worker}::is_discoverable"} = sub { 1 };
  *{"${worker}::queue_neighbor"} = sub { push @queued, $_[1]; return 1 };
}

my ($store) = map {@$_} values %{ vars->{workers}->{discover}->{store}->{nexthopneighbors} };
my $router = FakeDevice->new(ip => '192.0.2.1', in_storage => 1);

sub queued_with {
  my %settings = @_;
  local @{ config() }{ keys %settings } = values %settings;
  @queued = ();
  var(queued => {});
  var(next_hops => ['198.51.100.1', '0.0.0.0', '198.51.100.2']);
  my $status = $store->(FakeJob->new($router));
  return ([@queued], $status->log);
}

my ($peers) = queued_with();
is_deeply $peers, ['198.51.100.1', '198.51.100.2'],
  'next_hops_store__as_shipped__queues_the_valid_peers';

my %off = (
  discover_neighbors        => 0,
  discover_routed_neighbors => 0,
  queue_neighbors           => 0,
  skip_neighbors            => ['192.0.2.0/24'],
);
foreach my $name (sort keys %off) {
  my ($none, $log) = queued_with($name => $off{$name});
  is_deeply $none, [], "next_hops_store__${name}_says_no__queues_nothing";
  like $log, qr/disabled on this device/, "next_hops_store__${name}_says_no__says_why";
}

($peers) = queued_with(skip_neighbors => ['203.0.113.0/24']);
is scalar @$peers, 2, 'next_hops_store__skip_neighbors_names_another_device__queues_the_peers';

done_testing;
