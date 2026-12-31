#!/usr/bin/env perl

# IP Inventory with "never" needs a subnet of limited size.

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

{ package FakeSchema;
  our @inventory;
  sub new { return bless {}, shift } sub resultset { $_[0] }
  sub search { $_[0] } sub order_by { $_[0] } sub hri { $_[0] } sub all { () }
  sub ip_inventory { push @inventory, $_[1]->cidr; return FakeSchema->new }
}
*App::Netdisco::Web::Plugin::Report::IpInventory::schema = sub { FakeSchema->new };

sub inventory {
  my (%params) = @_;
  @FakeSchema::inventory = ();
  my $res = dancer_response(GET => '/ajax/content/report/ipinventory', { params => \%params });
  return ($res->status, scalar @FakeSchema::inventory);
}
is_deeply [inventory(subnet => '10.0.0.0/8',  never => 'on')], [400, 0], 'ipInventory__never_on_a_large_subnet__is_refused';
is +(inventory(subnet => '10.1.0.0/16', never => 'on'))[1], 1, 'ipInventory__never_on_a_16__runs';
is +(inventory(subnet => '10.0.0.0/8'))[1], 1, 'ipInventory__large_subnet_without_never__runs';

done_testing;
