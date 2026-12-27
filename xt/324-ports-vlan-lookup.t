#!/usr/bin/env perl

# The Ports tab templates read a port's VLANs as vlans.<port name>, so what they
# are given is a plain hash keyed by port name, also when the VLAN membership
# column is not asked for.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVIRONMENT} = 'testing' }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Web;
use Dancer ':tests';
use Dancer::Test;

setting('no_auth' => 1);
config->{logger} = 'null';
no warnings qw/once redefine/; # Dancer turned them on again

# stands in for the schema, every result set and the one port row
{ package FakeRows;
  our $AUTOLOAD;
  sub new { return bless {}, shift }
  sub all { return wantarray ? (FakeRows->new) : [FakeRows->new] }
  sub port { return 'Gi1/0/1' }
  sub ip { return '192.0.2.1' }
  sub count { return 0 }
  sub type { return 'ethernetCsmacd' }
  sub tags { return [] }
  sub speed { return '' }
  sub DESTROY {}
  sub AUTOLOAD { return $_[0] }
}
*App::Netdisco::Web::Plugin::Device::Ports::schema = sub { FakeRows->new };

sub vlans_for {
  my (%params) = @_;
  Dancer::SharedData->request( Dancer::Request->new_for_request(
    GET => '/ajax/content/device/ports', { q => '192.0.2.1', port_state => 'up', f => '', %params }) );
  my $data = eval { App::Netdisco::Web::Plugin::Device::Ports::_port_rows({ skip_stitch => 1 }) };
  diag $@ if $@;
  return $data->{vlans};
}

is ref vlans_for(), 'HASH', 'portRows__vlan_membership_not_asked_for__gives_a_plain_hash';
is ref vlans_for(c_vmember => 'on'), 'HASH', 'portRows__vlan_membership_asked_for__gives_a_plain_hash';

done_testing;
