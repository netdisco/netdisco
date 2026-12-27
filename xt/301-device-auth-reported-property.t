#!/usr/bin/env perl

# The backend warns about a device_auth entry that is limited only by properties
# which a device reports. The entry keeps working.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Util::DeviceAuth 'device_auth_warnings';
use Dancer qw/:script !pass/;

config->{logger} = 'null';
my %shipped_groups = %{ setting('host_groups') };
config->{host_groups} = { %shipped_groups,
  core      => ['name:core-.*'],
  nested    => ['group:core'],
  loop      => ['group:loop', 'vendor:x'],
  servers   => ['192.0.2.0/24', '2001:db8::/32'],
  core_here => ['op:and', 'group:servers', 'name:core-.*'],
  by_string => 'model:9300',
};
config->{my_devices} = ['os:ios'];

sub warned {
  my %stanza = @_;
  config->{device_auth} = [{ tag => 'x', community => 's3cret', %stanza }];
  return device_auth_warnings();
}

my @reported = (
  ['one_rule_as_text',      'vendor',       only => 'vendor:cisco'],
  ['one_rule_in_list',      'name',         only => ['name:core-.*']],
  ['negated',               'vendor',       only => ['!vendor:cisco']],
  ['in_no',                 'model',        no => ['model:9300']],
  ['in_no_with_address',    'model',        no => ['model:9300'], only => ['192.0.2.0/24']],
  ['beside_address',        'os',           only => ['192.0.2.0/24', 'os:ios']],
  ['two_properties',        'model, vendor', only => ['op:and', 'vendor:cisco', 'model:9300']],
  ['in_group',              'name',         only => ['group:core']],
  ['in_nested_group',       'name',         only => ['group:nested']],
  ['in_group_of_text',      'model',        only => ['group:by_string']],
  ['in_group_in_a_loop',    'vendor',       only => ['group:loop']],
  ['in_named_setting',      'os',           only => 'my_devices'],
  ['and_any_address',       'os',           only => ['op:and', 'os:ios', '0.0.0.0/0']],
  ['and_group_of_any',      'os',           only => ['op:and', 'os:ios', 'group:__ANY__']],
  ['and_negated_address',   'os',           only => ['op:and', 'os:ios', '!192.0.2.1']],
);
foreach my $case (@reported) {
  my ($name, $properties, %stanza) = @$case;
  my @messages = warned(%stanza);
  is scalar @messages, 1, "device_auth_warnings__${name}__warns";
  like $messages[0] || '', qr/tag "x".*\(\Q$properties\E\)/,
    "device_auth_warnings__${name}__names_the_entry_and_property";
}

my @quiet = (
  ['no_limits'],
  ['any',                 only => ['group:__ANY__'], no => []],
  ['address',             only => ['192.0.2.1']],
  ['ipv6_address',        only => ['fe80::1', '2001:db8::/32']],
  ['dns_name',            only => ['dns:core-.*', qr/core/]],
  ['tag',                 only => ['tag:core']],
  ['custom_field',        only => ['cf:name:core']],
  ['shipped_groups',      only => [map { "group:$_" } keys %shipped_groups]],
  ['and_address',         only => ['op:and', 'vendor:cisco', '192.0.2.0/24']],
  ['and_range',           only => ['op:and', 'vendor:cisco', '192.0.2.1-9']],
  ['and_address_group',   only => ['op:and', 'vendor:cisco', 'group:servers']],
  ['group_with_address',  only => ['group:core_here', '198.51.100.1']],
  ['unknown_group',       only => ['group:nowhere']],
);
foreach my $case (@quiet) {
  my ($name, %stanza) = @$case;
  is_deeply [warned(%stanza)], [], "device_auth_warnings__${name}__is_silent";
}

config->{device_auth} = [
  { community => 's3cret', only => ['192.0.2.1'] },
  { community => 's3cret', only => ['vendor:cisco'] },
];
like((device_auth_warnings())[0], qr/^device_auth entry number 2 is/,
  'device_auth_warnings__entry_without_tag__gives_its_number');
unlike join(' ', device_auth_warnings()), qr/s3cret/,
  'device_auth_warnings__any__never_shows_the_credential';

config->{device_auth} = undef;
is_deeply [device_auth_warnings()], [], 'device_auth_warnings__no_entries__is_silent';

# a new column has to be put in one of the two lists
my %not_reported = map {($_ => 1)} qw/ip creation dns log snmp_comm last_discover
  last_macsuck last_arpnip is_pseudo custom_fields tags/;
foreach my $column (App::Netdisco::DB->source('Device')->columns) {
  is scalar(my @found = warned(only => ["$column:x"])), ($not_reported{$column} ? 0 : 1),
    "device_auth_warnings__${column}__is_known_as_"
      . ($not_reported{$column} ? 'not_reported' : 'reported');
}

done_testing;
