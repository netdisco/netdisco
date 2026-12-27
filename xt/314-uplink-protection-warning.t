#!/usr/bin/env perl

# The backend warns when uplinks are to be left alone by port control but neighbor
# discovery, which finds them, is off.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null' }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Util::StartupWarnings 'uplink_protection_warning';
use Dancer qw/:script !pass/;
use File::Slurper 'read_text';

config->{logger} = 'null';

sub warning_with {
  my %settings = @_;
  local @{ config() }{ keys %settings } = values %settings;
  return uplink_protection_warning();
}

is warning_with(), undef, 'uplink_protection_warning__as_shipped__is_silent';

like warning_with(discover_neighbors => 0), qr/discover_neighbors.*portctl_no.*portctl_uplinks/s,
  'uplink_protection_warning__no_neighbors__names_the_settings';
like warning_with(skip_neighbors => ['192.0.2.0/24']), qr/skip_neighbors.*portctl_no/s,
  'uplink_protection_warning__some_devices_skipped__names_the_settings';

my @given = (
  ['skipped_as_text',          skip_neighbors => '192.0.2.0/24'],
  ['one_of_two_in_portctl_no', skip_neighbors => ['192.0.2.1', '192.0.2.2'], portctl_no => ['192.0.2.1']],
  ['portctl_no_needs_all',     skip_neighbors => ['192.0.2.1'], portctl_no => ['op:and', '192.0.2.1', 'vendor:x']],
  ['no_neighbors_and_portctl_no', discover_neighbors => 0, portctl_no => ['192.0.2.1']],
  ['both_need_all_but_differ', skip_neighbors => ['op:and', '192.0.2.1', 'vendor:y'], portctl_no => ['op:and', '192.0.2.1', 'vendor:x']],
  ['skipped_need_all_and_none_is_in_portctl_no', skip_neighbors => ['op:and', '192.0.2.1', 'vendor:y'], portctl_no => ['192.0.2.2']],
);
my @silent = (
  ['uplinks_may_be_changed',   discover_neighbors => 0, portctl_uplinks => 1],
  ['only_names_may_be_changed', discover_neighbors => 0, portctl_nameonly => 1],
  ['skipped_are_in_portctl_no', skip_neighbors => ['192.0.2.1', 'group:x'], portctl_no => ['group:x', '192.0.2.1', 'tag:y']],
  ['skipped_as_empty_text',    skip_neighbors => ''],
  ['same_list_that_needs_all', skip_neighbors => ['op:and', '192.0.2.1', 'vendor:x'], portctl_no => ['vendor:x', 'op:and', '192.0.2.1']],
  ['skipped_need_all_and_one_is_in_portctl_no', skip_neighbors => ['op:and', '192.0.2.1', 'vendor:x'], portctl_no => ['192.0.2.1']],
);
ok defined warning_with(@$_[1 .. $#$_]), "uplink_protection_warning__$_->[0]__is_given" for @given;
is warning_with(@$_[1 .. $#$_]), undef, "uplink_protection_warning__$_->[0]__is_silent" for @silent;

like read_text('bin/netdisco-backend-fg'), qr/warning \$_ for .*uplink_protection_warning\(\)/,
  'netdisco_backend__startup__logs_the_warning';

done_testing;
