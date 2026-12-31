#!/usr/bin/env perl

# snmpforce_v1, v2 and v3 apply to every connection attempt.

use strict;
use warnings;
no warnings 'once';

BEGIN { $ENV{DANCER_ENVDIR} = '/dev/null'; }

use Test::More 0.88;
use App::Netdisco;
use App::Netdisco::DB;
use App::Netdisco::Transport::SNMP ();
use Dancer qw/:moose :script !pass/;

my %V2 = (read => 1, community => 'secret', tag => 'two');
my %V3 = (read => 1, user => 'u', tag => 'three');

{ package FakeCommunity; sub snmp_auth_tag_read { 'two' } }

# "version:tag" for each attempt that is made
sub attempts {
  my (%opt) = @_;
  my @tried;
  no warnings qw/redefine once/;
  local *App::Netdisco::Transport::SNMP::load_cache_for_device = sub { {} };
  local *App::Netdisco::Transport::SNMP::get_communities
    = sub { $opt{v3_first} ? ({%V3}, {%V2}) : ({%V2}, {%V3}) };
  local *App::Netdisco::Transport::SNMP::_try_connect
    = sub { push @tried, "$_[4]->{Version}:$_[2]->{tag}"; return };
  local *App::Netdisco::DB::Result::Device::in_storage = sub { 1 };
  local *App::Netdisco::DB::Result::Device::community  = sub { bless {}, 'FakeCommunity' };
  local config->{'snmp_try_slow_connect'} = 1;
  local config->{"snmpforce_v$opt{force}"} = [$opt{rule} || '192.0.2.1'] if $opt{force};
  App::Netdisco::Transport::SNMP::_snmp_connect_generic('read',
    App::Netdisco::DB->resultset('Device')->new_result({ ip => '192.0.2.1', vendor => 'cisco' }));
  return \@tried;
}

my %only = (3 => qr/^3:three$/, 2 => qr/^2:two$/, 1 => qr/^1:two$/);
foreach my $force (3, 2, 1) {
  foreach my $opt ({}, { v3_first => 1 }, { rule => 'vendor:cisco' }) {
    my $what = join '_', 'forced_to', "v$force", sort keys %$opt;
    my $tried = attempts(force => $force, %$opt);
    ok scalar @$tried, "snmpConnect__${what}__is_tried";
    is_deeply [ grep { $_ !~ $only{$force} } @$tried ], [],
      "snmpConnect__${what}__uses_no_other_version";
  }
}
is_deeply attempts(), [qw/2:two 3:three 2:two 3:three 2:two 1:two/],
  'snmpConnect__not_forced__makes_the_same_attempts_as_before';

{
  package FakeInfo;
  sub new { my ($c, %v) = @_; return bless {%v}, $c }
  sub error { undef } sub uptime { 1 } sub layers { '00000110' } sub class { 'x' }
  sub load_location { 'x' } sub set_location { 1 }
  sub offline { 0 } sub snmp_ver { $_[0]->{ver} }
}
foreach my $case ([3, {%V3}, undef], [2, {%V2}, 'secret']) {
  my ($ver, $credentials, $want) = @$case;
  my $device = App::Netdisco::DB->resultset('Device')
    ->new_result({ ip => '192.0.2.1', snmp_comm => 'old' });
  App::Netdisco::Transport::SNMP::_try_read(FakeInfo->new(ver => $ver), $device,
    { %$credentials, tag => undef });
  is $device->snmp_comm, $want, "tryRead__connected_with_v${ver}__stores_the_right_community";

  my %stored = (snmp_comm_rw => 'old');
  no warnings qw/redefine once/;
  local *App::Netdisco::DB::Result::Device::update_or_create_related
    = sub { %stored = (%stored, %{ $_[2] }) };
  App::Netdisco::Transport::SNMP::_try_write(FakeInfo->new(ver => $ver), $device, $credentials);
  is $stored{snmp_comm_rw}, $want, "tryWrite__connected_with_v${ver}__stores_the_right_community";
}

done_testing;
