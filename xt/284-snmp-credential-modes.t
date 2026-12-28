#!/usr/bin/env perl

# A device_auth entry with "read: false" is not used for polling, and one with
# "write: false" is not used for changes. An entry with neither is used for both.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::Util::DeviceAuth 'fixup_device_auth';
use App::Netdisco::Util::SNMP 'get_communities';
use Dancer qw/setting/;

{ package FakeDevice;
  sub new { return bless {}, shift }
  sub ip { '192.0.2.1' } sub dns { 'sw1' } sub snmp_comm { undef }
  sub in_storage { 0 } sub community { undef }
}

sub offered {
  my $mode = shift;
  return [ map { $_->{community} } get_communities(FakeDevice->new, $mode) ];
}

setting('get_credentials' => undef);
setting('device_auth' => [
  { tag => 'ro',   community => 'ro',   read => 1, write => 0 },
  { tag => 'rw',   community => 'rw',   read => 0, write => 1 },
  { tag => 'both', community => 'both' },
]);

is_deeply offered('read'),  [qw/ro both/], 'getCommunities__read__leaves_out_write_only_entries';
is_deeply offered('write'), [qw/rw both/], 'getCommunities__write__leaves_out_read_only_entries';
is_deeply offered(undef),   [qw/ro both/], 'getCommunities__no_mode__is_read';

# the tag is shown in the device search and in logs
setting('device_auth' => [ { community => 'first' }, { tag => 't', community => 'x' }, { community => 'second' } ]);
is_deeply [ map { [@$_{qw/tag community/}] } fixup_device_auth() ],
  [ ['community_1', 'first'], ['t', 'x'], ['community_2', 'second'] ],
  'fixupDeviceAuth__entries_with_only_a_community__get_a_neutral_tag';

# YAML reads no and off as text, which would count as true
foreach my $word (qw/no off No OFF false/) {
  setting('device_auth' => [ { tag => 'ro', community => 'r', write => $word }, { tag => 'rw', community => 'w', read => $word, write => 1 } ]);
  setting('device_auth' => [ fixup_device_auth() ]);
  is_deeply offered('write'), ['w'], "getCommunities__write_${word}__is_not_offered_for_writing";
  is_deeply offered('read'),  ['r'], "getCommunities__read_${word}__is_not_offered_for_reading";
}

{
  no warnings qw/once redefine/;
  my @warned;
  local *App::Netdisco::Util::DeviceAuth::warning = sub { push @warned, $_[0] };
  setting('device_auth' => [ { tag => 'ro', community => 'r', write => 'no' }, { tag => 'rw', community => 'w', read => 1, write => 0 } ]);
  setting('device_auth' => [ fixup_device_auth() ]);
  is scalar @warned, 1, 'fixupDeviceAuth__mode_is_a_false_word__warns_once';
  like $warned[0], qr/device_auth.*"ro".*write.*true or false/, 'fixupDeviceAuth__mode_is_a_false_word__names_the_entry_and_mode';
}

done_testing;
