#!/usr/bin/env perl

# Cisco C9120 and C9136 access points name only their model over CDP, such as
# "cisco C9136I-B" (#1330), and no default of wap_platforms matched that. So
# "discover_waps: false" did not skip them. Only models that a user reported are
# in the default.
#
# The shipped defaults are used. Only the device lookup is faked.

use strict;
use warnings;

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use Test::File::ShareDir::Dist { 'App-Netdisco' => 'share/' };

use App::Netdisco;
use App::Netdisco::Util::Device ();
use Dancer qw/:script !pass/;
no warnings qw/once redefine/; # Dancer turns every warning back on

config->{logger} = 'null';

{
  package FakeDevice;
  sub new       { return bless {}, shift }
  sub is_pseudo { return 0 }
}
*App::Netdisco::Util::Device::get_device = sub { return FakeDevice->new };
*App::Netdisco::Util::Device::acl_matches = sub { return 0 };
*App::Netdisco::Util::Device::acl_matches_only = sub { return 1 };

my @access_points = (
  'cisco AIR-CAP3702I-A-K9',
  'cisco AIR-AP2802I-B-K9',
  'Cisco AP Software, ap1g7-k9w8 Version: 17.9.5.47',
  'cisco C9120AXI-B',
  'cisco C9136I-B',
);
my @others = (
  'cisco C9200L-24P-4G',
  'cisco C9300-48P',
  'cisco C9407R',
  'cisco C9500-48Y4C',
  'cisco C9800-L-F-K9',
  'cisco WS-C2960X-48TS-L',
  'N9K-C93180YC-FX',
  'DS-C9124-K9',
  'cisco C9132T-K9',
);

foreach my $type (@access_points, @others) {
  config->{discover_waps} = 1;
  ok App::Netdisco::Util::Device::is_discoverable('192.0.2.1', $type),
    "is_discoverable__discover_waps_on_and_${type}__is_true";
}

config->{discover_waps} = 0;
ok !App::Netdisco::Util::Device::is_discoverable('192.0.2.1', $_),
  "is_discoverable__discover_waps_off_and_${_}__is_false" for @access_points;
ok App::Netdisco::Util::Device::is_discoverable('192.0.2.1', $_),
  "is_discoverable__discover_waps_off_and_${_}__is_true" for @others;

done_testing;
