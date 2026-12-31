#!/usr/bin/env perl

# The log names the cached tag of a device only when device_auth has that tag.

use strict;
use warnings;
no warnings 'once';

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Transport::SNMP ();
use App::Netdisco::Util::DeviceAuth 'fixup_device_auth';
use Dancer qw/:moose :script !pass/;
use Dancer::Logger::Capture;

set logger => 'capture';
set log => 'debug';
my $trap = Dancer::Logger::Capture->trap;

my $stored_tag;
{ package FakeCommunity;
  sub snmp_auth_tag_read { $stored_tag }
  sub snmp_comm_rw { undef }
}

# the log of a connection that fails, for a device with this tag and community
sub logged {
  my ($tag, $community, @device_auth) = @_;
  $stored_tag = $tag;
  no warnings qw/redefine once/;
  local *App::Netdisco::Transport::SNMP::load_cache_for_device = sub { {} };
  local *App::Netdisco::DB::Result::Device::in_storage = sub { 1 };
  local *App::Netdisco::DB::Result::Device::community  = sub { bless {}, 'FakeCommunity' };
  local *SNMP::Info::new = sub { return undef };
  local config->{'snmp_try_slow_connect'} = 0;
  local config->{'device_auth'} = [@device_auth];
  config->{'device_auth'} = [ fixup_device_auth() ];
  $trap->read;
  App::Netdisco::Transport::SNMP::_snmp_connect_generic('read',
    App::Netdisco::DB->resultset('Device')->new_result({ ip => '192.0.2.1', snmp_comm => $community }),
    'SNMP::Info');
  return join "\n", map { $_->{message} } @{ $trap->read };
}

my $log = logged('example-ro', 'example-ro', { community => 'example-ro' });
like $log, qr/try_connect with last known credentials/, 'cachedTag__not_in_device_auth__is_not_named';
like $log, qr/tag: community_1, comm: <hidden>/, 'cachedTag__not_in_device_auth__tries_device_auth_too';
unlike $log, qr/example-ro/, 'cachedTag__not_in_device_auth__log_has_no_community';

$log = logged('community_1', 'example-ro', { community => 'example-ro' });
like $log, qr/try_connect with cached tag community_1/, 'cachedTag__in_device_auth__is_named';
unlike $log, qr/example-ro/, 'cachedTag__in_device_auth__log_has_no_community';

$log = logged('mine', 'example-ro', { tag => 'mine', community => 'example-ro' });
like $log, qr/try_connect with cached tag mine/, 'cachedTag__chosen_by_the_site__is_named';

done_testing;
