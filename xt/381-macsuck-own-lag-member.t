#!/usr/bin/env perl

use strict;
use warnings;

# On some switches (Extreme EXOS, and those that SNMP::Info reads with its
# RapidCity class) a LAG is known by one of its physical ports, which is then
# a member of its own LAG: its slave_of is the port itself. The first MAC
# address on such a port marked it as an uplink, and every later one was then
# skipped as seen on an uplink, so a server with several MAC addresses on a
# LAG had only one of them stored.
#
# Only the database edges are faked: the device port rows and the lookup of
# which MACs belong to devices.

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use App::Netdisco;
use Dancer ':tests';
use App::Netdisco::Worker::Plugin::Macsuck::Nodes;

set logger => 'null';
set macsuck_bleed => 0;

my $NODES = 'App::Netdisco::Worker::Plugin::Macsuck::Nodes';
my $port_macs;

package FakePort;
sub new { my ($class, %col) = @_; return bless {%col}, $class }
sub port   { $_[0]{port} }
sub update { my ($self, $set) = @_; $self->{$_} = ${ $set->{$_} } for keys %$set; return $self }
for my $col (qw/is_uplink neighbor remote_ip remote_id remote_type slave_of is_master/) {
  no strict 'refs';
  *{"FakePort::$col"} = sub { $_[0]{$col} };
}

package FakeDevice;
sub new { return bless {}, $_[0] }
sub ip  { '192.0.2.10' }

package main;

{
  no warnings 'redefine';
  no strict 'refs';
  *{"${NODES}::get_port_macs"} = sub { $port_macs };
}

my @macs = map { sprintf '00:11:22:33:44:%02x', $_ } 1 .. 4;

# runs macsuck's checks over the MACs seen on a port, and returns where they
# would be stored
sub stored {
  my ($seen_on, $ports) = @_;
  my $cache = { 10 => { $seen_on => { map {($_ => 1)} @macs } } };
  $NODES->can('sanity_macs')->(FakeDevice->new, $cache, $ports);
  return { map {($_ => [ sort keys %{ $cache->{10}->{$_} } ])}
           grep { scalar keys %{ $cache->{10}->{$_} } } keys %{ $cache->{10} } };
}

subtest 'sanity_macs__lag_known_by_its_own_member__keeps_every_host' => sub {
  $port_macs = {};
  my $ports = { '1:5' => FakePort->new(port => '1:5', slave_of => '1:5', is_master => 1) };
  is_deeply stored('1:5', $ports), { '1:5' => \@macs }, 'every MAC address is stored';
  ok !$ports->{'1:5'}->is_uplink, 'and the port is not marked as an uplink';
  is_deeply stored('1:5', $ports), { '1:5' => \@macs }, 'also the next time';
};

subtest 'sanity_macs__lag_known_by_its_own_member_leads_to_a_device__is_an_uplink' => sub {
  $port_macs = { $macs[0] => '192.0.2.99' };
  my $ports = { '1:5' => FakePort->new(port => '1:5', slave_of => '1:5', is_master => 1) };
  is_deeply stored('1:5', $ports), { '1:5' => [ $macs[0] ] }, 'only the MAC address of the device is stored';
  ok $ports->{'1:5'}->is_uplink, 'and the port is marked as an uplink';
};

subtest 'vlans_seen__member_of_a_lag_called_0__is_also_listed_under_it' => sub {
  my $seen = $NODES->can('vlans_seen')->({ 10 => { '1' => { $macs[0] => 1 } } },
    { '1' => FakePort->new(port => '1', slave_of => '0') });
  is_deeply $seen, { map {($_ => { $macs[0] => { 10 => 1 } })} '0', '1' };
};

subtest 'sanity_macs__hosts_on_a_member_of_another_lag__move_to_its_master' => sub {
  $port_macs = {};
  foreach my $master ([ 'Po1', undef ], [ '1:5', '1:5' ]) {
    my ($name, $slave_of) = @$master;
    my $ports = {
      '1:6' => FakePort->new(port => '1:6', slave_of => $name),
      $name => FakePort->new(port => $name, slave_of => $slave_of, is_master => 1),
    };
    is_deeply stored('1:6', $ports), { $name => \@macs }, "every MAC address is stored on $name";
  }
};

done_testing;
