#!/usr/bin/env perl

# reverse_sysname takes a new address for a device from DNS. The new address is the
# one that is tested, with the access lists and device_auth entries that suit it.

use strict;
use warnings;
no warnings 'once';

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Transport::SNMP ();
use App::Netdisco::Worker::Plugin::Discover::CanonicalIP;
use Dancer qw/:moose :script !pass/;

my $known = App::Netdisco::DB->resultset('Device')->new_result({ ip => '10.0.0.1', vendor => 'cisco', snmp_comm => 'old' });
sub permitted { App::Netdisco::Worker::Plugin::Discover::CanonicalIP::_is_permitted('192.0.2.9', $known) ? 1 : 0 }
foreach my $case (['no_lists',                [], [], 1],
                  ['in_discover_no',          ['192.0.2.0/24'], [], 0],
                  ['old_address_in_no',       ['10.0.0.0/8'], [], 1],
                  ['not_in_discover_only',    [], ['198.51.100.0/24'], 0],
                  ['only_old_in_only',        [], ['10.0.0.0/8'], 0],
                  ['negated_property',        [], ['op:and', '192.0.2.0/24', '!vendor:juniper'], 1],
                  ['property_in_no',          ['vendor:cisco'], [], 0]) {
  my ($what, $no, $only, $want) = @$case;
  config->{discover_no} = $no; config->{discover_only} = $only;
  is permitted(), $want, "isPermitted__${what}";
}

my $all = [
  { tag => 'any',     only => ['group:__ANY__'], no => [] },
  { tag => 'old',     only => ['10.0.0.0/8'] },
  { tag => 'new',     only => ['192.0.2.0/24'] },
  { tag => 'not_new', only => ['group:__ANY__'], no => ['192.0.2.9'] },
  { tag => 'cisco',   only => ['vendor:cisco'] },
  { tag => 'juniper', only => ['vendor:juniper'] },
  { tag => 'no_juniper', no => ['vendor:juniper'] },
  { tag => 'all_but_cisco', no => ['!vendor:cisco'] },
];
config->{device_auth} = $all;
my (@offered, $tested);
{
  no warnings 'redefine';
  local *App::Netdisco::Transport::SNMP::_snmp_connect_generic
    = sub { $tested = $_[1]; @offered = map { $_->{tag} } @{ setting('device_auth') }; return 'connected' };
  is(App::Netdisco::Transport::SNMP->test_connection('192.0.2.9', $known), 'connected',
    'testConnection__permitted__connects');
}
is_deeply \@offered, [qw/any new cisco no_juniper all_but_cisco/], 'testConnection__offers_only_what_suits_the_new_address';
is_deeply setting('device_auth'), $all, 'testConnection__leaves_device_auth_as_it_was';

is $tested->ip, '192.0.2.9', 'testConnection__tests_the_new_address';
is $tested->vendor, 'cisco', 'testConnection__rules_can_read_the_known_properties';
is $tested->snmp_comm, undef, 'testConnection__does_not_offer_the_community_in_use';

{
  no warnings 'redefine';
  local *App::Netdisco::Transport::SNMP::_snmp_connect_generic
    = sub { $tested = $_[1]; @offered = map { $_->{tag} } @{ setting('device_auth') }; return 'connected' };
  App::Netdisco::Transport::SNMP->test_connection('10.0.0.1', $known, [{ tag => 'given' }, { tag => 'not', only => ['192.0.2.1'] }]);
}
is_deeply \@offered, ['given'], 'testConnection__given_device_auth__offers_what_suits_from_that';
is $tested->snmp_comm, 'old', 'testConnection__its_own_address__keeps_the_community_in_use';

done_testing;
